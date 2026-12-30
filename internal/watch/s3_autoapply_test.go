package watch

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/s3sync"
	"github.com/pi-dal/sakamoto/internal/svc"
)

func newS3TestWatcher(t *testing.T) *Watcher {
	t.Helper()
	path := filepath.Join(t.TempDir(), "sakamoto.yaml")
	cfg := config.Default()
	cfg.S3.Enabled = true
	cfg.S3.Endpoint = "https://s3.example.com"
	cfg.S3.Bucket = "sakamoto-sync"
	cfg.S3AutoApply = true
	if err := cfg.Save(path); err != nil {
		t.Fatal(err)
	}
	w := New(cfg, nil)
	w.SetConfigPath(path)
	return w
}

func nextS3ApplyEvent(t *testing.T, w *Watcher) Event {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() { defer close(done); w.applyS3Loop(ctx) }()
	defer func() { cancel(); <-done }()
	select {
	case event := <-w.events:
		return event
	case <-time.After(2 * time.Second):
		t.Fatal("missing S3 apply outcome")
		return Event{}
	}
}

func TestQueuedS3ApplyUsesCheckedRegeneration(t *testing.T) {
	w := newS3TestWatcher(t)
	calls := make(chan svc.RepairOptions, 1)
	w.repairFn = func(_ context.Context, gotPath string, options svc.RepairOptions) (svc.RepairResult, error) {
		if gotPath != w.cfgPath {
			t.Errorf("repair path = %q", gotPath)
		}
		calls <- options
		return svc.RepairResult{State: "repaired", Action: "regenerated", Verified: true, Stage: "complete"}, nil
	}
	w.queueS3Apply() // A second notification must coalesce into the same pending attempt.
	w.queueS3Apply()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { w.applyS3Loop(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	select {
	case options := <-calls:
		if !options.Regenerate || !options.Restart || !options.OnlyIfRunning {
			t.Fatalf("auto-apply options = %+v; want regenerate, restart, and only_if_running", options)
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
	w := newS3TestWatcher(t)
	w.repairFn = func(context.Context, string, svc.RepairOptions) (svc.RepairResult, error) {
		return svc.RepairResult{State: "repaired", Action: "rolled_back", Verified: true, Stage: "complete", Detail: "previous configuration restored"}, nil
	}
	w.queueS3Apply()
	event := nextS3ApplyEvent(t, w)
	if event.Level != "error" || !strings.Contains(event.Message, "rolled_back") || strings.Contains(event.Message, "S3 sources applied") {
		t.Fatalf("rollback event = %+v", event)
	}
}

func TestS3ApplyRechecksConfigBeforeRepair(t *testing.T) {
	for _, tc := range []struct {
		name, level string
	}{
		{"revoked", "info"},
		{"disabled", "info"},
		{"unreadable", "error"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := newS3TestWatcher(t)
			w.repairFn = func(context.Context, string, svc.RepairOptions) (svc.RepairResult, error) {
				t.Error("repair ran despite revoked or unreadable config")
				return svc.RepairResult{}, errors.New("unexpected repair")
			}
			w.queueS3Apply()
			cfg, err := config.Load(w.cfgPath)
			if err != nil {
				t.Fatal(err)
			}
			switch tc.name {
			case "revoked":
				cfg.S3AutoApply = false
				err = cfg.Save(w.cfgPath)
			case "disabled":
				cfg.S3.Enabled = false
				err = cfg.Save(w.cfgPath)
			default:
				err = os.WriteFile(w.cfgPath, []byte("s3: ["), 0600)
			}
			if err != nil {
				t.Fatal(err)
			}
			event := nextS3ApplyEvent(t, w)
			if event.Level != tc.level || !strings.Contains(event.Message, "skipped") {
				t.Fatalf("expected skip notice, got %+v", event)
			}
		})
	}
}

func TestS3ApplyRepairOutcomes(t *testing.T) {
	for _, tc := range []struct {
		name, level string
		result      svc.RepairResult
		want        []string
	}{
		{"stopped", "info", svc.RepairResult{State: "stopped", Stage: "check", Problem: "core_stopped"}, []string{"staged", "regenerate"}},
		{"old supervisor", "error", svc.RepairResult{State: "failed", Stage: "prepare", Problem: "service_upgrade_required"}, []string{"state=failed", "stage=prepare", "problem=service_upgrade_required", "fixture error"}},
		{"verification failed", "error", svc.RepairResult{State: "degraded", Stage: "verify", Problem: "api_unavailable"}, []string{"state=degraded", "stage=verify", "problem=api_unavailable", "fixture error"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := newS3TestWatcher(t)
			w.repairFn = func(context.Context, string, svc.RepairOptions) (svc.RepairResult, error) {
				return tc.result, errors.New("fixture error")
			}
			w.queueS3Apply()
			event := nextS3ApplyEvent(t, w)
			if event.Level != tc.level || strings.Contains(event.Message, "previous configuration remains active") || strings.Contains(event.Message, "S3 sources applied") {
				t.Fatalf("misleading apply outcome: %+v", event)
			}
			for _, part := range tc.want {
				if !strings.Contains(event.Message, part) {
					t.Fatalf("missing %q in %q", part, event.Message)
				}
			}
		})
	}
}

func TestS3SyncAutoApplyGating(t *testing.T) {
	for _, tc := range []struct {
		name                                  string
		start, adoption, download, wantQueued bool
	}{
		{"opted in", true, true, true, true},
		{"enabled during sync", false, true, true, false},
		{"revoked during sync", true, false, true, false},
		{"upload only", true, true, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := New(config.Default(), nil)
			msg := "Source bundle uploaded to S3"
			if tc.download {
				msg = s3sync.DownloadedManualMessage
			}
			w.handleS3Report(tc.start, s3sync.SyncReport{
				Messages: []string{msg}, Downloaded: tc.download, S3AutoApply: tc.adoption,
			})
			if (len(w.s3ApplyCh) == 1) != tc.wantQueued {
				t.Fatalf("queued %d repairs, want queued=%t", len(w.s3ApplyCh), tc.wantQueued)
			}
			select {
			case event := <-w.Events():
				if tc.wantQueued {
					if !strings.Contains(event.Message, "queued") || strings.Contains(event.Message, "regenerate and reconnect") {
						t.Fatalf("conflicting auto-apply instructions: %s", event.Message)
					}
				} else if !strings.Contains(event.Message, msg) {
					t.Fatalf("missing sync notice: %s", event.Message)
				}
			default:
				t.Fatal("missing S3 sync event")
			}
		})
	}
}
