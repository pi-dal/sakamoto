package tui

import (
	"context"
	"net"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/types/known/emptypb"
)

type tuiStreamCounterCore struct {
	daemon.UnimplementedStartedServiceServer
	activeGroups atomic.Int32
	activeConns  atomic.Int32
	activeLogs   atomic.Int32
}

func (f *tuiStreamCounterCore) GetVersion(context.Context, *emptypb.Empty) (*daemon.Version, error) {
	return &daemon.Version{Version: "test"}, nil
}

func (f *tuiStreamCounterCore) GetClashModeStatus(context.Context, *emptypb.Empty) (*daemon.ClashModeStatus, error) {
	return &daemon.ClashModeStatus{CurrentMode: "Rule", ModeList: []string{"Rule", "Global", "Direct"}}, nil
}

func (f *tuiStreamCounterCore) SubscribeGroups(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.Groups]) error {
	f.activeGroups.Add(1)
	defer f.activeGroups.Add(-1)
	if err := s.Send(&daemon.Groups{Group: []*daemon.Group{{Tag: "MainProxy", Type: "selector", Selectable: true, Selected: "RealityAuto"}}}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}

func (f *tuiStreamCounterCore) SubscribeClashMode(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.ClashMode]) error {
	if err := s.Send(&daemon.ClashMode{Mode: "Rule"}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}

func (f *tuiStreamCounterCore) SubscribeStatus(_ *daemon.SubscribeStatusRequest, s grpc.ServerStreamingServer[daemon.Status]) error {
	if err := s.Send(&daemon.Status{TrafficAvailable: true}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}

func (f *tuiStreamCounterCore) SubscribeConnections(_ *daemon.SubscribeConnectionsRequest, s grpc.ServerStreamingServer[daemon.ConnectionEvents]) error {
	f.activeConns.Add(1)
	defer f.activeConns.Add(-1)
	if err := s.Send(&daemon.ConnectionEvents{Reset_: true}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}

func (f *tuiStreamCounterCore) SubscribeLog(_ *emptypb.Empty, s grpc.ServerStreamingServer[daemon.Log]) error {
	f.activeLogs.Add(1)
	defer f.activeLogs.Add(-1)
	if err := s.Send(&daemon.Log{Reset_: true}); err != nil {
		return err
	}
	<-s.Context().Done()
	return nil
}

func TestTUIScopesConnectionsAndLogsToDataPage(t *testing.T) {
	dir := t.TempDir()
	core := &tuiStreamCounterCore{}
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := grpc.NewServer()
	daemon.RegisterStartedServiceServer(srv, core)
	go func() { _ = srv.Serve(lis) }()
	defer srv.Stop()

	cfg := config.Default()
	cfg.API.URL = "http://" + lis.Addr().String()
	cfg.API.Secret = ""
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := &model{
		cfg: cfg, cfgPath: cfgPath, conns: map[string]*daemon.Connection{},
		width: 100, height: 30,
		menuRow: -1, detailRow: -1, configDetail: -1, editIndex: -1, formEditIndex: -1, policyEditIndex: -1, hoverX: -1, hoverY: -1,
	}
	m.rebuildRows()
	m.buildSettings()
	p := tea.NewProgram(m, tea.WithoutRenderer(), tea.WithInput(nil), tea.WithContext(ctx))
	done := make(chan struct{})
	go func() {
		_, _ = p.Run()
		close(done)
	}()
	go pump(ctx, cfgPath, p)
	defer func() {
		cancel()
		<-done
	}()

	// Wait for action/status streams to connect on Home page.
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && core.activeGroups.Load() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if core.activeGroups.Load() == 0 {
		t.Fatal("TUI did not connect SubscribeGroups")
	}
	time.Sleep(80 * time.Millisecond)

	// On Home tab, high-volume Connections and Log streams must NOT be subscribed.
	if c, l := core.activeConns.Load(), core.activeLogs.Load(); c != 0 || l != 0 {
		t.Fatalf("Home tab subscribed to high-volume Data streams: activeConns=%d activeLogs=%d; want 0, 0", c, l)
	}

	// Switch to Data tab (key '3' -> page 2 == dataPage): Connections and Log streams must start.
	p.Send(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'3'}})
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && (core.activeConns.Load() == 0 || core.activeLogs.Load() == 0) {
		time.Sleep(10 * time.Millisecond)
	}
	if c, l := core.activeConns.Load(), core.activeLogs.Load(); c != 1 || l != 1 {
		t.Fatalf("Data tab did not activate Data streams: activeConns=%d activeLogs=%d; want 1, 1", c, l)
	}

	// Switch back to Home tab (key '1'): Data streams must cancel while Groups stays open.
	p.Send(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'1'}})
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && (core.activeConns.Load() != 0 || core.activeLogs.Load() != 0) {
		time.Sleep(10 * time.Millisecond)
	}
	if c, l := core.activeConns.Load(), core.activeLogs.Load(); c != 0 || l != 0 {
		t.Fatalf("leaving Data tab leaked Data streams: activeConns=%d activeLogs=%d; want 0, 0", c, l)
	}
	if core.activeGroups.Load() != 1 {
		t.Fatalf("leaving Data tab tore down SubscribeGroups: activeGroups=%d; want 1", core.activeGroups.Load())
	}
}

func TestMouseHoverFilterSkipsRedundantMotionEvents(t *testing.T) {
	cfg := config.Default()
	m := &model{
		cfg: cfg, conns: map[string]*daemon.Connection{},
		width: 100, height: 30,
		menuRow: -1, detailRow: -1, configDetail: -1, editIndex: -1, formEditIndex: -1, policyEditIndex: -1, hoverX: -1, hoverY: -1,
	}
	_ = m.View()
	if len(m.hits) == 0 {
		t.Fatal("View() produced no hit targets")
	}

	// Empty-background motion -> empty-background motion must be dropped (nil).
	m.hoverX, m.hoverY = 70, 20
	if got := filterTeaMsg(m, tea.MouseMsg{X: 71, Y: 20, Action: tea.MouseActionMotion, Button: tea.MouseButtonNone}); got != nil {
		t.Fatalf("expected background hover motion to be filtered out, got %v", got)
	}

	// Moving onto a button hit region must pass through so hover highlight updates.
	connectHit := m.hits[0]
	enterMsg := tea.MouseMsg{X: connectHit.x0, Y: connectHit.y, Action: tea.MouseActionMotion, Button: tea.MouseButtonNone}
	if got := filterTeaMsg(m, enterMsg); got == nil {
		t.Fatal("entering a button hit box was filtered out")
	}

	// Moving 1 cell INSIDE the exact same button hit box must be dropped.
	m.hoverX, m.hoverY = connectHit.x0, connectHit.y
	if connectHit.x1-connectHit.x0 > 1 {
		insideMsg := tea.MouseMsg{X: connectHit.x0 + 1, Y: connectHit.y, Action: tea.MouseActionMotion, Button: tea.MouseButtonNone}
		if got := filterTeaMsg(m, insideMsg); got != nil {
			t.Fatalf("intra-button hover motion triggered redundant redraw: %v", got)
		}
	}

	// Mouse clicks must always pass through even on the already-hovered cell.
	clickMsg := tea.MouseMsg{X: connectHit.x0, Y: connectHit.y, Action: tea.MouseActionPress, Button: tea.MouseButtonLeft}
	if got := filterTeaMsg(m, clickMsg); got == nil {
		t.Fatal("mouse click was filtered out")
	}
}

