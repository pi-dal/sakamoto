package gen

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/miekg/dns"
	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/experiment"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
	"github.com/sagernet/sing-box/common/srs"
)

func TestFindTailscaleInterface(t *testing.T) {
	upP2P := net.FlagUp | net.FlagPointToPoint | net.FlagRunning
	upBroadcast := net.FlagUp | net.FlagBroadcast | net.FlagRunning
	downP2P := net.FlagPointToPoint

	t.Run("exact_ip_match_beats_unrelated_cgnat_tunnel", func(t *testing.T) {
		ifaces := []netInterfaceSnapshot{
			{Name: "utun3", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.64.1.2/32")}},
			{Name: "utun9", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.90.0.10/32")}},
		}
		got := findTailscaleInterface(ifaces, []netip.Addr{netip.MustParseAddr("100.90.0.10")}, true)
		if got != "utun9" {
			t.Fatalf("got %q, want utun9", got)
		}
	})

	t.Run("ignores_down_and_loopback_interfaces", func(t *testing.T) {
		ifaces := []netInterfaceSnapshot{
			{Name: "lo0", Flags: net.FlagUp | net.FlagLoopback, Addrs: []netip.Prefix{netip.MustParsePrefix("100.90.0.10/32")}},
			{Name: "utun2", Flags: downP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.90.0.10/32"), netip.MustParsePrefix("fd7a:115c:a1e0::10/48")}},
			{Name: "utun7", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.90.0.10/32")}},
		}
		got := findTailscaleInterface(ifaces, []netip.Addr{netip.MustParseAddr("100.90.0.10")}, true)
		if got != "utun7" {
			t.Fatalf("got %q, want utun7", got)
		}
	})

	t.Run("ula_fallback_beats_unrelated_cgnat_tunnel_without_cli_ips", func(t *testing.T) {
		ifaces := []netInterfaceSnapshot{
			{Name: "en0", Flags: upBroadcast, Addrs: []netip.Prefix{netip.MustParsePrefix("100.64.20.5/16")}},
			{Name: "utun3", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.64.1.2/32")}},
			{Name: "utun8", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("fd7a:115c:a1e0::5f38:1/48")}},
		}
		got := findTailscaleInterface(ifaces, nil, true)
		if got != "utun8" {
			t.Fatalf("got %q, want utun8", got)
		}
	})

	t.Run("cgnat_fallback_ignores_physical_nic_and_requires_permission", func(t *testing.T) {
		ifaces := []netInterfaceSnapshot{
			{Name: "en0", Flags: upBroadcast, Addrs: []netip.Prefix{netip.MustParsePrefix("100.64.20.5/16")}},
			{Name: "utun5", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("100.88.1.9/32")}},
		}
		if got := findTailscaleInterface(ifaces, nil, false); got != "" {
			t.Fatalf("allowCGNATFallback=false got %q, want empty", got)
		}
		if got := findTailscaleInterface(ifaces, nil, true); got != "utun5" {
			t.Fatalf("allowCGNATFallback=true got %q, want utun5", got)
		}
		onlyPhysical := []netInterfaceSnapshot{ifaces[0]}
		if got := findTailscaleInterface(onlyPhysical, nil, true); got != "" {
			t.Fatalf("physical CGNAT NIC matched %q, want empty", got)
		}
	})

	t.Run("returns_empty_when_tailscale_stopped", func(t *testing.T) {
		ifaces := []netInterfaceSnapshot{
			{Name: "en0", Flags: upBroadcast, Addrs: []netip.Prefix{netip.MustParsePrefix("192.168.1.20/24")}},
			{Name: "utun14", Flags: upP2P, Addrs: []netip.Prefix{netip.MustParsePrefix("172.18.0.1/30")}},
		}
		got := findTailscaleInterface(ifaces, []netip.Addr{netip.MustParseAddr("100.90.0.10")}, true)
		if got != "" {
			t.Fatalf("got %q, want empty", got)
		}
	})
}

func TestTailscaleOptimizeGeneratedConfigLayout(t *testing.T) {
	dir := t.TempDir()
	conf := filepath.Join(dir, "rules.conf")
	nodes := filepath.Join(dir, "nodes.txt")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nDOMAIN-SUFFIX,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.TailscaleOptimize = true
	cfg.ChainEnabled = false
	cfg.DNSGuard.Enabled = true
	cfg.MixedInbound.Enabled = true

	fakeTS := func() tailscaleInfo {
		return tailscaleInfo{
			Present:        true,
			MagicDNSSuffix: "tail-example.ts.net",
			Interface:      "utun9",
		}
	}

	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: fakeTS}); err != nil {
		t.Fatalf("Run with TailscaleOptimize + DNSGuard failed: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}

	// 1. route.auto_detect_interface must stay true.
	route := doc["route"].(map[string]any)
	if route["auto_detect_interface"] != true {
		t.Fatalf("auto_detect_interface = %v, want true", route["auto_detect_interface"])
	}

	// 2. Outbounds must include dedicated direct-tailscale bound to the detected
	// interface with domain_resolver=ts-dns, while keeping generic direct unbound.
	outbounds := doc["outbounds"].([]any)
	var tsOut, plainDirect map[string]any
	for _, item := range outbounds {
		m := item.(map[string]any)
		switch m["tag"] {
		case "direct-tailscale":
			tsOut = m
		case "direct":
			plainDirect = m
		}
	}
	if tsOut == nil {
		t.Fatal("missing dedicated direct-tailscale outbound")
	}
	if tsOut["type"] != "direct" {
		t.Fatalf("direct-tailscale type = %v, want direct", tsOut["type"])
	}
	if tsOut["bind_interface"] != "utun9" {
		t.Fatalf("direct-tailscale bind_interface = %v, want utun9", tsOut["bind_interface"])
	}
	if tsOut["domain_resolver"] != "ts-dns" {
		t.Fatalf("direct-tailscale domain_resolver = %v, want ts-dns", tsOut["domain_resolver"])
	}
	if _, hasBind := plainDirect["bind_interface"]; hasBind {
		t.Fatalf("generic direct outbound must not set bind_interface: %v", plainDirect)
	}

	// 3. ts-dns must NOT set detour (which breaks DNSGuard & svc dnsPlanFor),
	// and must bind the detected Tailscale interface directly.
	dnsMap := doc["dns"].(map[string]any)
	var tsDNS map[string]any
	for _, item := range dnsMap["servers"].([]any) {
		m := item.(map[string]any)
		if m["tag"] == "ts-dns" {
			tsDNS = m
			break
		}
	}
	if tsDNS == nil {
		t.Fatal("missing ts-dns server")
	}
	if _, hasDetour := tsDNS["detour"]; hasDetour {
		t.Fatalf("ts-dns must not use detour (breaks DNSGuard validation): %v", tsDNS)
	}
	if tsDNS["bind_interface"] != "utun9" {
		t.Fatalf("ts-dns bind_interface = %v, want utun9", tsDNS["bind_interface"])
	}

	// 4. Tailscale route rules must be split into two separate rules (ip_cidr and
	// domain_suffix) and placed BEFORE ip_is_private, clash_mode Global/Direct,
	// rs-direct, and rs-proxy.
	rules := route["rules"].([]any)
	idxCIDR, idxSuffix, idxPrivate, idxGlobal, idxDirectMode, idxDirectSet, idxProxySet := -1, -1, -1, -1, -1, -1, -1
	for i, item := range rules {
		r := item.(map[string]any)
		if r["outbound"] == "direct-tailscale" {
			if _, hasCIDR := r["ip_cidr"]; hasCIDR {
				if _, hasDomain := r["domain_suffix"]; hasDomain {
					t.Fatalf("Tailscale rule must not combine ip_cidr and domain_suffix in one rule: %v", r)
				}
				idxCIDR = i
			}
			if _, hasDomain := r["domain_suffix"]; hasDomain {
				idxSuffix = i
				gotSuffixes, _ := r["domain_suffix"].([]any)
				if len(gotSuffixes) != 1 || gotSuffixes[0] != ".ts.net" {
					t.Fatalf("Tailscale domain_suffix = %v, want [\".ts.net\"]", gotSuffixes)
				}
			}
		}
		if r["ip_is_private"] == true {
			idxPrivate = i
		}
		if r["clash_mode"] == "Global" {
			idxGlobal = i
		}
		if r["clash_mode"] == "Direct" {
			idxDirectMode = i
		}
		if rs, ok := r["rule_set"].([]any); ok {
			for _, tag := range rs {
				if tag == "rs-direct" && idxDirectSet < 0 {
					idxDirectSet = i
				}
				if tag == "rs-proxy" && idxProxySet < 0 {
					idxProxySet = i
				}
			}
		}
	}
	if idxCIDR < 0 || idxSuffix < 0 {
		t.Fatalf("missing split Tailscale route rules: idxCIDR=%d idxSuffix=%d", idxCIDR, idxSuffix)
	}
	for _, anchor := range []struct {
		name string
		idx  int
	}{
		{"ip_is_private", idxPrivate},
		{"clash_mode:Global", idxGlobal},
		{"clash_mode:Direct", idxDirectMode},
		{"rs-direct", idxDirectSet},
		{"rs-proxy", idxProxySet},
	} {
		if anchor.idx < 0 {
			t.Fatalf("missing expected route rule anchor %s", anchor.name)
		}
		if idxCIDR >= anchor.idx || idxSuffix >= anchor.idx {
			t.Fatalf("Tailscale rules (%d, %d) must precede %s (%d)", idxCIDR, idxSuffix, anchor.name, anchor.idx)
		}
	}

	// 5. Generic rs-direct must NOT contain Tailscale CIDRs anymore.
	srsFile, err := os.Open(filepath.Join(dir, "rules", "direct.srs"))
	if err != nil {
		t.Fatal(err)
	}
	plainDirectSRS, err := srs.Read(srsFile, false)
	_ = srsFile.Close()
	if err != nil {
		t.Fatalf("read direct.srs: %v", err)
	}
	for _, hr := range plainDirectSRS.Options.Rules {
		for _, cidr := range hr.DefaultOptions.IPCIDR {
			if cidr == "100.64.0.0/10" || cidr == "fd7a:115c:a1e0::/48" {
				t.Fatalf("generic direct.srs still contains Tailscale CIDR %s", cidr)
			}
		}
	}

	// 6. RegionalDNS verification must remain compatible with Tailscale routing.
	pin, err := regionaldns.RelayFingerprint(raw, "Approved")
	if err != nil {
		t.Fatalf("RelayFingerprint: %v", err)
	}
	cfg.RegionalDNS = regionaldns.Profile{
		Domains:          "voice.example",
		ResolverIP:       "192.0.2.31",
		TLSName:          "resolver.example",
		Relay:            "Approved",
		RelayFingerprint: pin,
	}
	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: fakeTS}); err != nil {
		t.Fatalf("Run with TailscaleOptimize + DNSGuard + RegionalDNS failed: %v", err)
	}
	rawRegional, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := regionaldns.Verify(rawRegional, cfg.RegionalDNS, cfg.DNSGuard.LocalDomains); err != nil {
		t.Fatalf("regionaldns.Verify failed: %v", err)
	}

	// 7. Native sing-box check must pass on the generated config.
	if engine, err := exec.LookPath("sing-box"); err == nil {
		if out, err := exec.Command(engine, "check", "-D", dir, "-c", filepath.Join(dir, "config.json")).CombinedOutput(); err != nil {
			t.Fatalf("sing-box check failed: %v\n%s", err, out)
		}
	}
}

func TestTailscaleStoppedAndDisabledEdgeCases(t *testing.T) {
	t.Run("installed_but_stopped_omits_bind_interface", func(t *testing.T) {
		dir := t.TempDir()
		conf := filepath.Join(dir, "rules.conf")
		nodes := filepath.Join(dir, "nodes.txt")
		if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.TailscaleOptimize = true
		cfg.ChainEnabled = false
		cfg.DNSGuard.Enabled = true

		stoppedTS := func() tailscaleInfo {
			return tailscaleInfo{Present: true, MagicDNSSuffix: "tail-example.ts.net", Interface: ""}
		}
		if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: stoppedTS}); err != nil {
			t.Fatalf("Run with stopped Tailscale failed: %v", err)
		}
		raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		for _, item := range doc["outbounds"].([]any) {
			m := item.(map[string]any)
			if m["tag"] == "direct-tailscale" {
				if _, hasBind := m["bind_interface"]; hasBind {
					t.Fatalf("stopped Tailscale must omit bind_interface on direct-tailscale: %v", m)
				}
				if m["domain_resolver"] != "ts-dns" {
					t.Fatalf("direct-tailscale domain_resolver = %v, want ts-dns", m["domain_resolver"])
				}
			}
		}
		for _, item := range doc["dns"].(map[string]any)["servers"].([]any) {
			m := item.(map[string]any)
			if m["tag"] == "ts-dns" {
				if _, hasBind := m["bind_interface"]; hasBind {
					t.Fatalf("stopped Tailscale must omit bind_interface on ts-dns: %v", m)
				}
			}
		}
		if engine, err := exec.LookPath("sing-box"); err == nil {
			if out, err := exec.Command(engine, "check", "-D", dir, "-c", filepath.Join(dir, "config.json")).CombinedOutput(); err != nil {
				t.Fatalf("sing-box check failed: %v\n%s", err, out)
			}
		}
	})

	t.Run("non_ts_net_magic_dns_suffix_does_not_diverge_route_from_dns", func(t *testing.T) {
		dir := t.TempDir()
		conf := filepath.Join(dir, "rules.conf")
		nodes := filepath.Join(dir, "nodes.txt")
		if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.TailscaleOptimize = true
		cfg.ChainEnabled = false
		cfg.DNSGuard.Enabled = true
		customTS := func() tailscaleInfo {
			return tailscaleInfo{Present: true, MagicDNSSuffix: "example.beta.tailscale.net", Interface: "utun9"}
		}
		if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: customTS}); err != nil {
			t.Fatalf("Run: %v", err)
		}
		raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		for _, item := range doc["route"].(map[string]any)["rules"].([]any) {
			r := item.(map[string]any)
			if r["outbound"] == "direct-tailscale" {
				if suffixes, ok := r["domain_suffix"].([]any); ok {
					if len(suffixes) != 1 || suffixes[0] != ".ts.net" {
						t.Fatalf("route domain_suffix = %v, want only [\".ts.net\"] to stay consistent with ts-dns and DNSGuard", suffixes)
					}
				}
			}
		}
	})

	t.Run("mobile_provider_skips_host_tailscale_optimization", func(t *testing.T) {
		dir := t.TempDir()
		conf := filepath.Join(dir, "rules.conf")
		nodes := filepath.Join(dir, "nodes.txt")
		if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.TailscaleOptimize = true
		cfg.ChainEnabled = false
		neverCalled := func() tailscaleInfo {
			t.Error("detectTailscale should not be invoked when MobileProvider is true")
			return tailscaleInfo{Present: true, MagicDNSSuffix: "tail-example.ts.net", Interface: "utun9"}
		}
		if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, MobileProvider: true, OmitLearningProbe: true, detectTailscale: neverCalled}); err != nil {
			t.Fatalf("Run: %v", err)
		}
		raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
		if err != nil {
			t.Fatal(err)
		}
		for _, forbidden := range []string{"direct-tailscale", "ts-dns", "bind_interface", "100.64.0.0/10", "fd7a:115c:a1e0::/48"} {
			if bytes.Contains(raw, []byte(forbidden)) {
				t.Fatalf("MobileProvider export leaked host Tailscale artifact %q:\n%s", forbidden, raw)
			}
		}
	})

	t.Run("tailscale_optimize_false_emits_no_tailscale_entries", func(t *testing.T) {
		dir := t.TempDir()
		conf := filepath.Join(dir, "rules.conf")
		nodes := filepath.Join(dir, "nodes.txt")
		if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.TailscaleOptimize = false
		cfg.ChainEnabled = false
		neverCalled := func() tailscaleInfo {
			t.Error("detectTailscale should not be invoked when TailscaleOptimize is false")
			return tailscaleInfo{}
		}
		if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: neverCalled}); err != nil {
			t.Fatalf("Run: %v", err)
		}
		raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
		if err != nil {
			t.Fatal(err)
		}
		if bytes.Contains(raw, []byte("direct-tailscale")) || bytes.Contains(raw, []byte("ts-dns")) {
			t.Fatalf("TailscaleOptimize=false emitted Tailscale artifacts:\n%s", raw)
		}
	})
}

func startTestDNSServer(t *testing.T, answers map[string]string) int {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	mux := dns.NewServeMux()
	mux.HandleFunc(".", func(w dns.ResponseWriter, req *dns.Msg) {
		resp := new(dns.Msg)
		resp.SetReply(req)
		if len(req.Question) > 0 {
			q := req.Question[0]
			name := strings.ToLower(strings.TrimSuffix(q.Name, "."))
			if ipStr, ok := answers[name]; ok {
				if q.Qtype == dns.TypeA || q.Qtype == dns.TypeANY {
					rr, err := dns.NewRR(fmt.Sprintf("%s 60 IN A %s", q.Name, ipStr))
					if err == nil {
						resp.Answer = append(resp.Answer, rr)
					}
				}
			} else {
				resp.SetRcode(req, dns.RcodeNameError)
			}
		}
		_ = w.WriteMsg(resp)
	})
	srv := &dns.Server{PacketConn: pc, Handler: mux}
	go func() { _ = srv.ActivateAndServe() }()
	t.Cleanup(func() { _ = srv.Shutdown() })
	return pc.LocalAddr().(*net.UDPAddr).Port
}

func startMarkerSOCKS(t *testing.T, marker string) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				_ = c.SetDeadline(time.Now().Add(5 * time.Second))
				var header [2]byte
				if _, err := io.ReadFull(c, header[:]); err != nil || header[0] != 5 {
					return
				}
				if _, err := io.CopyN(io.Discard, c, int64(header[1])); err != nil {
					return
				}
				if _, err := c.Write([]byte{5, 0}); err != nil {
					return
				}
				var req [4]byte
				if _, err := io.ReadFull(c, req[:]); err != nil || req[1] != 1 {
					return
				}
				switch req[3] {
				case 1:
					if _, err := io.CopyN(io.Discard, c, 4); err != nil {
						return
					}
				case 4:
					if _, err := io.CopyN(io.Discard, c, 16); err != nil {
						return
					}
				case 3:
					var n [1]byte
					if _, err := io.ReadFull(c, n[:]); err != nil {
						return
					}
					if _, err := io.CopyN(io.Discard, c, int64(n[0])); err != nil {
						return
					}
				default:
					return
				}
				if _, err := io.CopyN(io.Discard, c, 2); err != nil {
					return
				}
				if _, err := c.Write([]byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 0}); err != nil {
					return
				}
				if _, err := http.ReadRequest(bufio.NewReader(c)); err != nil {
					return
				}
				_, _ = fmt.Fprintf(c, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(marker), marker)
			}(conn)
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

func TestTailscaleRealSingBoxRoutingPrecedenceAndDomainResolver(t *testing.T) {
	if _, err := exec.LookPath("sing-box"); err != nil {
		t.Skip("sing-box is required for native Tailscale routing verification")
	}

	dir := t.TempDir()
	conf := filepath.Join(dir, "rules.conf")
	nodes := filepath.Join(dir, "nodes.txt")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.google/dns-query\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes, []byte("socks://203.0.113.10:9000#Exit\n"), 0600); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.TailscaleOptimize = true
	cfg.DNSGuard.Enabled = true
	cfg.MixedInbound.Enabled = true
	cfg.ChainEnabled = false

	fakeTS := func() tailscaleInfo {
		return tailscaleInfo{Present: true, MagicDNSSuffix: "tail-example.ts.net", Interface: "utun9"}
	}
	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true, detectTailscale: fakeTS}); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	exitTag, err := experiment.ProxyOutbound(raw)
	if err != nil {
		t.Fatal(err)
	}

	// Subtest 1: Routing precedence across Rule, Global, and Direct modes
	// (including IPv6 ULA vs ip_is_private and apex ts.net isolation).
	t.Run("precedence_across_modes", func(t *testing.T) {
		var generated map[string]any
		if err := json.Unmarshal(raw, &generated); err != nil {
			t.Fatal(err)
		}
		proxyMarker := startMarkerSOCKS(t, "PROXY")
		tsMarker := startMarkerSOCKS(t, "TAILSCALE")
		directSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, "DIRECT")
		}))
		defer directSrv.Close()
		directPort := directSrv.Listener.Addr().(*net.TCPAddr).Port

		mixedPort, apiPort := freeModeTestPort(t), freeModeTestPort(t)
		generated["inbounds"] = []any{
			map[string]any{"type": "mixed", "tag": "in-mixed", "listen": "127.0.0.1", "listen_port": mixedPort},
		}
		generated["outbounds"] = []any{
			map[string]any{"type": "direct", "tag": "direct"},
			map[string]any{"type": "socks", "tag": "direct-tailscale", "server": "127.0.0.1", "server_port": tsMarker, "version": "5"},
			map[string]any{"type": "socks", "tag": exitTag, "server": "127.0.0.1", "server_port": proxyMarker, "version": "5"},
		}
		generated["services"] = []any{
			map[string]any{"type": "api", "listen": "127.0.0.1", "listen_port": apiPort, "secret": cfg.API.Secret, "dashboard": map[string]any{"enabled": false}},
		}
		// Keep ALL generated route.rules (including ip_is_private, clash_mode, etc.)
		// except the protected-dns inbound hijack (removed since no port-53 inbound here).
		route := generated["route"].(map[string]any)
		var keptRules []any
		for _, item := range route["rules"].([]any) {
			r := item.(map[string]any)
			if in, ok := r["inbound"].([]any); ok && slices.Contains(in, any("protected-dns")) {
				continue
			}
			keptRules = append(keptRules, r)
		}
		route["rules"] = keptRules
		route["auto_detect_interface"] = false
		route["default_domain_resolver"] = map[string]any{"server": "test-hosts"}
		generated["dns"] = map[string]any{
			"servers": []any{
				map[string]any{
					"type": "hosts",
					"tag":  "test-hosts",
					"predefined": map[string]any{
						"ts.net":                   "127.0.0.1",
						"node.tail-example.ts.net": "127.0.0.1",
						"public.example":           "127.0.0.1",
					},
				},
			},
			"final": "test-hosts",
		}

		path := filepath.Join(dir, "ts-precedence-test.json")
		encoded, err := json.Marshal(generated)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, encoded, 0600); err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var stderr bytes.Buffer
		cmd := exec.Command("sing-box", "run", "-D", dir, "-c", path)
		cmd.Stderr = &stderr
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
			}
		})
		var client *sbclient.Client
		for ctx.Err() == nil {
			probeCtx, stop := context.WithTimeout(ctx, 400*time.Millisecond)
			c, err := sbclient.Dial(probeCtx, fmt.Sprintf("http://127.0.0.1:%d", apiPort), cfg.API.Secret)
			stop()
			if err == nil {
				client = c
				t.Cleanup(client.Close)
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if client == nil {
			t.Fatalf("sing-box API did not start; stderr:\n%s", stderr.String())
		}

		proxyURL, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", mixedPort))
		tr := &http.Transport{Proxy: http.ProxyURL(proxyURL), DisableKeepAlives: true}
		defer tr.CloseIdleConnections()
		hc := &http.Client{Transport: tr, Timeout: 3 * time.Second}

		cases := []struct {
			mode   string
			target string
			want   string
		}{
			{"Rule", fmt.Sprintf("http://100.64.0.10:%d/", directPort), "TAILSCALE"},
			{"Rule", fmt.Sprintf("http://[fd7a:115c:a1e0::10]:%d/", directPort), "TAILSCALE"},
			{"Rule", fmt.Sprintf("http://node.tail-example.ts.net:%d/", directPort), "TAILSCALE"},
			{"Global", fmt.Sprintf("http://100.64.0.10:%d/", directPort), "TAILSCALE"},
			{"Global", fmt.Sprintf("http://[fd7a:115c:a1e0::10]:%d/", directPort), "TAILSCALE"},
			{"Global", fmt.Sprintf("http://node.tail-example.ts.net:%d/", directPort), "TAILSCALE"},
			{"Global", fmt.Sprintf("http://ts.net:%d/", directPort), "PROXY"},
			{"Direct", fmt.Sprintf("http://100.64.0.10:%d/", directPort), "TAILSCALE"},
			{"Direct", fmt.Sprintf("http://[fd7a:115c:a1e0::10]:%d/", directPort), "TAILSCALE"},
			{"Direct", fmt.Sprintf("http://node.tail-example.ts.net:%d/", directPort), "TAILSCALE"},
			{"Rule", fmt.Sprintf("http://public.example:%d/", directPort), "DIRECT"},
		}
		for _, tc := range cases {
			if err := client.SetClashMode(ctx, tc.mode); err != nil {
				t.Fatalf("SetClashMode(%s): %v", tc.mode, err)
			}
			resp, err := hc.Get(tc.target)
			if err != nil {
				t.Fatalf("%s GET %s: %v", tc.mode, tc.target, err)
			}
			body, err := io.ReadAll(resp.Body)
			_ = resp.Body.Close()
			if err != nil || string(body) != tc.want {
				t.Fatalf("%s GET %s routed to %q, want %q (err=%v)", tc.mode, tc.target, string(body), tc.want, err)
			}
		}
	})

	// Subtest 2: Real direct-tailscale outbound uses domain_resolver=ts-dns
	// even when route.default_domain_resolver is remote0 (which returns NXDOMAIN).
	t.Run("domain_resolver_uses_ts_dns_not_default_remote", func(t *testing.T) {
		var generated map[string]any
		if err := json.Unmarshal(raw, &generated); err != nil {
			t.Fatal(err)
		}
		targetSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, "TS_ORIGIN_OK")
		}))
		defer targetSrv.Close()
		targetPort := targetSrv.Listener.Addr().(*net.TCPAddr).Port

		tsDNSPort := startTestDNSServer(t, map[string]string{
			"node.tail-example.ts.net": "127.0.0.1",
		})
		remoteDNSPort := startTestDNSServer(t, map[string]string{
			"public.example": "127.0.0.1",
		})

		mixedPort, dnsPort, apiPort := freeModeTestPort(t), freeModeTestPort(t), freeModeTestPort(t)
		generated["inbounds"] = []any{
			map[string]any{"type": "direct", "tag": "protected-dns", "listen": "127.0.0.1", "listen_port": dnsPort},
			map[string]any{"type": "mixed", "tag": "in-mixed", "listen": "127.0.0.1", "listen_port": mixedPort},
		}
		var tsOut map[string]any
		for _, item := range generated["outbounds"].([]any) {
			m := item.(map[string]any)
			if m["tag"] == "direct-tailscale" {
				delete(m, "bind_interface")
				tsOut = m
			}
		}
		if tsOut == nil {
			t.Fatal("generated config missing direct-tailscale outbound")
		}
		generated["outbounds"] = []any{
			map[string]any{"type": "direct", "tag": "direct"},
			tsOut,
			map[string]any{"type": "direct", "tag": exitTag},
		}
		generated["services"] = []any{
			map[string]any{"type": "api", "listen": "127.0.0.1", "listen_port": apiPort, "secret": cfg.API.Secret, "dashboard": map[string]any{"enabled": false}},
		}
		dnsMap := generated["dns"].(map[string]any)
		dnsMap["servers"] = []any{
			map[string]any{"tag": "remote0", "type": "udp", "server": "127.0.0.1", "server_port": remoteDNSPort},
			map[string]any{"tag": "ts-dns", "type": "udp", "server": "127.0.0.1", "server_port": tsDNSPort},
		}
		dnsMap["rules"] = []any{
			map[string]any{"domain_suffix": []string{"ts.net"}, "server": "ts-dns"},
		}
		dnsMap["final"] = "remote0"
		route := generated["route"].(map[string]any)
		route["auto_detect_interface"] = false
		route["default_domain_resolver"] = map[string]any{"server": "remote0", "strategy": "ipv4_only"}

		path := filepath.Join(dir, "ts-resolver-test.json")
		encoded, err := json.Marshal(generated)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, encoded, 0600); err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var stderr bytes.Buffer
		cmd := exec.Command("sing-box", "run", "-D", dir, "-c", path)
		cmd.Stderr = &stderr
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
			}
		})
		ready := false
		for ctx.Err() == nil {
			probeCtx, stop := context.WithTimeout(ctx, 400*time.Millisecond)
			c, err := sbclient.Dial(probeCtx, fmt.Sprintf("http://127.0.0.1:%d", apiPort), cfg.API.Secret)
			stop()
			if err == nil {
				c.Close()
				ready = true
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if !ready {
			t.Fatalf("sing-box API did not start; stderr:\n%s", stderr.String())
		}

		// 1. MagicDNS via mixed proxy must resolve through ts-dns and connect.
		proxyURL, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", mixedPort))
		tr := &http.Transport{Proxy: http.ProxyURL(proxyURL), DisableKeepAlives: true}
		defer tr.CloseIdleConnections()
		hc := &http.Client{Transport: tr, Timeout: 3 * time.Second}
		resp, err := hc.Get(fmt.Sprintf("http://node.tail-example.ts.net:%d/", targetPort))
		if err != nil {
			t.Fatalf("GET MagicDNS via mixed proxy failed: %v", err)
		}
		body, err := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if err != nil || resp.StatusCode != 200 || string(body) != "TS_ORIGIN_OK" {
			t.Fatalf("GET MagicDNS = %d %q (err=%v), want 200 TS_ORIGIN_OK", resp.StatusCode, string(body), err)
		}

		// 2. MagicDNS via protected-dns listener must also resolve through ts-dns.
		q := new(dns.Msg)
		q.SetQuestion("node.tail-example.ts.net.", dns.TypeA)
		r, _, err := (&dns.Client{Timeout: 2 * time.Second}).Exchange(q, fmt.Sprintf("127.0.0.1:%d", dnsPort))
		if err != nil {
			t.Fatalf("DNS query via protected-dns failed: %v", err)
		}
		if r.Rcode != dns.RcodeSuccess || len(r.Answer) == 0 {
			t.Fatalf("protected-dns answer = rcode %d answers %v, want NOERROR with A record", r.Rcode, r.Answer)
		}
	})
}
