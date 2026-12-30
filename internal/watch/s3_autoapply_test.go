package watch

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/svc"
)

func TestQueuedS3ApplyUsesCheckedRegeneration(t *testing.T) {
	w := &Watcher{cfgPath: "/tmp/sakamoto-test.yaml", events: make(chan Event, 4), s3ApplyCh: make(chan struct{}, 1)}
	calls := make(chan svc.RepairOptions, 1)
	w.repairFn = func(_ context.Context, path string, options svc.RepairOptions) (svc.RepairResult, error) {
		if path != w.cfgPath {
			t.Errorf("repair path = %q", path)
		}
		calls <- options
		return svc.RepairResult{State: "repaired", Action: "regenerated", Verified: true}, nil
	}
	w.queueS3Apply() // A second notification must coalesce into the same pending attempt.
	w.queueS3Apply()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { w.applyS3Loop(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	select {
	case options := <-calls:
		if !options.Regenerate || !options.Restart {
			t.Fatalf("auto-apply options = %+v; want regenerate and restart", options)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("queued S3 download was not applied")
	}
	select {
	case event := <-w.events:
		if event.Level != "info" || !strings.Contains(event.Message, "regenerated and core verified") {
			t.Fatalf("success event = %+v", event)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing success event")
	}
	select {
	case options := <-calls:
		t.Fatalf("coalesced notification caused another repair: %+v", options)
	case <-time.After(30 * time.Millisecond):
	}
}

func TestS3ApplyReportsRollbackWithoutClaimingSuccess(t *testing.T) {
	w := &Watcher{cfgPath: "/tmp/sakamoto-test.yaml", events: make(chan Event, 2), s3ApplyCh: make(chan struct{}, 1)}
	w.repairFn = func(context.Context, string, svc.RepairOptions) (svc.RepairResult, error) {
		return svc.RepairResult{State: "repaired", Action: "rolled_back", Verified: true, Detail: "previous configuration restored"}, nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { w.applyS3Loop(ctx); close(done) }()
	defer func() { cancel(); <-done }()
	w.queueS3Apply()
	select {
	case event := <-w.events:
		if event.Level != "error" || !strings.Contains(event.Message, "rolled_back") || strings.Contains(event.Message, "S3 sources applied") {
			t.Fatalf("rollback event = %+v", event)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing rollback event")
	}
}
