package watch

import (
	"context"
	"net"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/sbclient"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/types/known/emptypb"
)

type energyWatchCore struct {
	daemon.UnimplementedStartedServiceServer
	mu          sync.Mutex
	selected    string
	mode        string
	healthyTag  string
	urlTests    atomic.Int32
	groupsCh    chan *daemon.Groups
	clashModeCh chan *daemon.ClashMode
}

func (f *energyWatchCore) snapshot() *daemon.Groups {
	f.mu.Lock()
	sel, healthy := f.selected, f.healthyTag
	f.mu.Unlock()
	now := time.Now().Unix()
	mk := func(tag string) *daemon.Group {
		it := &daemon.GroupItem{Tag: tag + "-leaf", Type: "vless"}
		if tag == healthy {
			it.UrlTestDelay = 42
			it.UrlTestTime = now
		}
		return &daemon.Group{Tag: tag, Type: "urltest", Selected: it.Tag, Items: []*daemon.GroupItem{it}}
	}
	return &daemon.Groups{Group: []*daemon.Group{
		{Tag: "MainProxy", Type: "selector", Selectable: true, Selected: sel},
		mk("RealityAuto"),
		mk("OthersAuto"),
		{Tag: "ManualPick", Type: "selector", Selectable: true, Selected: "manual-leaf", Items: []*daemon.GroupItem{{Tag: "manual-leaf", Type: "vless"}}},
	}}
}

func (f *energyWatchCore) GetVersion(context.Context, *emptypb.Empty) (*daemon.Version, error) {
	return &daemon.Version{Version: "test"}, nil
}

func (f *energyWatchCore) SubscribeGroups(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.Groups]) error {
	if err := s.Send(f.snapshot()); err != nil {
		return err
	}
	for {
		select {
		case <-s.Context().Done():
			return nil
		case g := <-f.groupsCh:
			if err := s.Send(g); err != nil {
				return err
			}
		}
	}
}

func (f *energyWatchCore) SubscribeClashMode(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.ClashMode]) error {
	f.mu.Lock()
	mode := f.mode
	f.mu.Unlock()
	if err := s.Send(&daemon.ClashMode{Mode: mode}); err != nil {
		return err
	}
	for {
		select {
		case <-s.Context().Done():
			return nil
		case m := <-f.clashModeCh:
			if err := s.Send(m); err != nil {
				return err
			}
		}
	}
}

func (f *energyWatchCore) URLTest(_ context.Context, _ *daemon.URLTestRequest) (*emptypb.Empty, error) {
	f.urlTests.Add(1)
	select {
	case f.groupsCh <- f.snapshot():
	default:
	}
	return &emptypb.Empty{}, nil
}

func TestWatcherParksProbesInDirectModeOrManualSelection(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	cfg := config.Default()
	cfg.CheckInterval = 25 * time.Millisecond
	cfg.TestSettle = 5 * time.Millisecond
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}

	core := &energyWatchCore{
		selected:    "ManualPick",
		mode:        "rule",
		healthyTag:  "RealityAuto",
		groupsCh:    make(chan *daemon.Groups, 16),
		clashModeCh: make(chan *daemon.ClashMode, 8),
	}
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := grpc.NewServer()
	daemon.RegisterStartedServiceServer(srv, core)
	go func() { _ = srv.Serve(lis) }()
	defer srv.Stop()

	w := New(cfg, func(ctx context.Context) (*sbclient.Client, error) {
		return sbclient.Dial(ctx, "http://"+lis.Addr().String(), "")
	})
	w.SetConfigPath(cfgPath)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- w.runOnce(ctx) }()
	defer func() { cancel(); <-done }()

	// 1. ManualPick is outside Fallbacks["MainProxy"]: zero background URLTest probes.
	time.Sleep(110 * time.Millisecond)
	if got := core.urlTests.Load(); got != 0 {
		t.Fatalf("watcher probed %d times while ManualPick was selected; want 0", got)
	}

	// 2. Switch selector to RealityAuto, but Clash mode is Direct: still zero background probes.
	core.mu.Lock()
	core.selected = "RealityAuto"
	core.mode = "direct"
	core.mu.Unlock()
	core.clashModeCh <- &daemon.ClashMode{Mode: "direct"}
	core.groupsCh <- core.snapshot()

	time.Sleep(110 * time.Millisecond)
	if got := core.urlTests.Load(); got != 0 {
		t.Fatalf("watcher probed %d times while routing mode was Direct; want 0", got)
	}

	// 3. Switch Clash mode to Rule: watcher resumes probing.
	core.mu.Lock()
	core.mode = "rule"
	core.mu.Unlock()
	core.clashModeCh <- &daemon.ClashMode{Mode: "rule"}

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && core.urlTests.Load() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if core.urlTests.Load() == 0 {
		t.Fatal("watcher did not resume URLTest probing when returning to Rule mode")
	}
}

func TestWatcherProbeScheduleProgressiveBackoffAndLearningCap(t *testing.T) {
	var s probeSchedule
	base := 30 * time.Second

	if got := s.nextDelay(base, false); got != 30*time.Second {
		t.Fatalf("initial delay = %s; want 30s", got)
	}
	s.record(true)
	if got := s.nextDelay(base, false); got != 60*time.Second {
		t.Fatalf("after 1 healthy round = %s; want 60s", got)
	}
	s.record(true)
	if got := s.nextDelay(base, false); got != 120*time.Second {
		t.Fatalf("after 2 healthy rounds = %s; want 120s", got)
	}
	// Learning requires fresh proxy-health evidence within 120s, so cap at 60s.
	if got := s.nextDelay(base, true); got != 60*time.Second {
		t.Fatalf("learning delay cap = %s; want 60s", got)
	}
	s.record(true)
	if got := s.nextDelay(base, false); got != 300*time.Second {
		t.Fatalf("after 3 healthy rounds = %s; want 300s", got)
	}
	s.record(false)
	if got := s.nextDelay(base, false); got != 30*time.Second {
		t.Fatalf("after unhealthy round = %s; want 30s reset", got)
	}
}

func TestShouldSyncSystemProxyAvoidsThirtySecondPolling(t *testing.T) {
	now := time.Now()
	// First check always syncs.
	if !shouldSyncSystemProxy(false, true, true, "k1", "k1", true, now, now) {
		t.Fatal("initial check must sync")
	}
	// Steady connected state after 35s must NOT re-spawn networksetup subprocesses.
	if shouldSyncSystemProxy(true, true, true, "k1", "k1", true, now, now.Add(35*time.Second)) {
		t.Fatal("steady connected state re-ran networksetup after 35s; expected 5m steady verification")
	}
	// Steady connected state after 5m re-verifies external proxy state.
	if !shouldSyncSystemProxy(true, true, true, "k1", "k1", true, now, now.Add(5*time.Minute+time.Second)) {
		t.Fatal("expected 5m safety re-verification while connected")
	}
	// Missing restore snapshot while connected must immediately re-sync.
	if !shouldSyncSystemProxy(true, true, true, "k1", "k1", false, now, now.Add(10*time.Second)) {
		t.Fatal("missing restore state while connected must immediately sync")
	}
	// Disconnected with lingering restore snapshot must immediately restore.
	if !shouldSyncSystemProxy(true, false, false, "k1", "k1", true, now, now.Add(10*time.Second)) {
		t.Fatal("disconnected state with lingering restore file must immediately sync")
	}
	// Disconnected with no restore snapshot must never poll networksetup even after 10 minutes.
	if shouldSyncSystemProxy(true, false, false, "k1", "k1", false, now, now.Add(10*time.Minute)) {
		t.Fatal("disconnected state without restore file polled networksetup")
	}
}
