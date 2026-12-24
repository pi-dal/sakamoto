//go:build darwin || linux

package desktop_test

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/desktop"
	"github.com/pi-dal/sakamoto/internal/svc"
	"github.com/sagernet/sing-box/daemon"
	"google.golang.org/grpc"
)

type quietTrafficFixture struct {
	*countedFixture
}

func (f *quietTrafficFixture) SubscribeStatus(_ *daemon.SubscribeStatusRequest, stream grpc.ServerStreamingServer[daemon.Status]) error {
	tick := time.NewTicker(30 * time.Millisecond)
	defer tick.Stop()
	for {
		err := stream.Send(&daemon.Status{
			TrafficAvailable: true,
			Uplink:           0,
			Downlink:         0,
			UplinkTotal:      1024,
			DownlinkTotal:    2048,
		})
		if err != nil {
			return err
		}
		select {
		case <-stream.Context().Done():
			return nil
		case <-tick.C:
		}
	}
}

func (f *quietTrafficFixture) SubscribeConnections(_ *daemon.SubscribeConnectionsRequest, stream grpc.ServerStreamingServer[daemon.ConnectionEvents]) error {
	if err := stream.Send(&daemon.ConnectionEvents{Reset_: true}); err != nil {
		return err
	}
	<-stream.Context().Done()
	return nil
}

func TestControllerSuppressesNoOpChangesAndReusesLiveClientForConnections(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sakamoto-desktop-energy-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	base := &countedFixture{fixture: &fixture{mode: "rule", connected: true, selected: "RealityAuto"}}
	f := &quietTrafficFixture{countedFixture: base}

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
	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()

	c := desktop.New(cfgPath, desktop.Options{
		PollInterval:  25 * time.Millisecond,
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
		return s.APIReady && s.Probe == "Reachable" && s.Traffic.Available && s.Traffic.DownlinkTotal == 2048
	})

	// Let initial startup notifications settle, then drain Changes().
	time.Sleep(50 * time.Millisecond)
	select {
	case <-c.Changes():
	default:
	}

	// Over ~6 PollInterval ticks + ~5 idle 0 B/s status ticks, zero UI wakeups should fire.
	spurious := 0
	window := time.NewTimer(160 * time.Millisecond)
loop:
	for {
		select {
		case <-window.C:
			break loop
		case <-c.Changes():
			spurious++
		}
	}
	if spurious != 0 {
		t.Fatalf("steady idle visible panel emitted %d spurious UI change wakeups; want 0", spurious)
	}

	// Opening Connections must reuse the live gRPC client instead of dialing a duplicate client.
	dialsBefore := f.versionCalls.Load()
	c.SetConnectionsVisible(true)
	eventually(t, c, func(s desktop.Snapshot) bool {
		return s.ConnectionsState == desktop.ConnectionsLive
	})
	if dialsAfter := f.versionCalls.Load(); dialsAfter != dialsBefore {
		t.Fatalf("watchConnections dialed a second gRPC client (version RPCs %d -> %d) instead of reusing live client", dialsBefore, dialsAfter)
	}
}
