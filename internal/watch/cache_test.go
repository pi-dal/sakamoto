package watch

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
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

type cacheTestCore struct {
	daemon.UnimplementedStartedServiceServer
	interval chan int64
	once     sync.Once
	stopped  chan struct{}
	connBatches chan *daemon.ConnectionEvents
	logBatches  chan *daemon.Log
}

func (f *cacheTestCore) GetVersion(context.Context, *emptypb.Empty) (*daemon.Version, error) {
	return &daemon.Version{Version: "fixture"}, nil
}
func (f *cacheTestCore) SubscribeGroups(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.Groups]) error {
	if err := s.Send(&daemon.Groups{Group: []*daemon.Group{{Tag: "MainProxy", Selected: "primary"}}}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}
func (f *cacheTestCore) SubscribeConnections(r *daemon.SubscribeConnectionsRequest, s grpc.ServerStreamingServer[daemon.ConnectionEvents]) error {
	f.interval <- r.Interval
	if err := s.Send(&daemon.ConnectionEvents{Reset_: true}); err != nil {
		return err
	}
	for {
		select {
		case <-s.Context().Done():
			f.once.Do(func() { close(f.stopped) })
			return nil
		case ev := <-f.connBatches:
			if err := s.Send(ev); err != nil {
				return err
			}
		}
	}
}
func (f *cacheTestCore) SubscribeLog(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.Log]) error {
	if err := s.Send(&daemon.Log{Reset_: true}); err != nil {
		return err
	}
	for {
		select {
		case <-s.Context().Done():
			return nil
		case l := <-f.logBatches:
			if err := s.Send(l); err != nil {
				return err
			}
		}
	}
}

func TestRunOnceCachesConfigByStat(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	autoYAML := "api:\n  url: http://127.0.0.1:9090\n  secret: test-secret-0123456789abcdef01234567\nfallback_enabled: false\ncheck_interval: 25ms\nexperiment:\n  mode: auto\n  threshold: 3\n"
	offSameSize := "api:\n  url: http://127.0.0.1:9090\n  secret: test-secret-0123456789abcdef01234567\nfallback_enabled: false\ncheck_interval: 25ms\nexperiment:\n  mode: off \n  threshold: 3\n"
	if len(autoYAML) != len(offSameSize) {
		t.Fatalf("fixture YAML lengths differ: %d vs %d", len(autoYAML), len(offSameSize))
	}
	if err := os.WriteFile(cfgPath, []byte(autoYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := config.Load(cfgPath)
	if err != nil {
		t.Fatal(err)
	}

	fixture := &cacheTestCore{interval: make(chan int64, 4), stopped: make(chan struct{})}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	daemon.RegisterStartedServiceServer(server, fixture)
	go func() { _ = server.Serve(listener) }()
	defer server.Stop()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	w := New(cfg, func(ctx context.Context) (*sbclient.Client, error) {
		return sbclient.Dial(ctx, "http://"+listener.Addr().String(), "")
	})
	w.SetConfigPath(cfgPath)
	done := make(chan error, 1)
	go func() { done <- w.runOnce(ctx) }()
	defer func() { cancel(); <-done }()

	select {
	case <-fixture.interval:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}

	// Let initial tick populate cache, then rewrite file with identical (ModTime, Size).
	time.Sleep(60 * time.Millisecond)
	if err := os.WriteFile(cfgPath, []byte(offSameSize), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(cfgPath, st.ModTime(), st.ModTime()); err != nil {
		t.Fatal(err)
	}

	select {
	case <-fixture.stopped:
		t.Fatal("runOnce re-parsed sakamoto.yaml even though (ModTime, Size) did not change")
	case <-time.After(120 * time.Millisecond):
	}

	// Changing ModTime must invalidate the cache and stop the learning streams.
	nextTime := st.ModTime().Add(2 * time.Second)
	if err := os.Chtimes(cfgPath, nextTime, nextTime); err != nil {
		t.Fatal(err)
	}
	select {
	case <-fixture.stopped:
	case <-ctx.Done():
		t.Fatal("runOnce did not reload sakamoto.yaml after ModTime changed")
	}
}

func TestRunOnceCachesMaintenanceHeldAndConfigLoads(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	cfg := config.Default()
	cfg.FallbackEnabled = false
	cfg.CheckInterval = 20 * time.Millisecond
	cfg.Experiment.Mode = "auto"
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}

	fixture := &cacheTestCore{
		interval:    make(chan int64, 4),
		stopped:     make(chan struct{}),
		connBatches: make(chan *daemon.ConnectionEvents, 64),
		logBatches:  make(chan *daemon.Log, 64),
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	daemon.RegisterStartedServiceServer(server, fixture)
	go func() { _ = server.Serve(listener) }()
	defer server.Stop()

	var heldCalls atomic.Int32
	var heldState atomic.Bool
	var loadCalls atomic.Int32

	w := New(cfg, func(ctx context.Context) (*sbclient.Client, error) {
		return sbclient.Dial(ctx, "http://"+listener.Addr().String(), "")
	})
	w.SetConfigPath(cfgPath)
	w.maintenanceInterval = 100 * time.Millisecond
	w.heldFn = func(string) bool {
		heldCalls.Add(1)
		return heldState.Load()
	}
	w.loadConfigFn = func(path string) (*config.Config, error) {
		loadCalls.Add(1)
		return config.Load(path)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- w.runOnce(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	select {
	case <-fixture.interval:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}

	// Send 30 connection batches and 30 log batches within the maintenance window.
	beforeBatches := heldCalls.Load()
	for i := 0; i < 30; i++ {
		fixture.connBatches <- &daemon.ConnectionEvents{
			Events: []*daemon.ConnectionEvent{{
				Id:         fmt.Sprintf("c-%d", i),
				Type:       daemon.ConnectionEventType_CONNECTION_EVENT_CLOSED,
				Connection: &daemon.Connection{Domain: "batch.example"},
			}},
		}
		fixture.logBatches <- &daemon.Log{
			Messages: []*daemon.Log_Message{{
				Level:   daemon.LogLevel_INFO,
				Message: "steady log line",
			}},
		}
	}

	// Allow multiple 20ms config check ticks while steady, before 100ms maintenance tick.
	time.Sleep(70 * time.Millisecond)
	if got := heldCalls.Load(); got != beforeBatches {
		t.Fatalf("per-batch stream handling invoked maintenance Held check: before=%d after=%d", beforeBatches, got)
	}
	if got := loadCalls.Load(); got != 1 {
		t.Fatalf("steady check ticks called config.Load %d times instead of 1", got)
	}

	// Flip maintenance held and verify the maintenance ticker refreshes cached state and exits.
	heldState.Store(true)
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "maintenance hold") {
			t.Fatalf("expected maintenance hold error, got: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("runOnce did not exit after maintenance hold began")
	}
	if !w.maintenanceHeld.Load() {
		t.Fatal("maintenanceHeld atomic cache was not updated on maintenance transition")
	}
}
