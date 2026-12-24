package svc

import (
	"context"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"
)

func TestMonitorVPNConflictParksWhenDisconnectedAndSkipsUnchangedUtun(t *testing.T) {
	dir := t.TempDir()
	s := NewServer(dir+"/sakamoto.yaml", dir)
	s.conflictInterval = 15 * time.Millisecond

	var utunCalls atomic.Int32
	var vpnCalls atomic.Int32
	var currentUtun atomic.Value
	currentUtun.Store("utun0:up:fe80::1")
	var shadowrocket atomic.Bool

	s.utunSignature = func() string {
		utunCalls.Add(1)
		return currentUtun.Load().(string)
	}
	s.vpnConnected = func() bool {
		vpnCalls.Add(1)
		return shadowrocket.Load()
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		s.monitorVPNConflict(ctx)
		close(done)
	}()

	// 1. Disconnected state: zero wakeups / zero utun or scutil checks.
	time.Sleep(80 * time.Millisecond)
	if got := utunCalls.Load(); got != 0 {
		t.Fatalf("disconnected daemon polled utun interfaces %d times; want 0", got)
	}
	if got := vpnCalls.Load(); got != 0 {
		t.Fatalf("disconnected daemon invoked vpnConnected %d times; want 0", got)
	}

	// 2. Connected state with unchanged utun topology: check once, then skip repeated scutil forks.
	sleepCmd := exec.Command("sleep", "30")
	if err := sleepCmd.Start(); err != nil {
		t.Fatal(err)
	}
	childDone := make(chan struct{})
	go func() {
		_ = sleepCmd.Wait()
		close(childDone)
	}()
	defer func() {
		if sleepCmd.Process != nil {
			_ = sleepCmd.Process.Kill()
		}
		<-childDone
	}()

	s.mu.Lock()
	s.child = sleepCmd
	s.childDone = childDone
	s.mu.Unlock()
	s.notifyConflictMonitor()

	time.Sleep(110 * time.Millisecond)
	if got := vpnCalls.Load(); got != 1 {
		t.Fatalf("steady connected daemon invoked vpnConnected %d times across ~7 ticks; want 1", got)
	}

	// 3. New utun appears when Shadowrocket connects: detect conflict immediately and stop child.
	shadowrocket.Store(true)
	currentUtun.Store("utun0:up:fe80::1|utun7:up:198.18.0.1")

	select {
	case <-childDone:
	case <-time.After(time.Second):
		t.Fatal("monitorVPNConflict did not stop sing-box after utun topology changed with conflicting VPN")
	}
	if got := vpnCalls.Load(); got < 2 {
		t.Fatalf("expected conflict re-check on utun change; got %d calls", got)
	}

	cancel()
	<-done
}
