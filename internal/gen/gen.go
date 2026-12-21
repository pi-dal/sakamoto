package gen

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/experiment"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
)

const tailscaleOutboundTag = "direct-tailscale"

var (
	tailscaleIPv4Prefix = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleIPv6Prefix = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
)

// ---------------- Main generation pipeline ----------------

type Options struct {
	// Preflight profile used by mobile before it applies device-specific DNS to the generated base.
	RegionalPreflight *regionaldns.Profile
	SourceFinal       *string // optional output: effective source directive before Experiment overrides
	MobileProvider    bool    // device applies regional DNS at connection time and owns its listeners
	Context           context.Context
	RequireNodes      bool // recovery must not replace proxy routing with an empty placeholder
	ConfPath          string
	CapturedSRNodes   *[]SRNode // export only fields consumed for allowlisted nodes
	ProfileSRNodes    []SRNode  // private mobile profile inputs
	SRJSONPath        string
	NodesFile         string // optional share-link file
	AllowHosts        string // comma-separated manual-node host allowlist
	Cfg               *config.Config
	OutDir            string                                              // output directory (defaults to the active runtime)
	Quiet             bool                                                // suppress stdout so generation does not disrupt the TUI
	OmitLearningProbe bool                                                // mobile providers own their observation and rule lifecycle
	HTTPClient        *http.Client                                        // optional platform-specific fetching policy
	GeoIPCacheDir     string                                              // optional persistent GeoIP cache (mobile; OutDir is temporary)
	LookupProxyIPs    func(context.Context, string) ([]netip.Addr, error) // injectable bounded DNS lookup
	GeneratedConfig   *map[string]any                                     // optional output: final in-memory config map before JSON encoding
	SkipConfigWrite   bool                                                // skip final JSON marshal and config.json disk write
	detectTailscale   func() tailscaleInfo                                // test hook; nil uses detectTailscale()
}

// Run executes configuration generation, sending diagnostics to stdout unless
// o.Quiet is true.
func Run(o Options) error {
	w := io.Writer(os.Stdout)
	if o.Quiet {
		w = io.Discard
	}
	return RunWithReport(o, w)
}

// RunWithReport executes configuration generation while writing progress and
// migration diagnostics to report without global locking across concurrent runs.
func RunWithReport(o Options, report io.Writer) error {
	rep := newReporter(report)
	cfg, out, rulesDir, err := validateRunOptions(o)
	if err != nil {
		return err
	}
	hc, regional, err := prepareHTTPClient(o, cfg)
	if err != nil {
		return err
	}
	tsCh := startTailscaleDetect(cfg.TailscaleOptimize && !o.MobileProvider, o.detectTailscale)

	p, err := loadAndPrepareConf(o.ConfPath, cfg, out, hc, rep)
	if err != nil {
		return err
	}
	ts := waitTailscale(tsCh)
	srsEntries, err := buildRules(p, rulesDir, o.GeoIPCacheDir, hc, ts, rep)
	if err != nil {
		return err
	}
	outbounds, nodes, exitTag, mainMembers, err := buildOutbounds(o, cfg, hc, ts, rep)
	if err != nil {
		return err
	}
	if len(nodes) == 0 {
		return fmt.Errorf("no supported proxy nodes; restore source files before regenerating")
	}

	buckets := classifyRuleSets(p)
	dns, err := buildAndValidateDNS(p, cfg, nodes, outbounds, exitTag, ts, regional)
	if err != nil {
		return err
	}
	routeRules := buildRouteRules(p, cfg, buckets, exitTag, ts)
	inbounds, routeRules, err := buildInbounds(o, cfg, p, ts, routeRules)
	if err != nil {
		return err
	}
	finalTag, learned, routeRules, err := resolveFinalAndLearned(o, cfg, p, out, exitTag, routeRules)
	if err != nil {
		return err
	}
	apiListen, apiPort, err := parseAPIEndpoint(cfg.API.URL)
	if err != nil {
		return err
	}
	cfgMap := assembleConfig(cfg, apiListen, apiPort, dns, inbounds, outbounds, routeRules, finalTag, srsEntries)
	cfgPath := filepath.Join(out, "config.json")
	if err := finalizeConfigOutput(o, cfg, out, cfgPath, cfgMap, learned); err != nil {
		return err
	}
	chain, err := writeTemplate(out, cfg, mainMembers, rep)
	if err != nil {
		return err
	}
	reportGeneration(p, cfgPath, finalTag, exitTag, chain, rep)
	return nil
}

func validateRunOptions(o Options) (*config.Config, string, string, error) {
	cfg := o.Cfg
	if cfg == nil {
		cfg = config.Default()
	}
	if err := config.ValidateAPISecret(cfg.API.Secret); err != nil {
		return nil, "", "", err
	}
	if err := cfg.ValidateAPIEndpoint(); err != nil {
		return nil, "", "", err
	}
	if err := cfg.ValidateExperiment(); err != nil {
		return nil, "", "", err
	}
	if err := cfg.ValidatePolicy(); err != nil {
		return nil, "", "", err
	}
	if err := cfg.ValidateDNSGuard(); err != nil {
		return nil, "", "", err
	}
	out := o.OutDir
	if out == "" {
		out = config.DefaultDir()
	}
	rulesDir := filepath.Join(out, "rules")
	if err := os.MkdirAll(rulesDir, 0700); err != nil {
		return nil, "", "", err
	}
	return cfg, out, rulesDir, nil
}

func prepareHTTPClient(o Options, cfg *config.Config) (*http.Client, regionaldns.Profile, error) {
	ctx := o.Context
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, regionaldns.Profile{}, err
	}
	hc := o.HTTPClient
	if hc == nil {
		hc = &http.Client{Timeout: 30 * time.Second}
	}
	client := *hc
	client.CheckRedirect = sourceRedirectPolicy(hc.CheckRedirect)
	transport := client.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	regional := cfg.RegionalDNS
	if o.RegionalPreflight != nil {
		regional = *o.RegionalPreflight
	}
	client.Transport = contextTransport{ctx: ctx, base: transport, regional: regional}
	return &client, regional, nil
}

func startTailscaleDetect(enabled bool, detector func() tailscaleInfo) <-chan tailscaleInfo {
	if !enabled {
		return nil
	}
	if detector == nil {
		detector = detectTailscale
	}
	ch := make(chan tailscaleInfo, 1)
	go func() { ch <- detector() }()
	return ch
}

func waitTailscale(ch <-chan tailscaleInfo) tailscaleInfo {
	if ch == nil {
		return tailscaleInfo{}
	}
	return <-ch
}

func loadAndPrepareConf(confPath string, cfg *config.Config, out string, hc *http.Client, rep *reporter) (*parsedConf, error) {
	p, err := parseConf(confPath, hc, rep)
	if err != nil {
		return nil, err
	}
	if err := applyPolicyRules(p, cfg); err != nil {
		return nil, err
	}
	if isRemote(confPath) {
		cache := filepath.Join(out, "imports")
		if err := os.MkdirAll(cache, 0700); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(cache, "macOS.conf"), []byte(p.rawRoot), 0600); err != nil {
			return nil, err
		}
	}
	return p, nil
}

type ruleSetBuckets struct {
	directSets []string
	geoProxy   []string
	rejectSets []string
}

func classifyRuleSets(p *parsedConf) ruleSetBuckets {
	res := ruleSetBuckets{rejectSets: []string{"rs-reject"}}
	if _, ok := p.bk["direct"]; ok {
		res.directSets = append(res.directSets, "rs-direct")
	}
	for _, gp := range p.geoip {
		tag := "geoip-" + strings.ToLower(gp[0])
		switch gp[1] {
		case "reject":
			res.rejectSets = append(res.rejectSets, tag)
		case "proxy":
			res.geoProxy = append(res.geoProxy, tag)
		case "direct":
			res.directSets = append(res.directSets, tag)
		}
	}
	return res
}

func buildAndValidateDNS(p *parsedConf, cfg *config.Config, nodes, outbounds []map[string]any, exitTag string, ts tailscaleInfo, regional regionaldns.Profile) (dnsAssembly, error) {
	dns, err := buildDNS(p, cfg, nodes, exitTag, ts)
	if err != nil {
		return dnsAssembly{}, err
	}
	if cfg.DNSGuard.Enabled {
		for _, server := range dns.servers {
			if server["type"] == "udp" && server["detour"] != nil {
				return dnsAssembly{}, fmt.Errorf("protected DNS requires HTTPS or TLS for proxied resolvers")
			}
		}
	}
	if regional.Domains != "" {
		if err := regional.ValidateResolverServers(dns.servers); err != nil {
			return dnsAssembly{}, err
		}
		if err := regional.ValidateOutboundsMap(outbounds); err != nil {
			return dnsAssembly{}, err
		}
	}
	return dns, nil
}

func buildRouteRules(p *parsedConf, cfg *config.Config, rs ruleSetBuckets, exitTag string, ts tailscaleInfo) []map[string]any {
	routeRules := []map[string]any{
		{"action": "sniff"},
		{"protocol": "dns", "action": "hijack-dns"}, // Globally hijack DNS traffic routed through sing-box.
		{"rule_set": rs.rejectSets, "action": "reject"},
	}
	if ts.Present {
		// Keep Tailscale overlay traffic ahead of ip_is_private (which matches
		// fd7a:115c:a1e0::/48 as ULA) and clash_mode Global/Direct overrides.
		routeRules = append(routeRules,
			map[string]any{"ip_cidr": []string{"100.64.0.0/10", "fd7a:115c:a1e0::/48"}, "action": "route", "outbound": tailscaleOutboundTag},
			map[string]any{"domain_suffix": []string{".ts.net"}, "action": "route", "outbound": tailscaleOutboundTag},
		)
	}
	routeRules = append(routeRules,
		map[string]any{"ip_is_private": true, "action": "route", "outbound": "direct"},
		// Global and Direct take precedence over the ordinary split-routing
		// buckets; private routes and reject/security rules above remain active.
		map[string]any{"clash_mode": "Global", "action": "route", "outbound": exitTag},
		map[string]any{"clash_mode": "Direct", "action": "route", "outbound": "direct"},
	)
	routeRules = append(routeRules, orderedRoutes(p.prefix, exitTag)...)
	if len(rs.geoProxy) > 0 {
		routeRules = append(routeRules, map[string]any{"rule_set": rs.geoProxy, "action": "route", "outbound": exitTag})
	}
	if len(rs.directSets) > 0 {
		routeRules = append(routeRules, map[string]any{"rule_set": rs.directSets, "action": "route", "outbound": "direct"})
	}
	routeRules = append(routeRules, map[string]any{"rule_set": []string{"rs-proxy"}, "action": "route", "outbound": exitTag})
	var udpProtections []map[string]any
	if cfg.BlockSTUN {
		// Reject identified STUN packets that could expose a public mapped address.
		udpProtections = append(udpProtections, map[string]any{"protocol": "stun", "action": "reject"})
	}
	if cfg.BlockQUIC {
		// Reject UDP:443 to fall back to TCP/TLS instead of QUIC over TCP.
		udpProtections = append(udpProtections, map[string]any{"network": "udp", "port": 443, "action": "reject"})
	}
	if len(udpProtections) > 0 {
		routeRules = append(append(append([]map[string]any{}, routeRules[:2]...), udpProtections...), routeRules[2:]...)
	}
	return routeRules
}

func collectTUNBypass(p *parsedConf, ts tailscaleInfo) []string {
	bypass := splitCSV(p.general["bypass-tun"])
	bypass = append(bypass, splitCSV(p.general["tun-excluded-routes"])...)
	// Outbound interface binding keeps the core's sockets off the TUN.
	// Destination-wide exceptions would also bypass the tunnel for unrelated apps.
	if ts.Present {
		for _, c := range []string{"100.64.0.0/10", "fd7a:115c:a1e0::/48"} {
			if !containsStr(bypass, c) {
				bypass = append(bypass, c)
			}
		}
	}
	seen := map[string]bool{}
	dedup := bypass[:0]
	for _, x := range bypass {
		if !seen[x] {
			seen[x] = true
			dedup = append(dedup, x)
		}
	}
	return dedup
}

func buildInbounds(o Options, cfg *config.Config, p *parsedConf, ts tailscaleInfo, routeRules []map[string]any) ([]map[string]any, []map[string]any, error) {
	tun := map[string]any{
		"type": "tun", "tag": "tun-in", "address": []string{"172.18.0.1/30", "fdfe:dcba:9876::1/126"},
		// strict_route corresponds to Shadowrocket TunnelEnforceRoutesKey.
		"auto_route": true, "strict_route": cfg.StrictRoute, "stack": cfg.TunStack,
		"udp_timeout": "5m",
	}
	if bypass := collectTUNBypass(p, ts); len(bypass) > 0 {
		tun["route_exclude_address"] = bypass
	}
	if inc := splitCSV(p.general["tun-included-routes"]); len(inc) > 0 {
		tun["route_address"] = inc // Only route listed prefixes through the TUN.
	}
	inbounds := []map[string]any{tun}
	if cfg.MixedInbound.Enabled && !o.MobileProvider { // SR ProxyServerType/Port + ProxyShareEnabled
		mixed, err := buildMixedInbound(cfg)
		if err != nil {
			return nil, nil, err
		}
		inbounds = append(inbounds, mixed)
	}
	if cfg.DNSGuard.Enabled && !o.MobileProvider {
		inbounds = append(inbounds, map[string]any{"type": "direct", "tag": "protected-dns", "listen": "127.0.0.1", "listen_port": 53})
		routeRules = append([]map[string]any{{"inbound": []string{"protected-dns"}, "action": "hijack-dns"}}, routeRules...)
	}
	return inbounds, routeRules, nil
}

func buildMixedInbound(cfg *config.Config) (map[string]any, error) {
	mixed := map[string]any{"type": "mixed", "tag": "in-mixed", "listen": "127.0.0.1", "listen_port": cfg.MixedInbound.Port}
	if !cfg.MixedInbound.AllowLAN {
		return mixed, nil
	}
	if config.ValidateAPISecret(cfg.MixedInbound.LANPassword) != nil || cfg.MixedInbound.LANPassword == cfg.API.Secret {
		return nil, fmt.Errorf("LAN proxy requires a separate random mixed_inbound.lan_password of at least 32 characters")
	}
	if cfg.SystemProxy.Enabled {
		return nil, fmt.Errorf("disable automatic system proxy before enabling authenticated LAN sharing")
	}
	mixed["listen"] = "0.0.0.0"
	mixed["users"] = []map[string]string{{"username": "sakamoto", "password": cfg.MixedInbound.LANPassword}}
	return mixed, nil
}

func resolveFinalAndLearned(o Options, cfg *config.Config, p *parsedConf, out, exitTag string, routeRules []map[string]any) (string, experiment.State, []map[string]any, error) {
	finalTag := "direct"
	switch strings.ToUpper(strings.TrimSpace(p.final)) {
	case "", "DIRECT":
	case "PROXY":
		finalTag = exitTag
	default:
		return "", experiment.State{}, nil, fmt.Errorf("unsupported FINAL action; choose DIRECT or PROXY before importing")
	}
	if o.SourceFinal != nil {
		*o.SourceFinal = "DIRECT"
		if strings.EqualFold(strings.TrimSpace(p.final), "PROXY") {
			*o.SourceFinal = "PROXY"
		}
	}
	if cfg.Experiment.Mode == "on" {
		finalTag = exitTag
	}
	var learned experiment.State
	if cfg.Experiment.Mode == "auto" || cfg.Experiment.CFRegionBlock {
		var err error
		learned, err = experiment.Load(out)
		if err != nil {
			return "", experiment.State{}, nil, fmt.Errorf("load auto-proxy rules: %w", err)
		}
		if len(learned.Domains) > 0 {
			// Explicit DIRECT/REJECT stay authoritative: learn only the fallback case.
			at := len(routeRules) - 1
			routeRules = append(routeRules, nil)
			copy(routeRules[at+1:], routeRules[at:])
			routeRules[at] = map[string]any{"domain": learned.Domains, "action": "route", "outbound": exitTag}
		}
	}
	return finalTag, learned, routeRules, nil
}

func parseAPIEndpoint(rawURL string) (string, int, error) {
	endpoint, err := url.Parse(rawURL)
	if err != nil {
		return "", 0, err
	}
	apiPort, err := strconv.Atoi(endpoint.Port())
	if err != nil || apiPort < 1 || apiPort > 65535 {
		return "", 0, fmt.Errorf("api.url must use a valid TCP port")
	}
	return endpoint.Hostname(), apiPort, nil
}

func assembleConfig(cfg *config.Config, apiListen string, apiPort int, dns dnsAssembly, inbounds, outbounds, routeRules []map[string]any, finalTag string, srsEntries []map[string]any) map[string]any {
	return map[string]any{
		"log":          map[string]any{"level": cfg.LogLevel, "timestamp": true},
		"experimental": map[string]any{"cache_file": map[string]any{"enabled": true, "path": "sakamoto-mode.db"}},
		"dns": map[string]any{
			"servers": dns.servers,
			"rules":   dns.rules,
			"final":   dns.final, "strategy": "ipv4_only",
		},
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"route": map[string]any{
			"rules": routeRules,
			"final": finalTag, "auto_detect_interface": true, "rule_set": srsEntries,
			"default_domain_resolver": map[string]any{"server": dns.ordinaryResolver, "strategy": "ipv4_only"},
		},
		"services": []map[string]any{{
			"type": "api", "listen": apiListen, "listen_port": apiPort,
			"secret": cfg.API.Secret, "dashboard": map[string]any{"enabled": false},
		}},
	}
}

func finalizeConfigOutput(o Options, cfg *config.Config, out, cfgPath string, cfgMap map[string]any, learned experiment.State) error {
	if !o.OmitLearningProbe && (cfg.Experiment.Mode == "auto" || cfg.Experiment.CFRegionBlock) {
		if err := experiment.PrepareProbeMap(cfgMap); err != nil {
			return fmt.Errorf("prepare learning verification: %w", err)
		}
		if err := experiment.PrepareLiveRulesMap(cfgMap, out, learned.Domains); err != nil {
			return fmt.Errorf("prepare live learning: %w", err)
		}
		if err := experiment.WriteLiveRules(out, learned.Domains); err != nil {
			return err
		}
	}
	if !o.MobileProvider {
		if err := regionaldns.ApplyMap(cfgMap, cfg.RegionalDNS, cfg.DNSGuard.LocalDomains); err != nil {
			return err
		}
	}
	if o.GeneratedConfig != nil {
		*o.GeneratedConfig = cfgMap
	}
	if o.SkipConfigWrite {
		return nil
	}
	b, err := json.MarshalIndent(cfgMap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode sing-box config: %w", err)
	}
	return os.WriteFile(cfgPath, b, 0o600)
}

// detectTailscale checks local installation, runtime state, MagicDNS suffix,
// and active tunnel interface.
type tailscaleInfo struct {
	Present        bool
	MagicDNSSuffix string
	Interface      string
}

type netInterfaceSnapshot struct {
	Name  string
	Flags net.Flags
	Addrs []netip.Prefix
}

func snapshotNetInterfaces() []netInterfaceSnapshot {
	ifs, err := net.Interfaces()
	if err != nil {
		return nil
	}
	snaps := make([]netInterfaceSnapshot, 0, len(ifs))
	for _, iface := range ifs {
		rawAddrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		var prefixes []netip.Prefix
		for _, raw := range rawAddrs {
			switch v := raw.(type) {
			case *net.IPNet:
				if addr, ok := netip.AddrFromSlice(v.IP); ok {
					ones, bits := v.Mask.Size()
					if bits > 0 {
						addr = addr.Unmap()
						if addr.Is4() && bits == 128 {
							ones -= 96
						}
						if p := netip.PrefixFrom(addr, ones); p.IsValid() {
							prefixes = append(prefixes, p)
						}
					}
				}
			case *net.IPAddr:
				if addr, ok := netip.AddrFromSlice(v.IP); ok {
					addr = addr.Unmap()
					prefixes = append(prefixes, netip.PrefixFrom(addr, addr.BitLen()))
				}
			}
		}
		snaps = append(snaps, netInterfaceSnapshot{
			Name:  iface.Name,
			Flags: iface.Flags,
			Addrs: prefixes,
		})
	}
	return snaps
}

func isTunnelInterface(iface netInterfaceSnapshot) bool {
	if iface.Flags&net.FlagPointToPoint != 0 {
		return true
	}
	lower := strings.ToLower(iface.Name)
	return strings.HasPrefix(lower, "utun") || strings.HasPrefix(lower, "tailscale")
}

func findTailscaleInterface(ifaces []netInterfaceSnapshot, tailscaleIPs []netip.Addr, allowCGNATFallback bool) string {
	active := make([]netInterfaceSnapshot, 0, len(ifaces))
	for _, iface := range ifaces {
		if iface.Name == "" || iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		active = append(active, iface)
	}
	// 1. Exact match against IPs reported by `tailscale status --json`.
	if len(tailscaleIPs) > 0 {
		want := make(map[netip.Addr]bool, len(tailscaleIPs))
		for _, ip := range tailscaleIPs {
			if ip.IsValid() {
				want[ip.Unmap()] = true
			}
		}
		for _, iface := range active {
			for _, p := range iface.Addrs {
				if want[p.Addr().Unmap()] {
					return iface.Name
				}
			}
		}
	}
	// 2. Tailscale's unique ULA prefix fd7a:115c:a1e0::/48 avoids CGNAT collisions.
	for _, iface := range active {
		for _, p := range iface.Addrs {
			if tailscaleIPv6Prefix.Contains(p.Addr().Unmap()) {
				return iface.Name
			}
		}
	}
	// 3. Fallback to 100.64.0.0/10 only on tunnel interfaces when Tailscale is
	// known to be installed, avoiding ISP CGNAT on physical NICs like en0.
	if allowCGNATFallback {
		for _, iface := range active {
			if !isTunnelInterface(iface) {
				continue
			}
			for _, p := range iface.Addrs {
				if tailscaleIPv4Prefix.Contains(p.Addr().Unmap()) {
					return iface.Name
				}
			}
		}
	}
	return ""
}

func detectTailscale() tailscaleInfo {
	var ts tailscaleInfo
	_, errApp := os.Stat("/Applications/Tailscale.app")
	cli, errCli := exec.LookPath("tailscale")
	if errCli != nil {
		if b, err := os.ReadDir("/Applications/Tailscale.app/Contents/MacOS"); err == nil && len(b) > 0 {
			cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
		}
	}
	ts.Present = errApp == nil || cli != ""
	var tsIPs []netip.Addr
	stopped := false
	if cli != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(ctx, cli, "status", "--json").Output(); err == nil {
			var st struct {
				MagicDNSSuffix string   `json:"MagicDNSSuffix"`
				BackendState   string   `json:"BackendState"`
				TailscaleIPs   []string `json:"TailscaleIPs"`
				Self           struct {
					TailscaleIPs []string `json:"TailscaleIPs"`
				} `json:"Self"`
			}
			if json.Unmarshal(out, &st) == nil {
				ts.MagicDNSSuffix = st.MagicDNSSuffix
				if st.BackendState == "Running" {
					ts.Present = true
				} else if st.BackendState != "" {
					stopped = true
				}
				rawIPs := st.TailscaleIPs
				if len(rawIPs) == 0 {
					rawIPs = st.Self.TailscaleIPs
				}
				for _, raw := range rawIPs {
					if addr, err := netip.ParseAddr(strings.TrimSpace(raw)); err == nil {
						tsIPs = append(tsIPs, addr.Unmap())
					}
				}
			}
		}
	}
	if !stopped {
		if iface := findTailscaleInterface(snapshotNetInterfaces(), tsIPs, ts.Present); iface != "" {
			ts.Interface = iface
			ts.Present = true
		}
	}
	return ts
}

func containsStr(s []string, v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}

func bkAdd(bk buckets, tgt, kind, val string) {
	if bk[tgt] == nil {
		bk[tgt] = map[string]map[string]bool{}
	}
	if bk[tgt][kind] == nil {
		bk[tgt][kind] = map[string]bool{}
	}
	bk[tgt][kind][val] = true
}

// parseShareLinks parses nodes.txt and groups VLESS Reality nodes in RealityAuto.
