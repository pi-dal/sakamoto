package gen

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/experiment"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
)

func TestRunWithReportConcurrentIsolation(t *testing.T) {
	var arrived atomic.Int32
	bothArrived := make(chan struct{})
	var closeOnce sync.Once

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/a.conf", "/b.conf":
			if arrived.Add(1) == 2 {
				closeOnce.Do(func() { close(bothArrived) })
			}
			select {
			case <-bothArrived:
			case <-time.After(2 * time.Second):
				http.Error(w, "barrier timeout", http.StatusGatewayTimeout)
				return
			}
			_, _ = w.Write([]byte("[General]\ndns-server=192.0.2.53\n[URL Rewrite]\n^http://a.example - reject\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"))
		case "/sub-alpha1":
			_, _ = w.Write([]byte("socks://192.0.2.10:9000#AlphaNode1\n"))
		case "/sub-alpha2":
			_, _ = w.Write([]byte("socks://192.0.2.11:9000#AlphaNode2\n"))
		case "/sub-beta1":
			_, _ = w.Write([]byte("socks://192.0.2.20:9000#BetaNode1\n"))
		case "/sub-beta2":
			_, _ = w.Write([]byte("socks://192.0.2.21:9000#BetaNode2\n"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	makeRun := func(prefix, confPath string, subs []string) (Options, *bytes.Buffer) {
		dir := t.TempDir()
		cfg := config.Default()
		cfg.TailscaleOptimize = false
		cfg.ChainEnabled = false
		for i, path := range subs {
			cfg.Subscriptions = append(cfg.Subscriptions, config.SubSource{
				Name:   prefix + string(rune('1'+i)),
				URL:    srv.URL + path,
				Format: "base64",
			})
		}
		var buf bytes.Buffer
		return Options{
			ConfPath:   srv.URL + confPath,
			Cfg:        cfg,
			OutDir:     dir,
			HTTPClient: srv.Client(),
		}, &buf
	}

	optsA, bufA := makeRun("alpha", "/a.conf", []string{"/sub-alpha1", "/sub-alpha2"})
	optsB, bufB := makeRun("beta", "/b.conf", []string{"/sub-beta1", "/sub-beta2"})

	errs := make(chan error, 2)
	go func() { errs <- RunWithReport(optsA, bufA) }()
	go func() { errs <- RunWithReport(optsB, bufB) }()

	for i := 0; i < 2; i++ {
		if err := <-errs; err != nil {
			t.Fatalf("RunWithReport %d failed: %v", i, err)
		}
	}

	outA, outB := bufA.String(), bufB.String()
	for _, want := range []string{"subscription alpha1:", "subscription alpha2:", "AlphaNode1", "AlphaNode2", optsA.OutDir} {
		if !strings.Contains(outA, want) {
			t.Fatalf("report A missing %q:\n%s", want, outA)
		}
		if strings.Contains(outB, want) {
			t.Fatalf("report B leaked %q from A:\n%s", want, outB)
		}
	}
	for _, want := range []string{"subscription beta1:", "subscription beta2:", "BetaNode1", "BetaNode2", optsB.OutDir} {
		if !strings.Contains(outB, want) {
			t.Fatalf("report B missing %q:\n%s", want, outB)
		}
		if strings.Contains(outA, want) {
			t.Fatalf("report A leaked %q from B:\n%s", want, outA)
		}
	}
}

func TestRunGeneratedConfigAndSkipConfigWriteParity(t *testing.T) {
	dirDisk := t.TempDir()
	dirMem := t.TempDir()
	srcDir := t.TempDir()

	conf := filepath.Join(srcDir, "test.conf")
	nodes := filepath.Join(srcDir, "nodes.txt")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=192.0.2.53\n[Rule]\nDOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nDOMAIN-SUFFIX,proxied.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.TailscaleOptimize = false
	cfg.ChainEnabled = false
	cfg.Experiment.Mode = "auto"

	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dirDisk, Quiet: true, OmitLearningProbe: true, MobileProvider: true}); err != nil {
		t.Fatalf("disk Run: %v", err)
	}
	diskBytes, err := os.ReadFile(filepath.Join(dirDisk, "config.json"))
	if err != nil {
		t.Fatal(err)
	}

	var memMap map[string]any
	if err := Run(Options{
		ConfPath:          conf,
		NodesFile:         nodes,
		Cfg:               cfg,
		OutDir:            dirMem,
		Quiet:             true,
		OmitLearningProbe: true,
		MobileProvider:    true,
		GeneratedConfig:   &memMap,
		SkipConfigWrite:   true,
	}); err != nil {
		t.Fatalf("in-memory Run: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dirMem, "config.json")); !os.IsNotExist(err) {
		t.Fatalf("SkipConfigWrite=true still wrote config.json")
	}
	memBytes, err := json.MarshalIndent(memMap, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(memBytes, diskBytes) {
		t.Fatalf("in-memory GeneratedConfig diverges from disk config.json:\nwant:\n%s\ngot:\n%s", diskBytes, memBytes)
	}
}

func TestRunFullInMemoryAutoLearningAndRegionalDNS(t *testing.T) {
	dir := t.TempDir()
	conf := filepath.Join(dir, "rules.conf")
	nodes := filepath.Join(dir, "nodes.txt")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nDOMAIN-SUFFIX,proxied.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := experiment.Save(dir, experiment.State{Domains: []string{"learned.example"}}); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.TailscaleOptimize = false
	cfg.ChainEnabled = false
	cfg.DNSGuard.Enabled = true
	cfg.Experiment.Mode = "auto"

	// First pass to capture relay fingerprint.
	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true}); err != nil {
		t.Fatalf("first Run: %v", err)
	}
	baseBytes, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	pin, err := regionaldns.RelayFingerprint(baseBytes, "Approved")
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
	cfg.MixedInbound.Enabled = true
	if err := Run(Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true}); err != nil {
		t.Fatalf("full Run with RegionalDNS + Experiment: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !experiment.ProbeReady(raw) {
		t.Fatal("generated config is not ProbeReady")
	}
	if !experiment.LiveRulesReady(raw, dir) {
		t.Fatal("generated config is not LiveRulesReady")
	}
	if err := regionaldns.Verify(raw, cfg.RegionalDNS, cfg.DNSGuard.LocalDomains); err != nil {
		t.Fatalf("regionaldns.Verify failed: %v", err)
	}
	if engine, err := exec.LookPath("sing-box"); err == nil {
		if out, err := exec.Command(engine, "check", "-D", dir, "-c", filepath.Join(dir, "config.json")).CombinedOutput(); err != nil {
			t.Fatalf("sing-box check failed: %v\n%s", err, out)
		}
	}
}

func TestDecomposedRunStageHelpers(t *testing.T) {
	p := &parsedConf{
		bk: buckets{
			"direct": {"domain": {"direct.example": true}},
		},
		geoip: [][2]string{
			{"CN", "direct"},
			{"JP", "proxy"},
			{"RU", "reject"},
		},
		general: map[string]string{
			"bypass-tun":          "192.0.2.0/24, 198.51.100.0/24",
			"tun-excluded-routes": "198.51.100.0/24, 203.0.113.0/24",
		},
		final: "DIRECT",
	}

	rs := classifyRuleSets(p)
	if !slices.Equal(rs.rejectSets, []string{"rs-reject", "geoip-ru"}) {
		t.Fatalf("rejectSets = %v", rs.rejectSets)
	}
	if !slices.Equal(rs.directSets, []string{"rs-direct", "geoip-cn"}) {
		t.Fatalf("directSets = %v", rs.directSets)
	}
	if !slices.Equal(rs.geoProxy, []string{"geoip-jp"}) {
		t.Fatalf("geoProxy = %v", rs.geoProxy)
	}

	bypass := collectTUNBypass(p, tailscaleInfo{Present: true})
	wantBypass := []string{"192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "100.64.0.0/10", "fd7a:115c:a1e0::/48"}
	if !slices.Equal(bypass, wantBypass) {
		t.Fatalf("bypass = %v, want %v", bypass, wantBypass)
	}

	cfg := config.Default()
	cfg.BlockSTUN = true
	cfg.BlockQUIC = true
	routes := buildRouteRules(p, cfg, rs, "MainProxy", tailscaleInfo{})
	if len(routes) < 6 {
		t.Fatalf("unexpectedly short route rules: %d", len(routes))
	}
	if routes[2]["protocol"] != "stun" || routes[3]["port"] != 443 {
		t.Fatalf("expected UDP protection rules after hijack-dns, got %#v %#v", routes[2], routes[3])
	}

	inbounds, withDNSGuard, err := buildInbounds(Options{}, cfg, p, tailscaleInfo{}, routes)
	if err != nil {
		t.Fatalf("buildInbounds: %v", err)
	}
	if len(inbounds) != 1 || !reflect.DeepEqual(withDNSGuard, routes) {
		t.Fatalf("unexpected inbounds without DNSGuard/MixedInbound: %d", len(inbounds))
	}
}
