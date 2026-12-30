//go:build darwin || linux

package desktop_test

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/desktop"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/types/known/emptypb"
)

type countedFixture struct {
	*fixture
	versionCalls    atomic.Int32
	modeStatusCalls atomic.Int32
	setModeCalls    atomic.Int32
	groupSubCalls   atomic.Int32
	selectCalls     atomic.Int32
	urlTestCalls    atomic.Int32

	infoMu sync.Mutex
	info   string
}

func (f *countedFixture) GetVersion(ctx context.Context, req *emptypb.Empty) (*daemon.Version, error) {
	f.versionCalls.Add(1)
	return f.fixture.GetVersion(ctx, req)
}
func (f *countedFixture) GetClashModeStatus(ctx context.Context, req *emptypb.Empty) (*daemon.ClashModeStatus, error) {
	f.modeStatusCalls.Add(1)
	return f.fixture.GetClashModeStatus(ctx, req)
}
func (f *countedFixture) SetClashMode(ctx context.Context, req *daemon.ClashMode) (*emptypb.Empty, error) {
	f.setModeCalls.Add(1)
	return f.fixture.SetClashMode(ctx, req)
}
func (f *countedFixture) SubscribeGroups(req *emptypb.Empty, stream grpc.ServerStreamingServer[daemon.Groups]) error {
	f.groupSubCalls.Add(1)
	return f.fixture.SubscribeGroups(req, stream)
}
func (f *countedFixture) SelectOutbound(ctx context.Context, req *daemon.SelectOutboundRequest) (*emptypb.Empty, error) {
	f.selectCalls.Add(1)
	return f.fixture.SelectOutbound(ctx, req)
}
func (f *countedFixture) URLTest(ctx context.Context, req *daemon.URLTestRequest) (*emptypb.Empty, error) {
	f.urlTestCalls.Add(1)
	return f.fixture.URLTest(ctx, req)
}

func (f *countedFixture) serveSupervisorWithInfo(conn net.Conn) {
	defer func() { _ = conn.Close() }()
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		return
	}
	command := strings.TrimSpace(line)
	if command == "info" {
		f.infoMu.Lock()
		info := f.info
		f.infoMu.Unlock()
		if info != "" {
			_, _ = conn.Write([]byte(info + "\n"))
			return
		}
	}
	f.mu.Lock()
	f.commands = append(f.commands, command)
	f.mu.Unlock()
	f.mu.Lock()
	defer f.mu.Unlock()
	reply := "error: unsupported"
	switch command {
	case "status":
		reply = "disconnected"
		if f.connected {
			reply = "connected pid=123 dns=off"
		}
	case "connect":
		f.connected = true
		reply = "connected pid=123 dns=off"
	case "disconnect":
		f.connected = false
		reply = "disconnected"
	case "capabilities":
		reply = "native-dns-v1"
	}
	_, _ = conn.Write([]byte(reply + "\n"))
}

func TestControllerReusesLiveClientAndSnapshotsForActions(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sakamoto-live-reuse-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	f := &countedFixture{fixture: &fixture{mode: "rule", connected: true, selected: "RealityAuto"}}
	unix, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Close() }()
	go func() {
		for {
			conn, err := unix.Accept()
			if err != nil {
				return
			}
			go f.serveSupervisorWithInfo(conn)
		}
	}()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	daemon.RegisterStartedServiceServer(server, f)
	go func() { _ = server.Serve(listener) }()
	defer server.Stop()

	cfg := config.Default()
	cfg.API.URL = "http://" + listener.Addr().String()
	cfg.API.Secret = ""
	path := filepath.Join(dir, "sakamoto.yaml")
	if err := cfg.Save(path); err != nil {
		t.Fatal(err)
	}
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) }))
	defer probe.Close()

	c := desktop.New(path, desktop.Options{
		PollInterval:  5 * time.Second,
		ProbeURLs:     []string{probe.URL},
		ConflictCheck: func(context.Context) bool { return false },
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { c.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	c.SetVisible(true)
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.APIReady && len(s.Groups) == 3 && len(s.Modes) == 3 && s.Mode == "rule"
	})

	baseVersions := f.versionCalls.Load()
	baseGroupSubs := f.groupSubCalls.Load()
	baseModeStatus := f.modeStatusCalls.Load()

	if err := c.SetMode(ctx, "global"); err != nil {
		t.Fatal(err)
	}
	if got := f.versionCalls.Load(); got != baseVersions {
		t.Fatalf("SetMode opened a new gRPC client instead of reusing watchAPI live client: dials before=%d after=%d", baseVersions, got)
	}
	if got := f.modeStatusCalls.Load(); got != baseModeStatus+1 {
		t.Fatalf("SetMode made redundant ClashModeStatus RPCs: before=%d after=%d", baseModeStatus, got)
	}

	if err := c.SelectNode(ctx, "RealityAuto", "Demo Tokyo"); err != nil {
		t.Fatal(err)
	}
	if got := f.versionCalls.Load(); got != baseVersions {
		t.Fatalf("SelectNode opened a new gRPC client instead of reusing watchAPI live client: dials before=%d after=%d", baseVersions, got)
	}
	if got := f.groupSubCalls.Load(); got != baseGroupSubs {
		t.Fatalf("SelectNode opened a new SubscribeGroups stream instead of using live snapshot: subs before=%d after=%d", baseGroupSubs, got)
	}

	if err := c.Test(ctx, "Demo Tokyo"); err != nil {
		t.Fatal(err)
	}
	if got := f.versionCalls.Load(); got != baseVersions {
		t.Fatalf("Test opened a new gRPC client instead of reusing watchAPI live client: dials before=%d after=%d", baseVersions, got)
	}
	if f.urlTestCalls.Load() != 1 {
		t.Fatalf("expected 1 URLTest call, got %d", f.urlTestCalls.Load())
	}
}

func TestControllerConflictCacheTTLAndInvalidation(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sakamoto-conflict-cache-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	f := &countedFixture{fixture: &fixture{mode: "rule", connected: false, selected: "RealityAuto"}}
	unix, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Close() }()
	go func() {
		for {
			conn, err := unix.Accept()
			if err != nil {
				return
			}
			go f.serveSupervisorWithInfo(conn)
		}
	}()

	cfg := config.Default()
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}

	var conflictCalls atomic.Int32
	var conflictValue atomic.Bool
	c := desktop.New(cfgPath, desktop.Options{
		PollInterval: 20 * time.Millisecond,
		ConflictCheck: func(context.Context) bool {
			conflictCalls.Add(1)
			return conflictValue.Load()
		},
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { c.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	c.SetVisible(true)
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.Observing && s.ConfigReady && s.Service == "Stopped"
	})

	time.Sleep(180 * time.Millisecond)
	if calls := conflictCalls.Load(); calls != 1 {
		t.Fatalf("steady visible refreshes invoked ConflictCheck %d times instead of caching for 30s TTL", calls)
	}

	// Connect must bypass the ConflictCheck TTL cache.
	conflictValue.Store(true)
	if err := c.Connect(ctx); err == nil {
		t.Fatal("Connect used stale cached ConflictCheck=false instead of checking live")
	}
	afterBlockedConnect := conflictCalls.Load()
	if afterBlockedConnect <= 1 {
		t.Fatalf("Connect did not call ConflictCheck live: calls=%d", afterBlockedConnect)
	}

	// Valid connect transitions status/phase and invalidates conflict cache.
	conflictValue.Store(false)
	if err := c.Connect(ctx); err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.Service == "Running"
	})
	time.Sleep(120 * time.Millisecond)
	afterConnect := conflictCalls.Load()
	if afterConnect <= afterBlockedConnect {
		t.Fatalf("Connect / phase change did not refresh ConflictCheck: before=%d after=%d", afterBlockedConnect, afterConnect)
	}

	// Steady connected refreshes must hit cache again.
	time.Sleep(120 * time.Millisecond)
	if got := conflictCalls.Load(); got != afterConnect {
		t.Fatalf("steady connected refreshes spawned extra ConflictCheck calls: before=%d after=%d", afterConnect, got)
	}

	// Disconnect must invalidate cache and re-check on transition.
	if err := c.Disconnect(ctx); err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.Service == "Stopped"
	})
	if got := conflictCalls.Load(); got <= afterConnect {
		t.Fatalf("Disconnect / phase change did not invalidate ConflictCheck cache: before=%d after=%d", afterConnect, got)
	}
}

func TestControllerConfigAndRegionalDNSCacheByStat(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sakamoto-stat-cache-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	infoNoChainOrRegional, _ := json.Marshal(map[string]any{
		"capabilities": []string{"native-dns-v1", "configuration-repair-v1", svc.TailscaleOptimizeCapability},
		"known_working": map[string]any{
			"receipt_present": false,
		},
	})
	f := &countedFixture{
		fixture: &fixture{mode: "rule", connected: false},
		info:    string(infoNoChainOrRegional),
	}
	unix, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Close() }()
	go func() {
		for {
			conn, err := unix.Accept()
			if err != nil {
				return
			}
			go f.serveSupervisorWithInfo(conn)
		}
	}()

	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	cfgDisabled := "api:\n  url: http://127.0.0.1:9090\n  secret: test-secret-0123456789abcdef01234567\nchain_enabled: false\nchain_exit: exit1 \n"
	cfgEnabledSameSize := "api:\n  url: http://127.0.0.1:9090\n  secret: test-secret-0123456789abcdef01234567\nchain_enabled: true \nchain_exit: exit1 \n"
	if len(cfgDisabled) != len(cfgEnabledSameSize) {
		t.Fatalf("YAML lengths differ: %d vs %d", len(cfgDisabled), len(cfgEnabledSameSize))
	}
	if err := os.WriteFile(cfgPath, []byte(cfgDisabled), 0o600); err != nil {
		t.Fatal(err)
	}
	yamlStat, err := os.Stat(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	jsonPath := filepath.Join(dir, "config.json")
	jsonClean := `{"dns":{"servers":[{"tag":"direct-dns","type":"udp","server":"192.0.2.1"}],"rules":[]},"route":{"rules":[]}}`
	jsonRegional := `{"dns":{"servers":[{"tag":"regional-protected-doh","type":"https","detour":"relay"}],"rules":[]},"route":{"rules":[]}}`
	// Pad jsonClean to match jsonRegional byte length.
	for len(jsonClean) < len(jsonRegional) {
		jsonClean += " "
	}
	if len(jsonClean) != len(jsonRegional) {
		t.Fatalf("JSON lengths differ: %d vs %d", len(jsonClean), len(jsonRegional))
	}
	if err := os.WriteFile(jsonPath, []byte(jsonClean), 0o600); err != nil {
		t.Fatal(err)
	}

	c := desktop.New(cfgPath, desktop.Options{
		PollInterval:  20 * time.Millisecond,
		ConflictCheck: func(context.Context) bool { return false },
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { c.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	c.SetVisible(true)
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.Observing && s.ConfigReady && !s.Health.UpgradeRequired
	})

	// Rewrite sakamoto.yaml with identical (ModTime, Size): cache must keep UpgradeRequired=false.
	if err := os.WriteFile(cfgPath, []byte(cfgEnabledSameSize), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(cfgPath, yamlStat.ModTime(), yamlStat.ModTime()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	if c.Snapshot().Health.UpgradeRequired {
		t.Fatal("Controller re-loaded sakamoto.yaml despite unchanged (ModTime, Size)")
	}

	// Touch ModTime: cache must invalidate and observe chain_enabled=true -> UpgradeRequired=true.
	nextYAMLTime := yamlStat.ModTime().Add(2 * time.Second)
	if err := os.Chtimes(cfgPath, nextYAMLTime, nextYAMLTime); err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool { return s.Health.UpgradeRequired })

	// Restore chain_enabled=false with new ModTime -> UpgradeRequired=false.
	if err := os.WriteFile(cfgPath, []byte(cfgDisabled), 0o600); err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool { return !s.Health.UpgradeRequired })

	// Write regional policy to config.json -> UpgradeRequired=true.
	if err := os.WriteFile(jsonPath, []byte(jsonRegional), 0o600); err != nil {
		t.Fatal(err)
	}
	jsonStat, err := os.Stat(jsonPath)
	if err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool { return s.Health.UpgradeRequired })

	// Overwrite config.json with clean JSON of identical (ModTime, Size) -> cache must stay true.
	if err := os.WriteFile(jsonPath, []byte(jsonClean), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(jsonPath, jsonStat.ModTime(), jsonStat.ModTime()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	if !c.Snapshot().Health.UpgradeRequired {
		t.Fatal("Controller re-read config.json for NeedsRegionalDNSService despite unchanged (ModTime, Size)")
	}

	// Touch config.json ModTime -> cache must invalidate and see clean config.json -> UpgradeRequired=false.
	nextJSONTime := jsonStat.ModTime().Add(2 * time.Second)
	if err := os.Chtimes(jsonPath, nextJSONTime, nextJSONTime); err != nil {
		t.Fatal(err)
	}
	eventually(t, c, func(s desktop.Snapshot) bool { return !s.Health.UpgradeRequired })
}
