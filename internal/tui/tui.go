// Package tui provides a connection-centered terminal UI for sing-box.
package tui

import (
	"context"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/term"
	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/desktop"
	"github.com/pi-dal/sakamoto/internal/gen"
	"github.com/pi-dal/sakamoto/internal/icloud"
	"github.com/pi-dal/sakamoto/internal/s3sync"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/sagernet/sing-box/daemon"
	"gopkg.in/yaml.v3"
)

var (
	accent = lipgloss.NewStyle().Foreground(lipgloss.Color("6")).Bold(true)
	good   = lipgloss.NewStyle().Foreground(lipgloss.Color("2")).Bold(true)
	bad    = lipgloss.NewStyle().Foreground(lipgloss.Color("1")).Bold(true)
	muted  = lipgloss.NewStyle().Foreground(lipgloss.Color("7"))
	focus  = lipgloss.NewStyle().Foreground(lipgloss.Color("5")).Bold(true)
	tab    = lipgloss.NewStyle().Foreground(lipgloss.Color("0")).Background(lipgloss.Color("6")).Bold(true)
)

const (
	homePage = iota
	configPage
	dataPage
	settingsPage
	aboutPage
)

var tabs = []string{"Home", "Config", "Data", "Settings", "About"}

type groupsMsg *daemon.Groups
type statusMsg *daemon.Status
type connsMsg *daemon.ConnectionEvents
type logMsg *daemon.Log
type connectedMsg struct {
	client         *sbclient.Client
	setDataVisible func(bool)
}
type connectedModeMsg struct {
	client *sbclient.Client
	mode   string
}
type modeMsg string
type errMsg error
type tickMsg struct{}
type serviceMsg struct {
	state        string
	dns          string
	err          error
	shadowrocket bool
}
type networkMsg struct {
	path string // observed usable path, never inferred from a server IP
	err  error
}
type actionMsg struct {
	text       string
	err        error
	apiRotated bool
	mode       string
}
type testDispatchMsg struct {
	batch       *testBatch
	errors      map[string]error
	completedAt time.Time
}
type importMsg struct {
	source string
	err    error
}

type cfgRow struct {
	label   string
	value   func() string
	toggle  func()
	edit    func(string) error
	choices []string // Click/Enter cycles these states instead of opening an editor.
	secret  bool
	action  func() tea.Cmd
}
type row struct {
	group *daemon.Group
	item  *daemon.GroupItem
}
type hit struct {
	x0, x1, y int
	action    string
	index     int
}

type model struct {
	cfg                                             *config.Config
	cfgPath                                         string
	conn                                            *sbclient.Client
	groups                                          []*daemon.Group
	status                                          *daemon.Status
	conns                                           map[string]*daemon.Connection
	logs                                            []string
	rows                                            []row
	cfgRows                                         []cfgRow
	page, cursor, cfgCursor, scroll, settingsScroll int
	width, height                                   int
	serviceState, mode, notice                      string
	dnsState                                        string
	shadowrocket                                    bool
	conflictStopping                                bool
	lastTest                                        map[string]int32
	lastTestStarted                                 int64
	networkState                                    string
	netChecking                                     bool
	nextNetworkProbe                                time.Time
	networkProbeFailures                            int
	exitLabel                                       string
	serviceErr                                      error
	hits                                            []hit // Rebuilt each view; mouse targets visible elements only.
	prevHits                                        []hit
	hoverX, hoverY                                  int
	menuRow, detailRow                              int // -1 means closed; Home menu and node details.
	configDetail, detailScroll                      int // -1 means Config list; >=0 selects a section.
	aboutCopyright                                  bool
	aboutScroll                                     int
	sourceCursor, nodeCursor                        int
	pendingDelete                                   string
	nodeEditor                                      *nodeEditor
	editNode                                        gen.NodeEntry
	revealInput                                     bool
	editing, input                                  string
	importing, importBusy                           bool
	importKind                                      string
	editIndex                                       int
	configForm                                      bool
	formEditing                                     bool
	formInput                                       string
	formEditIndex                                   int
	formCursor, formScroll                          int
	formNotice                                      string
	formGroup                                       string
	formConfigSnapshot                              string
	formRuntimeSnapshot                             string
	groupCursor                                     int
	formCfg                                         *config.Config
	formRows                                        []cfgRow
	policyCursor                                    int
	policyEditing                                   bool
	policyField                                     int
	policyEditIndex                                 int
	policyMatch, policyAction, policyNotice         string
	dataIDs                                         []string
	selectedConn                                    string
	batch                                           *testBatch
	setDataVisible                                  func(bool)
}

type dataObserver struct {
	mu      sync.Mutex
	visible bool
	changed chan struct{}
}

func newDataObserver() *dataObserver {
	return &dataObserver{changed: make(chan struct{})}
}

func (d *dataObserver) setVisible(v bool) {
	d.mu.Lock()
	if d.visible != v {
		d.visible = v
		close(d.changed)
		d.changed = make(chan struct{})
	}
	d.mu.Unlock()
}

func (d *dataObserver) isVisible() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.visible
}

func (d *dataObserver) state() (bool, <-chan struct{}) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.visible, d.changed
}

func (m *model) syncDataVisibility() {
	visible := m.page == dataPage
	if !visible {
		clear(m.conns)
		m.selectedConn = ""
	}
	if m.setDataVisible != nil {
		m.setDataVisible(visible)
	}
}

func hitTargetAt(hits []hit, x, y int) (string, int) {
	if y < 0 {
		return "", -1
	}
	for _, h := range hits {
		if y == h.y && x >= h.x0 && x < h.x1 {
			return h.action, h.index
		}
	}
	return "", -1
}

func filterTeaMsg(rawModel tea.Model, msg tea.Msg) tea.Msg {
	v, ok := msg.(tea.MouseMsg)
	if !ok || v.Action != tea.MouseActionMotion || v.Button != tea.MouseButtonNone {
		return msg
	}
	m, ok := rawModel.(*model)
	if !ok || m == nil {
		return msg
	}
	oldAction, oldIdx := hitTargetAt(m.hits, m.hoverX, m.hoverY)
	newAction, newIdx := hitTargetAt(m.hits, v.X, v.Y)
	if oldAction == newAction && oldIdx == newIdx {
		return nil
	}
	return msg
}

func Run(ctx context.Context, cfg *config.Config, path string) error {
	width, height := 80, 24
	if w, h, err := term.GetSize(os.Stdout.Fd()); err == nil {
		width, height = w, h
	}
	m := &model{cfg: cfg, cfgPath: path, conns: map[string]*daemon.Connection{}, height: height, width: width,
		menuRow: -1, detailRow: -1, configDetail: -1, editIndex: -1, formEditIndex: -1, policyEditIndex: -1, hoverX: -1, hoverY: -1}
	m.exitLabel = exitFromConfig(path)
	m.groups = offlineGroups(path)
	m.rebuildRows()
	m.buildSettings()
	p := tea.NewProgram(m, tea.WithAltScreen(), tea.WithMouseAllMotion(), tea.WithFilter(filterTeaMsg), tea.WithContext(ctx))
	go pump(ctx, path, p)
	_, err := p.Run()
	return err
}

func pumpDataStreams(ctx context.Context, c *sbclient.Client, p *tea.Program, obs *dataObserver) {
	for ctx.Err() == nil {
		visible, changed := obs.state()
		if !visible {
			select {
			case <-ctx.Done():
				return
			case <-changed:
				continue
			}
		}
		dataCtx, cancel := context.WithCancel(ctx)
		cs, ce := c.SubscribeConnections(dataCtx, 2*time.Second)
		ls, le := c.SubscribeLog(dataCtx)
	dataStream:
		for {
			select {
			case v, ok := <-cs:
				if !ok {
					break dataStream
				}
				p.Send(connsMsg(v))
			case v, ok := <-ls:
				if !ok {
					break dataStream
				}
				p.Send(logMsg(v))
			case <-ce:
				break dataStream
			case <-le:
				break dataStream
			case <-changed:
				break dataStream
			case <-ctx.Done():
				cancel()
				return
			}
		}
		cancel()
		if !obs.isVisible() {
			continue
		}
		select {
		case <-ctx.Done():
			return
		case <-changed:
		case <-time.After(time.Second):
		}
	}
}

func pump(ctx context.Context, path string, p *tea.Program) {
	backoff := time.Second
	var cachedCfg *config.Config
	var cachedMod time.Time
	var cachedSize int64
	loadPumpConfig := func() (*config.Config, error) {
		st, statErr := os.Stat(path)
		if statErr == nil && cachedCfg != nil && st.ModTime().Equal(cachedMod) && st.Size() == cachedSize {
			return cachedCfg, nil
		}
		cfg, err := config.Load(path)
		if err == nil && statErr == nil {
			cachedCfg = cfg
			cachedMod = st.ModTime()
			cachedSize = st.Size()
		}
		return cfg, err
	}
	for ctx.Err() == nil {
		sockPath := filepath.Join(filepath.Dir(path), svc.SockName)
		if _, statErr := os.Lstat(sockPath); statErr == nil {
			if statusReply, statusErr := svc.SendTo(sockPath, "status"); statusErr == nil && !strings.HasPrefix(statusReply, "connected") {
				backoff = time.Second
				select {
				case <-time.After(2 * time.Second):
					continue
				case <-ctx.Done():
					return
				}
			}
		}
		cfg, err := loadPumpConfig()
		var c *sbclient.Client
		if err == nil {
			c, err = sbclient.Dial(ctx, cfg.API.URL, cfg.API.Secret)
		}
		if err != nil {
			p.Send(errMsg(err))
		} else {
			backoff = time.Second // connected: reset for the next failure
			obs := newDataObserver()
			p.Send(connectedMsg{client: c, setDataVisible: obs.setVisible})
			streamCtx, cancelStream := context.WithCancel(ctx)
			var dataWG sync.WaitGroup
			dataWG.Add(1)
			go func() {
				defer dataWG.Done()
				pumpDataStreams(streamCtx, c, p, obs)
			}()
			g, ge := c.SubscribeGroups(streamCtx)
			mode, modeErr := c.SubscribeClashMode(streamCtx)
			s, se := c.SubscribeStatus(streamCtx, 2*time.Second)
			var lastStatus *daemon.Status
		stream:
			for {
				select {
				case v, ok := <-g:
					if !ok {
						break stream
					}
					p.Send(groupsMsg(v))
				case v, ok := <-mode:
					if !ok {
						break stream
					}
					p.Send(modeMsg(v.Mode))
				case v, ok := <-s:
					if !ok {
						break stream
					}
					quietDuplicate := !obs.isVisible() && lastStatus != nil &&
						v.TrafficAvailable == lastStatus.TrafficAvailable &&
						v.Uplink == 0 && v.Downlink == 0 &&
						lastStatus.Uplink == 0 && lastStatus.Downlink == 0
					lastStatus = v
					if !quietDuplicate {
						p.Send(statusMsg(v))
					}
				case <-ge:
					break stream
				case <-modeErr:
					break stream
				case <-se:
					break stream
				case <-ctx.Done():
					break stream
				}
			}
			cancelStream()
			dataWG.Wait()
			c.Close()
			p.Send(errMsg(fmt.Errorf("core disconnected; reconnecting in %s", backoff)))
		}
		select {
		case <-time.After(backoff):
		case <-ctx.Done():
			return
		}
		if backoff < 30*time.Second {
			backoff *= 2
		}
	}
}

func shadowrocketVPNConnected() bool {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return desktop.ShadowrocketConnectedCached(ctx)
}
func queryService() tea.Msg {
	shadowrocket := shadowrocketVPNConnected()
	s, err := svc.Send("status")
	if err != nil {
		return serviceMsg{err: err, shadowrocket: shadowrocket}
	}
	fields := strings.Fields(s)
	if len(fields) == 0 {
		return serviceMsg{err: fmt.Errorf("empty supervisor status"), shadowrocket: shadowrocket}
	}
	dns := ""
	for _, field := range fields {
		if strings.HasPrefix(field, "dns=") {
			dns = strings.TrimPrefix(field, "dns=")
		}
	}
	return serviceMsg{state: fields[0], dns: dns, shadowrocket: shadowrocket}
}
func tick() tea.Cmd            { return tea.Tick(2*time.Second, func(time.Time) tea.Msg { return tickMsg{} }) }
func (m *model) Init() tea.Cmd { return tea.Batch(tick(), queryService) }

func (m *model) buildSettings() {
	m.cfgRows = m.settingsRows(m.cfg)
	credentials, _ := s3sync.LoadCredentials(filepath.Dir(m.cfgPath))
	credential := func(label string, value *string) cfgRow {
		return cfgRow{label: label, secret: true, value: func() string { return *value }, edit: func(s string) error {
			old := *value
			*value = s
			if err := s3sync.SaveCredentials(filepath.Dir(m.cfgPath), credentials); err != nil {
				*value = old
				return err
			}
			return nil
		}}
	}
	extra := []cfgRow{credential("S3 access key", &credentials.AccessKey), credential("S3 secret key", &credentials.SecretKey), credential("S3 session token", &credentials.SessionToken), {label: "Sync S3 now", value: func() string { return "[ Sync ]" }, action: m.syncS3Now}}
	for i, r := range m.cfgRows {
		if r.label == "S3 prefix" {
			m.cfgRows = append(append(append([]cfgRow{}, m.cfgRows[:i+1]...), extra...), m.cfgRows[i+1:]...)
			break
		}
	}
}

func (m *model) settingsRows(c *config.Config) []cfgRow {
	on := func(v bool) string {
		if v {
			return "On"
		}
		return "Off"
	}
	toggle := func(label string, v *bool) cfgRow {
		return cfgRow{label: label, value: func() string { return on(*v) }, toggle: func() { *v = !*v }}
	}
	choice := func(label string, p *string, allowed ...string) cfgRow {
		row := cfgRow{label: label, value: func() string { return *p }, edit: func(v string) error {
			for _, x := range allowed {
				if strings.EqualFold(v, x) {
					*p = x
					return nil
				}
			}
			return fmt.Errorf("allowed values: %s", strings.Join(allowed, " / "))
		}}
		row.choices = allowed
		return row
	}
	textField := func(label string, field *string) cfgRow {
		return cfgRow{label: label, value: func() string { return *field }, edit: func(value string) error { *field = strings.TrimSpace(value); return nil }}
	}
	cycleChoice := func(label string, p *string, allowed ...string) cfgRow {
		row := choice(label, p, allowed...)
		row.choices = allowed
		return row
	}
	port := cfgRow{label: "Listen port", value: func() string { return fmt.Sprint(c.MixedInbound.Port) }, edit: func(s string) error {
		v, err := strconv.Atoi(s)
		if err != nil || v < 1 || v > 65535 {
			return fmt.Errorf("port must be between 1 and 65535")
		}
		c.MixedInbound.Port = v
		return nil
	}}
	duration := func(label string, p *time.Duration) cfgRow {
		return cfgRow{label: label, value: func() string { return p.String() }, edit: func(s string) error {
			v, err := time.ParseDuration(s)
			if err != nil || v < time.Second {
				return fmt.Errorf("interval must be at least 1 second (e.g. 30s or 10m)")
			}
			*p = v
			return nil
		}}
	}
	return []cfgRow{
		{label: "TUN · Network"},
		toggle("Chain exit", &c.ChainEnabled),
		{label: "Chain exit node", value: func() string {
			if c.ChainExit != "" {
				return c.ChainExit
			}
			return c.SocksExit
		}, edit: func(s string) error {
			if strings.ContainsAny(s, "\x00\r\n") {
				return fmt.Errorf("chain exit must be one node tag")
			}
			c.ChainExit = strings.TrimSpace(s)
			c.SocksExit = ""
			return nil
		}},
		toggle("Sync sources to iCloud", &c.ICloud.Enabled),
		toggle("Include conf and rule includes", &c.ICloud.IncludeConf),
		{label: "iCloud directory", value: func() string { return c.ICloud.Directory }, edit: func(s string) error {
			if !filepath.IsAbs(s) {
				return fmt.Errorf("iCloud path must be absolute")
			}
			c.ICloud.Directory = s
			return nil
		}},
		{label: "Additional source paths", value: func() string { return strings.Join(c.ICloud.Files, ",") }, edit: func(s string) error {
			parts := splitNonEmpty(s, ",")
			if len(parts) == 0 && !c.ICloud.IncludeConf {
				return fmt.Errorf("choose source paths or enable conf sync")
			}
			for _, p := range parts {
				if !icloud.ValidSourceName(p) {
					return fmt.Errorf("only relative source paths are allowed; generated state and keys cannot be synced")
				}
			}
			c.ICloud.Files = parts
			return nil
		}},
		toggle("Strict routing", &c.StrictRoute),
		choice("TUN stack", &c.TunStack, "system", "gvisor", "mixed"),
		{label: "Experimental · Traffic policy"},
		toggle("CF region auto-proxy", &c.Experiment.CFRegionBlock),
		cycleChoice("Unmatched policy", &c.Experiment.Mode, "off", "on", "auto"),
		{label: "Direct failure threshold", value: func() string { return fmt.Sprint(c.Experiment.Threshold) }, edit: func(s string) error {
			v, err := strconv.Atoi(s)
			if err != nil || v < 1 || v > 20 {
				return fmt.Errorf("failure threshold must be between 1 and 20")
			}
			c.Experiment.Threshold = v
			return nil
		}},
		{label: "DNS · Privacy"},
		toggle("Protected system DNS", &c.DNSGuard.Enabled),
		{label: "DNS network service", value: func() string { return c.DNSGuard.Service }, edit: func(s string) error {
			if strings.TrimSpace(s) == "" || strings.ContainsAny(s, "\x00\r\n") {
				return fmt.Errorf("enter a macOS network service")
			}
			c.DNSGuard.Service = s
			return nil
		}},
		{label: "Private DNS suffixes", value: func() string { return strings.Join(c.DNSGuard.LocalDomains, ",") }, edit: func(s string) error {
			parts := splitNonEmpty(s, ",")
			for _, p := range parts {
				if strings.ContainsAny(p, " /\\\x00\r\n*") {
					return fmt.Errorf("use explicit private domain suffixes")
				}
			}
			c.DNSGuard.LocalDomains = parts
			return nil
		}},
		{label: "Regional DNS · encrypted queries only"},
		textField("Resolver IP", &c.RegionalDNS.ResolverIP),
		textField("Resolver TLS name", &c.RegionalDNS.TLSName),
		textField("Approved relay node", &c.RegionalDNS.Relay),
		textField("Exact domains (comma-separated)", &c.RegionalDNS.Domains),
		{label: "UDP · Privacy"},
		toggle("Block STUN / WebRTC", &c.BlockSTUN),
		toggle("Block QUIC (UDP 443)", &c.BlockQUIC),
		{label: "Local proxy"},
		toggle("Enable HTTP/SOCKS", &c.MixedInbound.Enabled),
		toggle("System proxy (browser)", &c.SystemProxy.Enabled),
		{label: "Network service", value: func() string { return c.SystemProxy.Service }, edit: func(s string) error {
			if strings.TrimSpace(s) == "" {
				return fmt.Errorf("enter a macOS network service name")
			}
			c.SystemProxy.Service = s
			return nil
		}},
		toggle("Allow LAN clients", &c.MixedInbound.AllowLAN),
		port,
		{label: "Advanced"},
		choice("Log level", &c.LogLevel, "error", "warn", "info", "debug"),
		{label: "Latency test URL", value: func() string { return c.URLTest.URL }, edit: func(s string) error {
			v, err := url.Parse(s)
			if err != nil || (v.Scheme != "http" && v.Scheme != "https") || v.Host == "" {
				return fmt.Errorf("enter a valid HTTP(S) URL")
			}
			c.URLTest.URL = s
			return nil
		}},
		{label: "Test interval", value: func() string { return c.URLTest.Interval }, edit: func(s string) error {
			v, err := time.ParseDuration(s)
			if err != nil || v < time.Second {
				return fmt.Errorf("enter an interval of at least 1 second")
			}
			c.URLTest.Interval = s
			return nil
		}},
		{label: "Latency tolerance", value: func() string { return fmt.Sprint(c.URLTest.Tolerance) }, edit: func(s string) error {
			v, err := strconv.Atoi(s)
			if err != nil || v < 0 || v > 10000 {
				return fmt.Errorf("tolerance must be between 0 and 10000 ms")
			}
			c.URLTest.Tolerance = v
			return nil
		}},
		{label: "uTLS fingerprint", value: func() string { return c.UTLSFingerprint }, edit: func(s string) error { c.UTLSFingerprint = s; return nil }},
		duration("Health check interval", &c.CheckInterval),
		{label: "Recovery threshold", value: func() string { return fmt.Sprint(c.RecoverAfter) }, edit: func(s string) error {
			v, err := strconv.Atoi(s)
			if err != nil || v < 1 || v > 20 {
				return fmt.Errorf("consecutive healthy checks must be between 1 and 20")
			}
			c.RecoverAfter = v
			return nil
		}},
		{label: "S3 source sync"},
		toggle("Sync sources to S3", &c.S3.Enabled),
		{label: "S3 endpoint", value: func() string { return c.S3.Endpoint }, edit: func(s string) error { c.S3.Endpoint = s; return nil }},
		{label: "S3 region", value: func() string { return c.S3.Region }, edit: func(s string) error { c.S3.Region = s; return nil }},
		{label: "S3 bucket", value: func() string { return c.S3.Bucket }, edit: func(s string) error { c.S3.Bucket = s; return nil }},
		{label: "S3 prefix", value: func() string { return c.S3.Prefix }, edit: func(s string) error { c.S3.Prefix = s; return nil }},
		{label: "Share rule conf via S3", value: func() string { return on(c.S3.ConfIncluded()) }, toggle: func() {
			if c.S3.ConfIncluded() {
				off := false
				c.S3.IncludeConf = &off
			} else {
				c.S3.IncludeConf = nil // unset means shared
			}
		}},
		{label: "Subscriptions", value: func() string { return fmt.Sprint(len(c.Subscriptions)) }},
		toggle("Automatic fallback", &c.FallbackEnabled),
		{label: "Fallback chain", value: func() string { return strings.Join(c.Fallbacks["MainProxy"], " → ") }, edit: func(s string) error {
			parts := splitNonEmpty(s, ",")
			if len(parts) == 0 {
				return fmt.Errorf("at least one automatic group is required")
			}
			c.Fallbacks["MainProxy"] = parts
			return nil
		}},
	}
}

func cloneConfig(src *config.Config) (*config.Config, error) {
	raw, err := src.MarshalYAML()
	if err != nil {
		return nil, err
	}
	dst := config.Default()
	if err := yaml.Unmarshal(raw, dst); err != nil {
		return nil, err
	}
	return dst, nil
}

func (m *model) rebuildRows() {
	m.rows = nil
	order := map[string]int{"MainProxy": 0, "RealityAuto": 1, "OthersAuto": 2, "ManualPick": 3}
	groups := append([]*daemon.Group(nil), m.groups...)
	sort.SliceStable(groups, func(i, j int) bool {
		a, ok := order[groups[i].Tag]
		if !ok {
			a = 10
		}
		b, ok := order[groups[j].Tag]
		if !ok {
			b = 10
		}
		if a != b {
			return a < b
		}
		return groups[i].Tag < groups[j].Tag
	})
	for _, g := range groups {
		m.rows = append(m.rows, row{group: g})
		for _, it := range g.Items {
			m.rows = append(m.rows, row{group: g, item: it})
		}
	}
	if m.cursor >= len(m.rows) {
		m.cursor = 0
	}
	m.seek(1)
}
func (m *model) seek(dir int) {
	if len(m.rows) == 0 {
		return
	}
	if m.cursor < 0 {
		m.cursor = 0
	}
	if m.cursor >= len(m.rows) {
		m.cursor = len(m.rows) - 1
	}
	if m.rows[m.cursor].item != nil {
		return
	}
	for i := m.cursor; i >= 0 && i < len(m.rows); i += dir {
		if m.rows[i].item != nil {
			m.cursor = i
			return
		}
	}
}
func (m *model) move(dir int) {
	for i := m.cursor + dir; i >= 0 && i < len(m.rows); i += dir {
		if m.rows[i].item != nil {
			m.cursor = i
			return
		}
	}
}
