//go:build darwin || linux

package desktop

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/core"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/types/known/emptypb"
)

type unitTestCore struct {
	daemon.UnimplementedStartedServiceServer
	mu              sync.Mutex
	mode            string
	selected        string
	manual          string
	selections      []string
	versionCalls    atomic.Int32
	modeStatusCalls atomic.Int32
	setModeCalls    atomic.Int32
	groupSubCalls   atomic.Int32
}

func (f *unitTestCore) GetVersion(context.Context, *emptypb.Empty) (*daemon.Version, error) {
	f.versionCalls.Add(1)
	return &daemon.Version{Version: "unit-fixture"}, nil
}
func (f *unitTestCore) GetClashModeStatus(context.Context, *emptypb.Empty) (*daemon.ClashModeStatus, error) {
	f.modeStatusCalls.Add(1)
	f.mu.Lock()
	defer f.mu.Unlock()
	return &daemon.ClashModeStatus{CurrentMode: f.mode, ModeList: []string{"rule", "global", "direct"}}, nil
}
func (f *unitTestCore) SetClashMode(_ context.Context, value *daemon.ClashMode) (*emptypb.Empty, error) {
	f.setModeCalls.Add(1)
	f.mu.Lock()
	f.mode = value.Mode
	f.mu.Unlock()
	return &emptypb.Empty{}, nil
}
func (f *unitTestCore) SelectOutbound(_ context.Context, value *daemon.SelectOutboundRequest) (*emptypb.Empty, error) {
	f.mu.Lock()
	f.selections = append(f.selections, value.GroupTag+"="+value.OutboundTag)
	if value.GroupTag == "MainProxy" {
		f.selected = value.OutboundTag
	}
	if value.GroupTag == "ManualPick" {
		f.manual = value.OutboundTag
	}
	f.mu.Unlock()
	return &emptypb.Empty{}, nil
}
func (f *unitTestCore) SubscribeGroups(_ *emptypb.Empty, stream grpc.ServerStreamingServer[daemon.Groups]) error {
	f.groupSubCalls.Add(1)
	item := &daemon.GroupItem{Tag: "Demo Tokyo", Type: "test"}
	return stream.Send(&daemon.Groups{Group: []*daemon.Group{
		{Tag: "MainProxy", Selectable: true, Selected: "RealityAuto", Items: []*daemon.GroupItem{{Tag: "RealityAuto"}, {Tag: "ManualPick"}}},
		{Tag: "RealityAuto", Selected: "Demo Tokyo", Items: []*daemon.GroupItem{item}},
		{Tag: "ManualPick", Selectable: true, Items: []*daemon.GroupItem{item}},
	}})
}

func startUnitSupervisor(t *testing.T, dir string, statusFn func() string, infoFn func() string) {
	t.Helper()
	unix, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = unix.Close() })
	go func() {
		for {
			conn, err := unix.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				line, err := bufio.NewReader(c).ReadString('\n')
				if err != nil {
					return
				}
				switch strings.TrimSpace(line) {
				case "status":
					_, _ = c.Write([]byte(statusFn() + "\n"))
				case "info":
					_, _ = c.Write([]byte(infoFn() + "\n"))
				default:
					_, _ = c.Write([]byte("error: unsupported\n"))
				}
			}(conn)
		}
	}()
}

func TestControllerCallCountsForConfigRegionalDNSAndConflictTTL(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sakamoto-unit-cache-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	var caps atomic.Value
	caps.Store([]string{"native-dns-v1", "configuration-repair-v1"})
	startUnitSupervisor(t, dir,
		func() string { return "connected pid=123 dns=off" },
		func() string {
			raw, _ := json.Marshal(map[string]any{
				"capabilities":  caps.Load().([]string),
				"known_working": map[string]any{"receipt_present": false},
			})
			return string(raw)
		},
	)

	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	cfg := config.Default()
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}
	jsonPath := filepath.Join(dir, "config.json")
	if err := os.WriteFile(jsonPath, []byte(`{"dns":{"servers":[],"rules":[]},"route":{"rules":[]}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	var loadCalls, regionalCalls, conflictCalls atomic.Int32
	var conflictValue atomic.Bool
	now := time.Unix(1_700_000_000, 0)
	var nowMu sync.Mutex

	c := New(cfgPath, Options{
		ConflictCheck: func(context.Context) bool {
			conflictCalls.Add(1)
			return conflictValue.Load()
		},
	})
	c.nowFn = func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return now
	}
	c.loadConfigFn = func(path string) (*config.Config, error) {
		loadCalls.Add(1)
		return config.Load(path)
	}
	c.needsRegionalDNSFn = func(cfg *config.Config, path string) bool {
		regionalCalls.Add(1)
		return svc.NeedsRegionalDNSService(cfg, path)
	}
	c.SetVisible(true)

	ctx := context.Background()
	for i := 0; i < 5; i++ {
		c.refresh(ctx)
	}
	if loadCalls.Load() != 1 {
		t.Fatalf("expected 1 config.Load across 5 steady refreshes, got %d", loadCalls.Load())
	}
	if regionalCalls.Load() != 1 {
		t.Fatalf("expected 1 NeedsRegionalDNSService across 5 steady refreshes, got %d", regionalCalls.Load())
	}
	if conflictCalls.Load() != 1 {
		t.Fatalf("expected 1 ConflictCheck across 5 steady refreshes within TTL, got %d", conflictCalls.Load())
	}

	// Advance clock by 29s -> still cached; 30s -> TTL expires.
	nowMu.Lock()
	now = now.Add(29 * time.Second)
	nowMu.Unlock()
	c.refresh(ctx)
	if conflictCalls.Load() != 1 {
		t.Fatalf("ConflictCheck expired before 30s TTL: calls=%d", conflictCalls.Load())
	}
	nowMu.Lock()
	now = now.Add(time.Second)
	nowMu.Unlock()
	c.refresh(ctx)
	if conflictCalls.Load() != 2 {
		t.Fatalf("ConflictCheck did not refresh at 30s TTL: calls=%d", conflictCalls.Load())
	}

	// SetVisible(false) -> SetVisible(true) must invalidate conflict cache.
	c.SetVisible(false)
	c.SetVisible(true)
	c.refresh(ctx)
	if conflictCalls.Load() != 3 {
		t.Fatalf("SetVisible toggle did not invalidate conflict cache: calls=%d", conflictCalls.Load())
	}

	// Repair must bypass conflict cache and invalidate it afterward.
	conflictValue.Store(true)
	if err := c.Repair(ctx, false); err == nil {
		t.Fatal("Repair ignored live ConflictCheck=true during TTL window")
	}
	if conflictCalls.Load() != 4 {
		t.Fatalf("Repair did not call ConflictCheck live: calls=%d", conflictCalls.Load())
	}
	c.refresh(ctx)
	if conflictCalls.Load() != 5 {
		t.Fatalf("Repair did not invalidate conflict cache after completion: calls=%d", conflictCalls.Load())
	}

	// ProbeUnverified phase transition must invalidate conflict cache.
	conflictValue.Store(false)
	c.update(func(s *Snapshot) { s.Probe = core.ProbeUnverified })
	c.refresh(ctx)
	if conflictCalls.Load() != 6 {
		t.Fatalf("ProbeUnverified phase transition did not invalidate conflict cache: calls=%d", conflictCalls.Load())
	}

	// Missing sakamoto.yaml clears config cache; restoring reloads once.
	if err := os.Remove(cfgPath); err != nil {
		t.Fatal(err)
	}
	c.refresh(ctx)
	if c.Snapshot().ConfigReady {
		t.Fatal("missing sakamoto.yaml reported ConfigReady=true")
	}
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}
	c.refresh(ctx)
	if !c.Snapshot().ConfigReady {
		t.Fatal("restored sakamoto.yaml did not become ConfigReady=true")
	}
	loadsAfterRestore := loadCalls.Load()
	c.refresh(ctx)
	if loadCalls.Load() != loadsAfterRestore {
		t.Fatalf("restored sakamoto.yaml did not re-populate config cache: before=%d after=%d", loadsAfterRestore, loadCalls.Load())
	}

	// Supervisor advertising RegionalDNSCapability skips NeedsRegionalDNSService entirely.
	caps.Store([]string{"native-dns-v1", "configuration-repair-v1", svc.RegionalDNSCapability})
	if err := os.WriteFile(jsonPath, []byte(`{"dns":{"servers":[{"tag":"regional-protected-doh"}],"rules":[]},"route":{"rules":[]}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	beforeReg := regionalCalls.Load()
	c.refresh(ctx)
	if regionalCalls.Load() != beforeReg {
		t.Fatalf("NeedsRegionalDNSService was called despite RegionalDNSCapability: before=%d after=%d", beforeReg, regionalCalls.Load())
	}
}

func TestControllerWithAPIFallbacksAndSelectNodeStreamFallback(t *testing.T) {
	f := &unitTestCore{mode: "rule", selected: "RealityAuto"}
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
	cfgPath := filepath.Join(t.TempDir(), "sakamoto.yaml")
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}

	// 1. Headless / one-shot controller (APIReady=true, liveClient=nil, Groups=nil):
	//    SetMode uses 3-RPC ApplyMode, SelectNode falls back to SelectGroupOutbound.
	c := New(cfgPath, Options{ExternalCore: true})
	c.SetVisible(true)
	c.update(func(s *Snapshot) {
		s.Service = core.ServiceRunning
		s.APIReady = true
	})

	ctx := context.Background()
	if err := c.SetMode(ctx, "global"); err != nil {
		t.Fatalf("headless SetMode failed: %v", err)
	}
	if f.versionCalls.Load() != 1 || f.modeStatusCalls.Load() != 2 || f.setModeCalls.Load() != 1 {
		t.Fatalf("unexpected headless SetMode RPCs: dials=%d status=%d set=%d", f.versionCalls.Load(), f.modeStatusCalls.Load(), f.setModeCalls.Load())
	}
	if err := c.SelectNode(ctx, "RealityAuto", "Demo Tokyo"); err != nil {
		t.Fatalf("headless SelectNode failed: %v", err)
	}
	if f.versionCalls.Load() != 2 || f.groupSubCalls.Load() != 1 {
		t.Fatalf("unexpected headless SelectNode RPCs: dials=%d groupSubs=%d", f.versionCalls.Load(), f.groupSubCalls.Load())
	}

	// 2. Partial snapshot (Groups non-empty, missing target group) -> falls back to SelectGroupOutbound.
	c.update(func(s *Snapshot) {
		s.Groups = []*daemon.Group{{Tag: "MainProxy", Selectable: true}}
		s.Modes = []string{"rule", "global", "direct"}
	})
	if err := c.SelectNode(ctx, "RealityAuto", "Demo Tokyo"); err != nil {
		t.Fatalf("partial snapshot SelectNode fallback failed: %v", err)
	}
	if f.groupSubCalls.Load() != 2 {
		t.Fatalf("expected fallback SubscribeGroups call when group missing from snapshot, got %d", f.groupSubCalls.Load())
	}

	// 3. Shared liveClient fails with transport error (already closed by watchAPI) ->
	//    withAPI must recover via temporary dial without double-closing liveClient.
	live, err := sbclient.Dial(ctx, cfg.API.URL, cfg.API.Secret)
	if err != nil {
		t.Fatal(err)
	}
	live.Close() // Simulate watchAPI closing live client concurrently.
	c.mu.Lock()
	epoch := c.epoch
	c.mu.Unlock()
	c.setLiveClient(live, epoch)

	dialsBefore := f.versionCalls.Load()
	statusBefore := f.modeStatusCalls.Load()
	if err := c.SetMode(ctx, "direct"); err != nil {
		t.Fatalf("SetMode recovery after closed shared client failed: %v", err)
	}
	if f.versionCalls.Load() != dialsBefore+1 {
		t.Fatalf("expected 1 fallback dial after closed shared client, got %d", f.versionCalls.Load()-dialsBefore)
	}
	if f.modeStatusCalls.Load() != statusBefore+1 {
		t.Fatalf("expected 1 post-set ClashModeStatus verify with knownModes, got %d", f.modeStatusCalls.Load()-statusBefore)
	}
}
