package desktop

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/core"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const conflictCacheTTL = 30 * time.Second

type fileStatKey struct {
	exists  bool
	modTime time.Time
	size    int64
}

type configCacheEntry struct {
	valid   bool
	modTime time.Time
	size    int64
	cfg     *config.Config
	hash    string
}

type regionalDNSCacheEntry struct {
	valid       bool
	yamlStat    fileStatKey
	jsonStat    fileStatKey
	regionalDNS regionaldns.Profile
	needed      bool
}

// Options bounds observation and allows isolated end-to-end service fixtures.
type Options struct {
	ExternalCore  bool
	PollInterval  time.Duration
	ProbeURLs     []string
	ConflictCheck func(context.Context) bool
}

type Traffic struct {
	Available                                    bool
	Uplink, Downlink, UplinkTotal, DownlinkTotal int64
}

// Snapshot contains display data, never API credentials or proxy secrets.
type Snapshot struct {
	Observing             bool
	Health                HealthReport
	Recovery              RecoveryReport
	ExternalCore          bool
	Service               core.ServiceState
	Phase                 core.SessionPhase
	Probe                 core.ProbeState
	ProbePath             string
	Conflict              bool
	DNS                   string
	ConfigReady, APIReady bool
	RuntimeDir            string
	Mode                  string
	Modes                 []string
	Groups                []*daemon.Group
	Traffic               Traffic
	Connections           []Connection
	ConnectionsState      ConnectionState
	Busy                  string
	Notice                core.Notice
	Tests                 map[string]core.NodeStatus
}

// Controller owns observations and operations independently of any panel.
// Run is called once. Closing its context never sends a disconnect command.
type Controller struct {
	path                   string
	opts                   Options
	mu                     sync.Mutex
	cacheMu                sync.Mutex
	operation              sync.Mutex
	state                  Snapshot
	changes                chan struct{}
	visible                bool
	visibilityChanged      chan struct{}
	observerCancel         context.CancelFunc
	refreshRequested       chan struct{}
	epoch                  uint64
	testStarted            map[string]time.Time
	connectionsVisible     bool
	connectionsChanged     chan struct{}
	connectionsGeneration  uint64
	liveClient             *sbclient.Client
	liveClientEpoch        uint64
	cfgCache               configCacheEntry
	regionalCache          regionalDNSCacheEntry
	conflictCached         bool
	conflictValue          bool
	conflictCheckedAt      time.Time
	conflictLastService    core.ServiceState
	conflictLastUnverified bool
	conflictGen            uint64
	nowFn                  func() time.Time
	loadConfigFn           func(string) (*config.Config, error)
	needsRegionalDNSFn     func(*config.Config, string) bool
}

func New(path string, opts Options) *Controller {
	if opts.PollInterval <= 0 {
		opts.PollInterval = 5 * time.Second
	}
	if opts.ConflictCheck == nil {
		opts.ConflictCheck = ShadowrocketConnected
	}
	return &Controller{path: path, opts: opts, changes: make(chan struct{}, 1), visibilityChanged: make(chan struct{}), refreshRequested: make(chan struct{}, 1), connectionsChanged: make(chan struct{}), testStarted: map[string]time.Time{}, state: Snapshot{ExternalCore: opts.ExternalCore, Service: core.ServiceUnavailable, Probe: core.ProbeIdle, RuntimeDir: filepath.Dir(path), Tests: map[string]core.NodeStatus{}}}
}

func (c *Controller) Changes() <-chan struct{} { return c.changes }

func (c *Controller) Snapshot() Snapshot {
	c.mu.Lock()
	defer c.mu.Unlock()
	s := c.state
	s.Phase = core.PhaseOf(s.Service, s.Probe, s.Conflict)
	if s.Busy == "Connecting" && s.Service == core.ServiceStopped {
		s.Phase = core.PhaseStarting
	}
	if s.Busy == "Disconnecting" && s.Service == core.ServiceRunning {
		s.Phase = core.PhaseStopping
	}
	s.Connections = append([]Connection(nil), s.Connections...)
	s.Modes = append([]string(nil), s.Modes...)
	s.Groups = append([]*daemon.Group(nil), c.state.Groups...)
	s.Tests = make(map[string]core.NodeStatus, len(c.state.Tests))
	for tag, state := range c.state.Tests {
		s.Tests[tag] = state
	}
	return s
}

func (c *Controller) update(fn func(*Snapshot)) {
	c.mu.Lock()
	fn(&c.state)
	c.mu.Unlock()
	select {
	case c.changes <- struct{}{}:
	default:
	}
}
func (c *Controller) updateIfChanged(fn func(*Snapshot) bool) {
	c.mu.Lock()
	changed := fn(&c.state)
	c.mu.Unlock()
	if changed {
		select {
		case c.changes <- struct{}{}:
		default:
		}
	}
}
func (c *Controller) updateSession(epoch uint64, fn func(*Snapshot)) {
	c.update(func(s *Snapshot) {
		if c.epoch == epoch && c.visible && s.Service == core.ServiceRunning {
			fn(s)
		}
	})
}
func (c *Controller) updateSessionIfChanged(epoch uint64, fn func(*Snapshot) bool) {
	c.updateIfChanged(func(s *Snapshot) bool {
		if c.epoch == epoch && c.visible && s.Service == core.ServiceRunning {
			return fn(s)
		}
		return false
	})
}
func (c *Controller) SetVisible(visible bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.visible != visible {
		c.visible = visible
		if !visible {
			if c.observerCancel != nil {
				c.observerCancel()
			}
			c.epoch++
			c.liveClient = nil
			c.invalidateConflictCacheLocked()
			c.state.Observing = false
			c.state.APIReady = false
			c.state.Groups = nil
			c.state.Mode = ""
			c.state.Modes = nil
			c.state.Probe = core.ProbeIdle
			c.state.ProbePath = ""
			c.state.Traffic = Traffic{}
			clearConnections(&c.state)
		} else {
			c.invalidateConflictCacheLocked()
		}
		close(c.visibilityChanged)
		c.visibilityChanged = make(chan struct{})
		select {
		case c.changes <- struct{}{}:
		default:
		}
	}
}
func (c *Controller) visibility() (bool, <-chan struct{}) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.visible, c.visibilityChanged
}

func wait(ctx context.Context, duration time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(duration):
		return true
	}
}

// Run parks without timers or I/O while hidden. Explicit actions use their own
// bounded context and can complete independently of a visible panel.
func (c *Controller) Run(ctx context.Context) {
	for ctx.Err() == nil {
		visible, changed := c.visibility()
		if !visible {
			select {
			case <-ctx.Done():
				return
			case <-changed:
				continue
			}
		}
		c.runVisible(ctx)
	}
}

func (c *Controller) runVisible(parent context.Context) {
	ctx, cancel := context.WithCancel(parent)
	c.mu.Lock()
	if !c.visible {
		c.mu.Unlock()
		cancel()
		return
	}
	c.observerCancel = cancel
	c.mu.Unlock()
	var sessionCancel context.CancelFunc
	var sessionKey string
	var workers sync.WaitGroup
	defer func() {
		cancel()
		if sessionCancel != nil {
			sessionCancel()
		}
		workers.Wait()
		c.mu.Lock()
		c.observerCancel = nil
		c.mu.Unlock()
	}()
	for ctx.Err() == nil {
		cfg, key := c.refresh(ctx)
		if ctx.Err() != nil {
			return
		}
		if key != sessionKey {
			if sessionCancel != nil {
				sessionCancel()
				sessionCancel = nil
			}
			c.update(func(s *Snapshot) {
				c.epoch++
				s.APIReady = false
				s.Mode = ""
				s.Modes = nil
				s.Groups = nil
				s.Traffic = Traffic{}
				clearConnections(s)
				s.Probe = core.ProbeIdle
				s.ProbePath = ""
				s.Tests = map[string]core.NodeStatus{}
				c.testStarted = map[string]time.Time{}
			})
			sessionKey = key
			if key != "" {
				c.mu.Lock()
				epoch := c.epoch
				c.mu.Unlock()
				sessionCancel = c.startObservers(ctx, cfg, epoch, &workers)
			}
		}
		c.expireTests()
		timer := time.NewTimer(c.opts.PollInterval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-c.refreshRequested:
			timer.Stop()
		case <-timer.C:
		}
	}
}

func (c *Controller) startObservers(ctx context.Context, cfg *config.Config, epoch uint64, workers *sync.WaitGroup) context.CancelFunc {
	session, cancel := context.WithCancel(ctx)
	workers.Add(3)
	go func() { defer workers.Done(); c.watchAPI(session, cfg, epoch) }()
	go func() { defer workers.Done(); c.watchConnections(session, cfg, epoch) }()
	go func() { defer workers.Done(); c.watchProbe(session, cfg, epoch) }()
	return cancel
}

func (c *Controller) now() time.Time {
	if c.nowFn != nil {
		return c.nowFn()
	}
	return time.Now()
}

func (c *Controller) invalidateConflictCacheLocked() {
	c.conflictGen++
	c.conflictCached = false
}

func (c *Controller) invalidateConflictCache() {
	c.mu.Lock()
	c.invalidateConflictCacheLocked()
	c.mu.Unlock()
}

func (c *Controller) setLiveClient(client *sbclient.Client, epoch uint64) {
	c.mu.Lock()
	if c.epoch == epoch && c.visible {
		c.liveClient = client
		c.liveClientEpoch = epoch
	}
	c.mu.Unlock()
}

func (c *Controller) clearLiveClient(client *sbclient.Client) {
	c.mu.Lock()
	if c.liveClient == client {
		c.liveClient = nil
	}
	c.mu.Unlock()
}

func (c *Controller) currentLiveClient() *sbclient.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.liveClient == nil || c.liveClientEpoch != c.epoch || !c.visible {
		return nil
	}
	return c.liveClient
}

func statFileKey(path string) fileStatKey {
	st, err := os.Stat(path)
	if err != nil {
		return fileStatKey{}
	}
	return fileStatKey{exists: true, modTime: st.ModTime(), size: st.Size()}
}

func (c *Controller) loadCachedConfig() (*config.Config, string, bool, error) {
	st, statErr := os.Stat(c.path)
	if statErr == nil {
		c.cacheMu.Lock()
		cached := c.cfgCache
		c.cacheMu.Unlock()
		if cached.valid && st.ModTime().Equal(cached.modTime) && st.Size() == cached.size {
			return cached.cfg, cached.hash, true, nil
		}
	}
	raw, fileErr := os.ReadFile(c.path)
	loadFn := c.loadConfigFn
	if loadFn == nil {
		loadFn = config.Load
	}
	cfg, loadErr := loadFn(c.path)
	ready := fileErr == nil && loadErr == nil
	if !ready {
		c.cacheMu.Lock()
		c.cfgCache = configCacheEntry{}
		c.cacheMu.Unlock()
		return cfg, "", false, loadErr
	}
	sum := sha256.Sum256(raw)
	hash := fmt.Sprintf("%x", sum)
	if statErr == nil {
		if stAfter, errAfter := os.Stat(c.path); errAfter == nil && stAfter.ModTime().Equal(st.ModTime()) && stAfter.Size() == st.Size() {
			c.cacheMu.Lock()
			c.cfgCache = configCacheEntry{
				valid:   true,
				modTime: stAfter.ModTime(),
				size:    stAfter.Size(),
				cfg:     cfg,
				hash:    hash,
			}
			c.cacheMu.Unlock()
		}
	}
	return cfg, hash, true, nil
}

func (c *Controller) loadAPIConfig() (*config.Config, error) {
	cfg, _, _, err := c.loadCachedConfig()
	if err != nil {
		return nil, err
	}
	return cfg, nil
}

func (c *Controller) cachedRegionalDNSCheck(cfg *config.Config, path string, check func(*config.Config, string) bool) bool {
	if cfg == nil {
		return false
	}
	if c.needsRegionalDNSFn != nil {
		check = c.needsRegionalDNSFn
	}
	yamlKey := statFileKey(path)
	jsonKey := statFileKey(filepath.Join(filepath.Dir(path), "config.json"))
	cacheable := yamlKey.exists || path != config.DefaultPath()
	if cacheable {
		c.cacheMu.Lock()
		entry := c.regionalCache
		c.cacheMu.Unlock()
		if entry.valid && entry.yamlStat == yamlKey && entry.jsonStat == jsonKey && entry.regionalDNS == cfg.RegionalDNS {
			return entry.needed
		}
	}
	needed := check(cfg, path)
	if cacheable {
		c.cacheMu.Lock()
		c.regionalCache = regionalDNSCacheEntry{
			valid:       true,
			yamlStat:    yamlKey,
			jsonStat:    jsonKey,
			regionalDNS: cfg.RegionalDNS,
			needed:      needed,
		}
		c.cacheMu.Unlock()
	}
	return needed
}

func (c *Controller) checkConflictLive(ctx context.Context, service core.ServiceState, unverified bool) bool {
	c.mu.Lock()
	gen := c.conflictGen
	c.mu.Unlock()
	val := c.opts.ConflictCheck(ctx)
	c.mu.Lock()
	if c.conflictGen == gen {
		c.conflictCached = true
		c.conflictValue = val
		c.conflictCheckedAt = c.now()
		c.conflictLastService = service
		c.conflictLastUnverified = unverified
	}
	c.mu.Unlock()
	return val
}

func (c *Controller) refresh(ctx context.Context) (*config.Config, string) {
	cfg, cfgHash, ready, _ := c.loadCachedConfig()
	if c.opts.ExternalCore {
		return c.refreshExternal(ctx, cfg, ready, cfgHash)
	}
	var (
		conflict          bool
		conflictFromCache bool
		conflictGen       uint64
		prevService       core.ServiceState
		prevUnverified    bool
		wg                sync.WaitGroup
	)
	c.mu.Lock()
	now := c.now()
	if c.conflictCached && now.Sub(c.conflictCheckedAt) < conflictCacheTTL {
		conflict = c.conflictValue
		conflictFromCache = true
		prevService = c.conflictLastService
		prevUnverified = c.conflictLastUnverified
	} else {
		conflictGen = c.conflictGen
	}
	c.mu.Unlock()
	if !conflictFromCache {
		wg.Add(1)
		go func() {
			defer wg.Done()
			checkCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
			defer cancel()
			conflict = c.opts.ConflictCheck(checkCtx)
		}()
	}
	reply, err := runtimeStatus(ctx, c.path)
	service := core.ServiceUnavailable
	dns, pid := "", ""
	fields := strings.Fields(reply)
	if err == nil && len(fields) > 0 {
		switch fields[0] {
		case "connected":
			service = core.ServiceRunning
		case "disconnected":
			service = core.ServiceStopped
		}
		for _, f := range fields[1:] {
			if strings.HasPrefix(f, "dns=") {
				dns = strings.TrimPrefix(f, "dns=")
			}
			if strings.HasPrefix(f, "pid=") {
				pid = f
			}
		}
	}
	if ctx.Err() != nil {
		wg.Wait()
		return cfg, ""
	}
	known, supported, fallback := false, false, false
	if !c.opts.ExternalCore && service != core.ServiceUnavailable {
		known, supported, fallback = runtimeRecoveryStatus(ctx, c.path, cfg, c.cachedRegionalDNSCheck)
	}
	wg.Wait()
	c.mu.Lock()
	unverified := service == core.ServiceRunning && c.state.Probe == core.ProbeUnverified
	c.mu.Unlock()
	if conflictFromCache {
		if service != prevService || (service == core.ServiceRunning && unverified != prevUnverified) {
			c.invalidateConflictCache()
			checkCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
			conflict = c.checkConflictLive(checkCtx, service, unverified)
			cancel()
		}
	} else if ctx.Err() == nil {
		c.mu.Lock()
		if c.conflictGen == conflictGen {
			c.conflictCached = true
			c.conflictValue = conflict
			c.conflictCheckedAt = c.now()
			c.conflictLastService = service
			c.conflictLastUnverified = unverified
		}
		c.mu.Unlock()
	}
	c.updateIfChanged(func(s *Snapshot) bool {
		if !c.visible || ctx.Err() != nil {
			return false
		}
		changed := !s.Observing || s.Service != service || s.DNS != dns || s.Conflict != conflict || s.ConfigReady != ready
		s.Observing = true
		s.Service, s.DNS, s.Conflict, s.ConfigReady = service, dns, conflict, ready
		if service != core.ServiceRunning {
			if len(s.Connections) > 0 || s.ConnectionsState != "" {
				changed = true
			}
			clearConnections(s)
		}
		if known {
			wantUpgrade := !supported
			if s.Health.UpgradeRequired != wantUpgrade || s.Health.FallbackAvailable != fallback {
				s.Health.UpgradeRequired = wantUpgrade
				s.Health.FallbackAvailable = fallback
				changed = true
			}
		}
		if service != core.ServiceRunning {
			if s.APIReady || len(s.Groups) > 0 || s.Mode != "" || len(s.Modes) > 0 || s.Probe != core.ProbeIdle || s.ProbePath != "" || (s.Traffic != Traffic{}) {
				changed = true
			}
			s.APIReady = false
			s.Groups = nil
			s.Mode = ""
			s.Modes = nil
			s.Probe = core.ProbeIdle
			s.ProbePath = ""
			s.Traffic = Traffic{}
		}
		return changed
	})
	if service != core.ServiceRunning || !ready {
		return cfg, ""
	}
	return cfg, fmt.Sprintf("%s:%s", cfgHash, pid)
}

func (c *Controller) refreshExternal(ctx context.Context, cfg *config.Config, ready bool, cfgHash string) (*config.Config, string) {
	service := core.ServiceUnavailable
	if ready {
		if c.currentLiveClient() != nil {
			service = core.ServiceRunning
		} else {
			probeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
			client, err := sbclient.Dial(probeCtx, cfg.API.URL, cfg.API.Secret)
			cancel()
			if err == nil {
				service = core.ServiceRunning
				client.Close()
			}
		}
	}
	c.updateIfChanged(func(s *Snapshot) bool {
		if !c.visible || ctx.Err() != nil {
			return false
		}
		changed := !s.Observing || s.Service != service || s.ConfigReady != ready || s.Conflict
		s.Observing = true
		s.Service, s.ConfigReady, s.Conflict = service, ready, false
		if service != core.ServiceRunning {
			if len(s.Connections) > 0 || s.ConnectionsState != "" || s.APIReady || len(s.Groups) > 0 || s.Mode != "" || len(s.Modes) > 0 || s.Probe != core.ProbeIdle || s.ProbePath != "" || (s.Traffic != Traffic{}) {
				changed = true
			}
			clearConnections(s)
			s.APIReady = false
			s.Groups = nil
			s.Mode = ""
			s.Modes = nil
			s.Probe = core.ProbeIdle
			s.ProbePath = ""
			s.Traffic = Traffic{}
		}
		return changed
	})
	if service != core.ServiceRunning {
		return cfg, ""
	}
	return cfg, fmt.Sprintf("external:%s", cfgHash)
}

func (c *Controller) watchProbe(ctx context.Context, cfg *config.Config, epoch uint64) {
	failures := 0
	for ctx.Err() == nil {
		c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
			if s.Probe != core.ProbeReachable && s.Probe != core.ProbeChecking {
				s.Probe = core.ProbeChecking
				return true
			}
			return false
		})
		outcome := ProbeNetwork(ctx, cfg, c.opts.ProbeURLs)
		if ctx.Err() != nil {
			return
		}
		c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
			if s.Probe == outcome.State && s.ProbePath == outcome.Path {
				return false
			}
			s.Probe = outcome.State
			s.ProbePath = outcome.Path
			return true
		})
		delay := core.ProbeSuccessRefresh
		if outcome.State == core.ProbeReachable {
			failures = 0
		} else {
			failures++
			delay = core.NextProbeRetry(failures)
		}
		if !wait(ctx, delay) {
			return
		}
	}
}

func (c *Controller) watchAPI(ctx context.Context, cfg *config.Config, epoch uint64) {
	for ctx.Err() == nil {
		dialCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
		client, err := sbclient.Dial(dialCtx, cfg.API.URL, cfg.API.Secret)
		cancel()
		if err == nil {
			c.streamAPI(ctx, client, epoch)
			client.Close()
		}
		c.updateSession(epoch, func(s *Snapshot) {
			s.APIReady = false
			s.Groups = nil
			s.Mode = ""
			s.Modes = nil
			s.Traffic = Traffic{}
		})
		if !wait(ctx, time.Second) {
			return
		}
	}
}

func (c *Controller) streamAPI(ctx context.Context, client *sbclient.Client, epoch uint64) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	groups, groupErrors := client.SubscribeGroups(ctx)
	modes, modeErrors := client.SubscribeClashMode(ctx)
	modeCtx, modeCancel := context.WithTimeout(ctx, 4*time.Second)
	mode, err := client.ClashModeStatus(modeCtx)
	modeCancel()
	if err != nil {
		return
	}
	c.updateSession(epoch, func(s *Snapshot) { s.Mode = mode.CurrentMode; s.Modes = append([]string(nil), mode.ModeList...) })
	c.setLiveClient(client, epoch)
	defer c.clearLiveClient(client)
	trafficDone := make(chan struct{})
	go func() { defer close(trafficDone); c.watchTraffic(ctx, client, epoch) }()
	defer func() { cancel(); <-trafficDone }()
	for {
		select {
		case <-ctx.Done():
			return
		case <-groupErrors:
			return
		case <-modeErrors:
			return
		case value, ok := <-modes:
			if !ok {
				return
			}
			c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
				if s.Mode == value.Mode {
					return false
				}
				s.Mode = value.Mode
				return true
			})
		case value, ok := <-groups:
			if !ok {
				return
			}
			c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
				changed := !s.APIReady || !daemonGroupsEqual(s.Groups, value.Group)
				s.APIReady = true
				s.Groups = value.Group
				for _, g := range value.Group {
					for _, item := range g.Items {
						if start, pending := c.testStarted[item.Tag]; pending && item.UrlTestTime > 0 && item.UrlTestTime >= start.Unix() {
							nextStatus := core.StatusFromLatency(item.UrlTestDelay, false)
							if item.UrlTestDelay == 0 {
								nextStatus = core.NodeFailed
							}
							if s.Tests[item.Tag] != nextStatus {
								s.Tests[item.Tag] = nextStatus
								changed = true
							}
							delete(c.testStarted, item.Tag)
						}
					}
				}
				return changed
			})
		}
	}
}

func daemonGroupsEqual(a, b []*daemon.Group) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		ga, gb := a[i], b[i]
		if (ga == nil) != (gb == nil) {
			return false
		}
		if ga == nil {
			continue
		}
		if ga.Tag != gb.Tag || ga.Type != gb.Type || ga.Selectable != gb.Selectable || ga.Selected != gb.Selected || ga.IsExpand != gb.IsExpand || len(ga.Items) != len(gb.Items) {
			return false
		}
		for j := range ga.Items {
			ia, ib := ga.Items[j], gb.Items[j]
			if (ia == nil) != (ib == nil) {
				return false
			}
			if ia == nil {
				continue
			}
			if ia.Tag != ib.Tag || ia.Type != ib.Type || ia.UrlTestTime != ib.UrlTestTime || ia.UrlTestDelay != ib.UrlTestDelay {
				return false
			}
		}
	}
	return true
}

func (c *Controller) watchTraffic(ctx context.Context, client *sbclient.Client, epoch uint64) {
	for ctx.Err() == nil {
		visible, changed := c.visibility()
		if !visible {
			select {
			case <-ctx.Done():
				return
			case <-changed:
				continue
			}
		}
		streamCtx, cancel := context.WithCancel(ctx)
		values, failures := client.SubscribeStatus(streamCtx, 2*time.Second)
	stream:
		for {
			select {
			case <-ctx.Done():
				cancel()
				return
			case <-changed:
				break stream
			case <-failures:
				break stream
			case value, ok := <-values:
				if !ok {
					break stream
				}
				next := Traffic{value.TrafficAvailable, value.Uplink, value.Downlink, value.UplinkTotal, value.DownlinkTotal}
				c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
					if s.Traffic == next {
						return false
					}
					s.Traffic = next
					return true
				})
			}
		}
		cancel()
		c.updateSessionIfChanged(epoch, func(s *Snapshot) bool {
			if s.Traffic == (Traffic{}) {
				return false
			}
			s.Traffic = Traffic{}
			return true
		})
		if !wait(ctx, 100*time.Millisecond) {
			return
		}
	}
}

func (c *Controller) expireTests() {
	c.updateIfChanged(func(s *Snapshot) bool {
		if len(c.testStarted) == 0 {
			return false
		}
		changed := false
		for tag, start := range c.testStarted {
			if time.Since(start) > sbclient.URLTestNodeWait {
				if s.Tests[tag] != core.NodeFailed {
					s.Tests[tag] = core.NodeFailed
					changed = true
				}
				delete(c.testStarted, tag)
			}
		}
		return changed
	})
}

func (c *Controller) perform(ctx context.Context, name string, fn func(context.Context) error) error {
	if !c.operation.TryLock() {
		return errors.New("another action is in progress")
	}
	defer c.operation.Unlock()
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	defer func() {
		select {
		case c.refreshRequested <- struct{}{}:
		default:
		}
	}()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	progress := core.Progressf("%s…", name)
	c.update(func(s *Snapshot) { s.Busy = name; s.Notice = progress })
	err := fn(ctx)
	c.update(func(s *Snapshot) {
		s.Busy = ""
		// Actions may install a safe, more specific result (for example queued
		// route tests). Never replace that acknowledgement with generic success.
		if s.Notice.Text != progress.Text || s.Notice.Kind != progress.Kind {
			return
		}
		if err != nil {
			s.Notice = core.Errorf("%s failed. Refresh the connection and try again.", name)
		} else {
			s.Notice = core.Successf("%s completed", name)
		}
	})
	return err
}

func (c *Controller) Connect(ctx context.Context) error {
	if c.opts.ExternalCore {
		return errors.New("the core is managed by an external service")
	}
	return c.perform(ctx, "Connecting", func(ctx context.Context) error {
		defer c.invalidateConflictCache()
		if !c.Snapshot().ConfigReady {
			return errors.New("configuration is missing or invalid")
		}
		if c.opts.ConflictCheck(ctx) {
			return errors.New("disconnect Shadowrocket first")
		}
		reply, err := runtimeConnect(c.path)
		if err != nil {
			return err
		}
		if !strings.HasPrefix(reply, "connected") && !strings.HasPrefix(reply, "already running") {
			return errors.New("supervisor did not confirm connection")
		}
		return nil
	})
}
func (c *Controller) Disconnect(ctx context.Context) error {
	if c.opts.ExternalCore {
		return errors.New("the core is managed by an external service")
	}
	return c.perform(ctx, "Disconnecting", func(ctx context.Context) error {
		defer c.invalidateConflictCache()
		reply, err := runtimeDisconnect(ctx, c.path)
		if err != nil {
			return err
		}
		if !strings.HasPrefix(reply, "disconnected") {
			return errors.New("supervisor did not confirm disconnection")
		}
		return nil
	})
}

func isSharedClientTransportError(err error) bool {
	if errors.Is(err, io.EOF) {
		return true
	}
	switch status.Code(err) {
	case codes.Canceled, codes.Unavailable, codes.DeadlineExceeded:
		return true
	default:
		return false
	}
}

func (c *Controller) withAPI(ctx context.Context, fn func(context.Context, *sbclient.Client) error) error {
	if !c.Snapshot().APIReady {
		return errors.New("native API is unavailable")
	}
	actionCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if live := c.currentLiveClient(); live != nil {
		err := fn(actionCtx, live)
		if err == nil || actionCtx.Err() != nil || !isSharedClientTransportError(err) {
			return err
		}
	}
	cfg, err := c.loadAPIConfig()
	if err != nil {
		return err
	}
	client, err := sbclient.Dial(actionCtx, cfg.API.URL, cfg.API.Secret)
	if err != nil {
		return err
	}
	defer client.Close()
	return fn(actionCtx, client)
}
func (c *Controller) SetMode(ctx context.Context, mode string) error {
	return c.perform(ctx, "Changing mode", func(ctx context.Context) error {
		knownModes := c.Snapshot().Modes
		return c.withAPI(ctx, func(ctx context.Context, client *sbclient.Client) error {
			observed, err := ApplyMode(ctx, client, mode, knownModes...)
			if err == nil {
				c.update(func(s *Snapshot) { s.Mode = observed })
			}
			return err
		})
	})
}
func (c *Controller) SelectNode(ctx context.Context, group, tag string) error {
	return c.perform(ctx, "Selecting node", func(ctx context.Context) error {
		snapGroups := c.Snapshot().Groups
		return c.withAPI(ctx, func(ctx context.Context, client *sbclient.Client) error {
			if snapshotHasGroupOutbound(snapGroups, group, tag) {
				return SelectNode(ctx, client, snapGroups, group, tag)
			}
			return SelectGroupOutbound(ctx, client, group, tag)
		})
	})
}
func (c *Controller) Test(ctx context.Context, tag string) error {
	return c.perform(ctx, "Requesting latency test", func(ctx context.Context) error {
		snap := c.Snapshot()
		if !snap.APIReady {
			return errors.New("native API is unavailable")
		}
		found := false
		for _, g := range snap.Groups {
			for _, item := range g.Items {
				if item.Tag == tag {
					found = true
				}
			}
		}
		if !found {
			return errors.New("node is unavailable")
		}
		start := time.Now().Truncate(time.Second).Add(time.Second)
		c.update(func(s *Snapshot) { c.testStarted[tag] = start; s.Tests[tag] = core.NodeTesting })
		if !wait(ctx, time.Until(start)) {
			c.update(func(s *Snapshot) { delete(c.testStarted, tag); s.Tests[tag] = core.NodeFailed })
			return ctx.Err()
		}
		return c.withAPI(ctx, func(ctx context.Context, client *sbclient.Client) error {
			if err := client.URLTest(ctx, tag); err != nil {
				c.update(func(s *Snapshot) { delete(c.testStarted, tag); s.Tests[tag] = core.NodeFailed })
				return err
			}
			return nil
		})
	})
}
