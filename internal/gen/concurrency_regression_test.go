package gen

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
)

// TestConcurrentRunDoesNotSerializeOnNetworkIO reproduces the global reportMu
// bottleneck: two independent Run calls fetching remote resources must make
// concurrent progress rather than serializing behind a package-level lock.
func TestConcurrentRunDoesNotSerializeOnNetworkIO(t *testing.T) {
	var arrived atomic.Int32
	bothArrived := make(chan struct{})
	var closeOnce sync.Once

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if arrived.Add(1) == 2 {
			closeOnce.Do(func() { close(bothArrived) })
		}
		select {
		case <-bothArrived:
		case <-time.After(2 * time.Second):
			http.Error(w, "deadlocked waiting for concurrent run", http.StatusGatewayTimeout)
			return
		}
		if r.URL.Path == "/sub" {
			_, _ = w.Write([]byte("socks://192.0.2.10:9000#NodeA\n"))
			return
		}
		_, _ = w.Write([]byte("[General]\ndns-server=192.0.2.53\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"))
	}))
	defer srv.Close()

	makeOpts := func(name string) Options {
		dir := t.TempDir()
		conf := filepath.Join(dir, "test.conf")
		if err := os.WriteFile(conf, []byte("[General]\ndns-server=192.0.2.53\n[Rule]\nDOMAIN,proxy.example,PROXY\nFINAL,DIRECT\n"), 0600); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.TailscaleOptimize = false
		cfg.ChainEnabled = false
		cfg.Subscriptions = []config.SubSource{{Name: name, URL: srv.URL + "/sub", Format: "base64"}}
		return Options{ConfPath: conf, Cfg: cfg, OutDir: dir, Quiet: true, HTTPClient: srv.Client()}
	}

	opts1 := makeOpts("alpha")
	opts2 := makeOpts("beta")
	// Trigger remote conf fetch on both so both hit the HTTP barrier.
	opts1.ConfPath = srv.URL + "/a.conf"
	opts2.ConfPath = srv.URL + "/b.conf"
	opts1.Cfg.Subscriptions = nil
	opts2.Cfg.Subscriptions = nil
	nodes1 := filepath.Join(opts1.OutDir, "nodes.txt")
	nodes2 := filepath.Join(opts2.OutDir, "nodes.txt")
	if err := os.WriteFile(nodes1, []byte("socks://192.0.2.10:9000#Node1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes2, []byte("socks://192.0.2.11:9000#Node2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	opts1.NodesFile = nodes1
	opts2.NodesFile = nodes2

	errs := make(chan error, 2)
	go func() { errs <- Run(opts1) }()
	go func() { errs <- Run(opts2) }()

	for i := 0; i < 2; i++ {
		if err := <-errs; err != nil {
			t.Fatalf("concurrent Run %d failed (likely serialized on global reportMu): %v", i, err)
		}
	}
}

func BenchmarkRun(b *testing.B) {
	dir := b.TempDir()
	conf := filepath.Join(dir, "bench.conf")
	nodes := filepath.Join(dir, "nodes.txt")
	var confBody string
	confBody = "[General]\ndns-server = 192.0.2.53\n[Rule]\n"
	for i := 0; i < 200; i++ {
		confBody += fmt.Sprintf("DOMAIN-SUFFIX,sub-%d.example,PROXY\n", i)
	}
	confBody += "DOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nFINAL,DIRECT\n"
	if err := os.WriteFile(conf, []byte(confBody), 0600); err != nil {
		b.Fatal(err)
	}
	var nodesBody string
	for i := 0; i < 20; i++ {
		nodesBody += fmt.Sprintf("trojan://fixture@192.0.2.%d:443?sni=relay.example#Node-%d\n", (i%200)+1, i)
	}
	if err := os.WriteFile(nodes, []byte(nodesBody), 0600); err != nil {
		b.Fatal(err)
	}
	outDir := filepath.Join(dir, "out")
	cfg := config.Default()
	cfg.TailscaleOptimize = false
	cfg.ChainEnabled = false
	cfg.DNSGuard.Enabled = true
	cfg.Experiment.Mode = "auto"
	// Run once to get RelayFingerprint so RegionalDNS runs too.
	baseOpts := Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: outDir, Quiet: true}
	if err := Run(baseOpts); err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if err := Run(baseOpts); err != nil {
			b.Fatal(err)
		}
	}
}
