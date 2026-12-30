package sourcesync_test

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/pi-dal/sakamoto/pkg/sourcesync"
)

type testS3ObjectStore struct {
	mu     sync.Mutex
	object []byte
	etag   string
	puts   int
}

func (s *testS3ObjectStore) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if req.URL.Path != "/bucket/sakamoto/sources-v1.json" {
		http.Error(w, "unexpected path: "+req.URL.Path, http.StatusNotFound)
		return
	}
	auth := req.Header.Get("Authorization")
	if !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 Credential=test-access/") {
		http.Error(w, "missing sigv4 auth", http.StatusForbidden)
		return
	}
	switch req.Method {
	case http.MethodGet:
		if s.object == nil {
			http.Error(w, "NoSuchKey", http.StatusNotFound)
			return
		}
		w.Header().Set("ETag", s.etag)
		_, _ = w.Write(s.object)
	case http.MethodPut:
		body, _ := io.ReadAll(req.Body)
		sum := sha256.Sum256(body)
		if req.Header.Get("X-Amz-Content-Sha256") != hex.EncodeToString(sum[:]) {
			http.Error(w, "hash mismatch", http.StatusBadRequest)
			return
		}
		if s.object == nil {
			if req.Header.Get("If-None-Match") != "*" {
				http.Error(w, "expected If-None-Match", http.StatusPreconditionFailed)
				return
			}
		} else if req.Header.Get("If-Match") != s.etag {
			http.Error(w, "stale If-Match", http.StatusPreconditionFailed)
			return
		}
		s.puts++
		s.object = body
		s.etag = fmt.Sprintf("\"etag-%d\"", s.puts)
		w.Header().Set("ETag", s.etag)
	default:
		http.Error(w, req.Method, http.StatusMethodNotAllowed)
	}
}

func (s *testS3ObjectStore) seed(raw string, etag string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.object = []byte(raw)
	s.etag = etag
}

const (
	confBase   = "[General]\nbypass-system = true\n[Rule]\nFINAL,DIRECT\n"
	confDevice = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,device.example,PROXY\nFINAL,DIRECT\n"
	confCloud  = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"
	nodeA      = "ss://YWVzLTEyOC1nY206c2VjcmV0@192.0.2.10:8388#Node-A\n"
	nodeB      = "ss://YWVzLTEyOC1nY206c2VjcmV0@198.51.100.20:8388#Node-B\n"
)

func TestSyncConflictReportsAllConflictsAndETagWithoutOverwriting(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{
		Enabled:  true,
		Endpoint: server.URL,
		Region:   "auto",
		Bucket:   "bucket",
		Prefix:   "sakamoto",
	}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	targetURL, err := settings.ObjectURL()
	if err != nil {
		t.Fatal(err)
	}

	store.seed(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":`+
		quoteJSON(confCloud)+`,"nodes.txt":`+quoteJSON(nodeA+nodeB)+`,"policy.json":"[{\"match\":\"*.cloud.example\",\"action\":\"proxy\"}]"}}`, `"etag-remote-1"`)

	base := sourcesync.Baseline{
		Target:   targetURL.String(),
		MainConf: "conf/imported.conf",
		Hashes: map[string]string{
			"conf/imported.conf": sourcesync.Hash(confBase),
			"nodes.txt":          sourcesync.Hash(nodeA),
			"policy.json":        sourcesync.Hash(`[{"match":"*.base.example","action":"direct"}]`),
		},
	}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files: map[string]string{
			"conf/imported.conf": confDevice,
			"nodes.txt":          nodeA,
			"policy.json":        `[{"action":"direct","match":"*.device.example"}]`,
		},
	}

	_, err = sourcesync.Sync(context.Background(), settings, creds, local, base, server.Client())
	if err == nil {
		t.Fatal("expected sync conflict error, got nil")
	}
	if !strings.HasPrefix(err.Error(), "sync conflict: both copies changed: conf/imported.conf") {
		t.Fatalf("unexpected error string: %v", err)
	}
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected *sourcesync.ConflictError, got %T (%v)", err, err)
	}
	if conflictErr.ETag != `"etag-remote-1"` {
		t.Fatalf("expected ETag %q, got %q", `"etag-remote-1"`, conflictErr.ETag)
	}
	wantConflicts := []string{"conf/imported.conf", "policy.json"}
	if !reflect.DeepEqual(conflictErr.Conflicts, wantConflicts) {
		t.Fatalf("expected conflicts %v, got %v", wantConflicts, conflictErr.Conflicts)
	}
	if store.puts != 0 {
		t.Fatalf("conflicting pass must not PUT, got %d PUTs", store.puts)
	}
}

func TestSyncResolvedPreservesNonConflictingUpdatesInBothDirections(t *testing.T) {
	t.Run("use_device keeps remote non-conflicting nodes update", func(t *testing.T) {
		store := &testS3ObjectStore{}
		server := httptest.NewTLSServer(store)
		defer server.Close()

		settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
		creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
		u, _ := settings.ObjectURL()

		store.seed(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":`+
			quoteJSON(confCloud)+`,"nodes.txt":`+quoteJSON(nodeA+nodeB)+`}}`, `"etag-1"`)
		base := sourcesync.Baseline{
			Target:   u.String(),
			MainConf: "conf/imported.conf",
			Hashes: map[string]string{
				"conf/imported.conf": sourcesync.Hash(confBase),
				"nodes.txt":          sourcesync.Hash(nodeA),
			},
		}
		local := sourcesync.Bundle{
			Version:  1,
			MainConf: "conf/imported.conf",
			Files: map[string]string{
				"conf/imported.conf": confDevice,
				"nodes.txt":          nodeA,
			},
		}

		res, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, base, sourcesync.ChoiceUseDevice, `"etag-1"`, server.Client())
		if err != nil {
			t.Fatalf("SyncResolved(use_device): %v", err)
		}
		if !res.Uploaded {
			t.Fatal("expected resolved device copy to upload to S3")
		}
		if res.Bundle.Files["conf/imported.conf"] != confDevice {
			t.Fatalf("expected device conf, got %q", res.Bundle.Files["conf/imported.conf"])
		}
		if res.Bundle.Files["nodes.txt"] != nodeA+nodeB {
			t.Fatalf("expected remote non-conflicting nodes.txt update to be preserved, got %q", res.Bundle.Files["nodes.txt"])
		}
		if !reflect.DeepEqual(res.Downloads, []string{"nodes.txt"}) {
			t.Fatalf("expected downloads [nodes.txt], got %v", res.Downloads)
		}
	})

	t.Run("use_cloud keeps local non-conflicting policy update", func(t *testing.T) {
		store := &testS3ObjectStore{}
		server := httptest.NewTLSServer(store)
		defer server.Close()

		settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
		creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
		u, _ := settings.ObjectURL()

		store.seed(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":`+
			quoteJSON(confCloud)+`,"policy.json":"[{\"match\":\"*.base.example\",\"action\":\"direct\"}]"}}`, `"etag-1"`)
		base := sourcesync.Baseline{
			Target:   u.String(),
			MainConf: "conf/imported.conf",
			Hashes: map[string]string{
				"conf/imported.conf": sourcesync.Hash(confBase),
				"policy.json":        sourcesync.Hash(`[{"match":"*.base.example","action":"direct"}]`),
			},
		}
		local := sourcesync.Bundle{
			Version:  1,
			MainConf: "conf/imported.conf",
			Files: map[string]string{
				"conf/imported.conf": confDevice,
				"policy.json":        `[{"match":"*.local.example","action":"proxy"}]`,
			},
		}

		res, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, base, sourcesync.ChoiceUseCloud, `"etag-1"`, server.Client())
		if err != nil {
			t.Fatalf("SyncResolved(use_cloud): %v", err)
		}
		if !res.Uploaded {
			t.Fatal("expected non-conflicting local policy edit to upload alongside adopted cloud conf")
		}
		if res.Bundle.Files["conf/imported.conf"] != confCloud {
			t.Fatalf("expected cloud conf, got %q", res.Bundle.Files["conf/imported.conf"])
		}
		if res.Bundle.Files["policy.json"] != `[{"match":"*.local.example","action":"proxy"}]` {
			t.Fatalf("expected local non-conflicting policy update preserved, got %q", res.Bundle.Files["policy.json"])
		}
		if !reflect.DeepEqual(res.Downloads, []string{"conf/imported.conf"}) {
			t.Fatalf("expected downloads [conf/imported.conf], got %v", res.Downloads)
		}
	})

	t.Run("main_conf conflict use_cloud adopts remote conf graph without uploading rejected local conf", func(t *testing.T) {
		store := &testS3ObjectStore{}
		server := httptest.NewTLSServer(store)
		defer server.Close()

		settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
		creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}

		store.seed(`{"version":1,"main_conf":"conf/macOS.conf","files":{"conf/macOS.conf":`+
			quoteJSON(confCloud)+`,"nodes.txt":`+quoteJSON(nodeA)+`}}`, `"etag-main-1"`)
		local := sourcesync.Bundle{
			Version:  1,
			MainConf: "conf/imported.conf",
			Files: map[string]string{
				"conf/imported.conf": confDevice,
				"nodes.txt":          nodeA,
			},
		}

		_, err := sourcesync.Sync(context.Background(), settings, creds, local, sourcesync.Baseline{}, server.Client())
		var conflictErr *sourcesync.ConflictError
		if !errors.As(err, &conflictErr) {
			t.Fatalf("expected *ConflictError on main_conf conflict, got %v", err)
		}
		if !reflect.DeepEqual(conflictErr.Conflicts, []string{"conf/imported.conf", "conf/macOS.conf"}) {
			t.Fatalf("expected main_conf conflict names [conf/imported.conf conf/macOS.conf], got %v", conflictErr.Conflicts)
		}

		res, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, sourcesync.Baseline{}, sourcesync.ChoiceUseCloud, conflictErr.ETag, server.Client())
		if err != nil {
			t.Fatalf("SyncResolved(main_conf use_cloud): %v", err)
		}
		if res.Uploaded || store.puts != 0 {
			t.Fatalf("expected 0 PUTs when adopting cloud conf graph with identical nodes, uploaded=%v puts=%d", res.Uploaded, store.puts)
		}
		if res.Bundle.MainConf != "conf/macOS.conf" {
			t.Fatalf("expected MainConf conf/macOS.conf, got %q", res.Bundle.MainConf)
		}
		if _, leaked := res.Bundle.Files["conf/imported.conf"]; leaked {
			t.Fatalf("rejected local conf/imported.conf should not remain in merged bundle: %v", res.Bundle.Files)
		}
		if !reflect.DeepEqual(res.Downloads, []string{"conf/macOS.conf"}) {
			t.Fatalf("expected downloads [conf/macOS.conf], got %v", res.Downloads)
		}
	})
}

func TestSyncResolvedRejectsStaleETagWithoutUploading(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}

	// Remote advanced to etag-2 after the user reviewed etag-1.
	store.seed(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":`+quoteJSON(confCloud)+`}}`, `"etag-2"`)
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files:    map[string]string{"conf/imported.conf": confDevice},
	}

	_, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, sourcesync.Baseline{}, sourcesync.ChoiceUseDevice, `"etag-1"`, server.Client())
	if err == nil {
		t.Fatal("expected stale ETag resolution to fail, got nil")
	}
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected refreshed *ConflictError on stale ETag, got %T (%v)", err, err)
	}
	if conflictErr.ETag != `"etag-2"` {
		t.Fatalf("expected refreshed ETag %q, got %q", `"etag-2"`, conflictErr.ETag)
	}
	if store.puts != 0 {
		t.Fatalf("stale resolution must not PUT, got %d PUTs", store.puts)
	}
}

func TestSyncResolvedHandlesAbsentRemoteDeletionConflict(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	u, _ := settings.ObjectURL()

	base := sourcesync.Baseline{
		Target:   u.String(),
		MainConf: "conf/imported.conf",
		Hashes:   map[string]string{"conf/imported.conf": sourcesync.Hash(confDevice)},
	}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files:    map[string]string{"conf/imported.conf": confDevice},
	}

	_, err := sourcesync.Sync(context.Background(), settings, creds, local, base, server.Client())
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected *ConflictError when remote bucket object vanished, got %v", err)
	}
	if conflictErr.ETag != sourcesync.AbsentETag {
		t.Fatalf("expected AbsentETag %q, got %q", sourcesync.AbsentETag, conflictErr.ETag)
	}

	res, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, base, sourcesync.ChoiceUseDevice, conflictErr.ETag, server.Client())
	if err != nil {
		t.Fatalf("SyncResolved(absent use_device): %v", err)
	}
	if !res.Uploaded || store.puts != 1 {
		t.Fatalf("expected 1 conditional If-None-Match PUT, uploaded=%v puts=%d", res.Uploaded, store.puts)
	}
}

func TestSyncConflictSnapshotIncludesLocalAndRemoteContentsAndMainConf(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	u, _ := settings.ObjectURL()

	// Multi-kind conflict:
	// - conf/device.conf vs conf/cloud.conf (main_conf conflict)
	// - nodes.txt (both copies changed)
	// - policy.json (remote removed known file)
	store.seed(`{"version":1,"main_conf":"conf/cloud.conf","files":{"conf/cloud.conf":`+
		quoteJSON(confCloud)+`,"nodes.txt":`+quoteJSON(nodeB)+`}}`, `"snap-etag-1"`)
	base := sourcesync.Baseline{
		Target:   u.String(),
		MainConf: "conf/base.conf",
		Hashes: map[string]string{
			"nodes.txt":   sourcesync.Hash(nodeA),
			"policy.json": sourcesync.Hash(`[{"match":"*.base.example","action":"direct"}]`),
		},
	}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/device.conf",
		Files: map[string]string{
			"conf/device.conf": confDevice,
			"nodes.txt":        nodeA + nodeB,
			"policy.json":      `[{"match":"*.base.example","action":"direct"}]`,
		},
	}

	_, err := sourcesync.Sync(context.Background(), settings, creds, local, base, server.Client())
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected *ConflictError, got %v", err)
	}
	snap := conflictErr.Snapshot()
	if snap.ETag != `"snap-etag-1"` {
		t.Fatalf("expected snapshot ETag %q, got %q", `"snap-etag-1"`, snap.ETag)
	}
	if snap.MainConf == nil || snap.MainConf.Local != "conf/device.conf" || snap.MainConf.Remote != "conf/cloud.conf" {
		t.Fatalf("expected MainConf conflict {conf/device.conf vs conf/cloud.conf}, got %+v", snap.MainConf)
	}
	wantFiles := []sourcesync.ConflictFile{
		{Name: "conf/cloud.conf", HasLocal: false, Remote: confCloud, HasRemote: true},
		{Name: "conf/device.conf", Local: confDevice, HasLocal: true, HasRemote: false},
		{Name: "nodes.txt", Local: nodeA + nodeB, HasLocal: true, Remote: nodeB, HasRemote: true},
		{Name: "policy.json", Local: `[{"match":"*.base.example","action":"direct"}]`, HasLocal: true, HasRemote: false},
	}
	if !reflect.DeepEqual(snap.Files, wantFiles) {
		t.Fatalf("unexpected snapshot files:\ngot:  %+v\nwant: %+v", snap.Files, wantFiles)
	}
}

func TestSyncWithResolutionSupportsPerFileAndCustomMergedContent(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	u, _ := settings.ObjectURL()

	const confMerged = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,device.example,PROXY\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"
	const subCloud = `[{"name":"CloudSub","url":"https://subs.example/feed","format":"auto"}]`

	// conf/imported.conf and policy.json conflict; nodes.txt changed only on device; subscriptions.json changed only in cloud.
	store.seed(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":`+
		quoteJSON(confCloud)+`,"nodes.txt":`+quoteJSON(nodeA)+`,"policy.json":"[{\"match\":\"*.cloud.example\",\"action\":\"proxy\"}]","subscriptions.json":`+quoteJSON(subCloud)+`}}`, `"res-etag-1"`)

	base := sourcesync.Baseline{
		Target:   u.String(),
		MainConf: "conf/imported.conf",
		Hashes: map[string]string{
			"conf/imported.conf": sourcesync.Hash(confBase),
			"nodes.txt":          sourcesync.Hash(nodeA),
			"policy.json":        sourcesync.Hash(`[{"match":"*.base.example","action":"direct"}]`),
		},
	}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files: map[string]string{
			"conf/imported.conf": confDevice,
			"nodes.txt":          nodeA + nodeB,
			"policy.json":        `[{"match":"*.device.example","action":"direct"}]`,
		},
	}

	// 1. Incomplete resolution (missing policy.json) still returns *ConflictError without uploading.
	_, err := sourcesync.SyncWithResolution(context.Background(), settings, creds, local, base, sourcesync.Resolution{
		Files: map[string]sourcesync.FileResolution{
			"conf/imported.conf": {Action: sourcesync.ActionCustom, Content: confMerged},
		},
	}, `"res-etag-1"`, server.Client())
	var partialConflict *sourcesync.ConflictError
	if !errors.As(err, &partialConflict) {
		t.Fatalf("expected *ConflictError for partial resolution, got %v", err)
	}
	if !reflect.DeepEqual(partialConflict.Conflicts, []string{"policy.json"}) {
		t.Fatalf("expected remaining conflict [policy.json], got %v", partialConflict.Conflicts)
	}
	if store.puts != 0 {
		t.Fatalf("partial resolution must not PUT, got %d", store.puts)
	}

	// 2. Invalid custom .conf (references missing relative include) fails validation before uploading.
	_, err = sourcesync.SyncWithResolution(context.Background(), settings, creds, local, base, sourcesync.Resolution{
		Files: map[string]sourcesync.FileResolution{
			"conf/imported.conf": {Action: sourcesync.ActionCustom, Content: "[General]\ninclude = missing.conf\n[Rule]\nFINAL,DIRECT\n"},
			"policy.json":        {Action: sourcesync.ActionUseCloud},
		},
	}, `"res-etag-1"`, server.Client())
	if err == nil || !strings.Contains(err.Error(), "conf include missing") {
		t.Fatalf("expected missing conf include error, got %v", err)
	}
	if store.puts != 0 {
		t.Fatalf("invalid custom resolution must not PUT, got %d", store.puts)
	}

	// 3. Valid mixed resolution: custom merged conf + custom formatted policy.json, while preserving non-conflicting nodes.txt (local) & subscriptions.json (cloud).
	res, err := sourcesync.SyncWithResolution(context.Background(), settings, creds, local, base, sourcesync.Resolution{
		Files: map[string]sourcesync.FileResolution{
			"conf/imported.conf": {Action: sourcesync.ActionCustom, Content: confMerged},
			"policy.json": {
				Action:  sourcesync.ActionCustom,
				Content: "[\n  {\"action\": \"direct\", \"match\": \"*.device.example\"},\n  {\"action\": \"proxy\", \"match\": \"*.cloud.example\"}\n]",
			},
		},
	}, `"res-etag-1"`, server.Client())
	if err != nil {
		t.Fatalf("SyncWithResolution valid mixed: %v", err)
	}
	if !res.Uploaded || store.puts != 1 {
		t.Fatalf("expected 1 conditional PUT, uploaded=%v puts=%d", res.Uploaded, store.puts)
	}
	if res.Bundle.Files["conf/imported.conf"] != confMerged {
		t.Fatalf("unexpected merged conf: %q", res.Bundle.Files["conf/imported.conf"])
	}
	wantCanonicalPolicy := `[{"match":"*.device.example","action":"direct"},{"match":"*.cloud.example","action":"proxy"}]`
	if res.Bundle.Files["policy.json"] != wantCanonicalPolicy {
		t.Fatalf("expected canonical merged policy %q, got %q", wantCanonicalPolicy, res.Bundle.Files["policy.json"])
	}
	if res.Bundle.Files["nodes.txt"] != nodeA+nodeB {
		t.Fatalf("expected local non-conflicting nodes.txt update preserved, got %q", res.Bundle.Files["nodes.txt"])
	}
	if res.Bundle.Files["subscriptions.json"] != subCloud {
		t.Fatalf("expected cloud non-conflicting subscriptions.json preserved, got %q", res.Bundle.Files["subscriptions.json"])
	}
	wantDownloads := []string{"conf/imported.conf", "policy.json", "subscriptions.json"}
	if !reflect.DeepEqual(res.Downloads, wantDownloads) {
		t.Fatalf("expected downloads %v (so mobile adopts custom edits too), got %v", wantDownloads, res.Downloads)
	}
}

func TestSyncWithResolutionResolvesMainConfAndDeletionConflicts(t *testing.T) {
	store := &testS3ObjectStore{}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	u, _ := settings.ObjectURL()

	// Remote has conf/mac.conf and deleted policy.json; local has conf/ios.conf and kept policy.json.
	store.seed(`{"version":1,"main_conf":"conf/mac.conf","files":{"conf/mac.conf":`+quoteJSON(confCloud)+`}}`, `"main-etag-1"`)
	base := sourcesync.Baseline{
		Target:   u.String(),
		MainConf: "conf/old.conf",
		Hashes: map[string]string{
			"policy.json": sourcesync.Hash(`[{"match":"*.old.example","action":"direct"}]`),
		},
	}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/ios.conf",
		Files: map[string]string{
			"conf/ios.conf": confDevice,
			"policy.json":   `[{"match":"*.old.example","action":"direct"}]`,
		},
	}

	const editedMacConf = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,edited-mac.example,PROXY\nFINAL,DIRECT\n"
	res, err := sourcesync.SyncWithResolution(context.Background(), settings, creds, local, base, sourcesync.Resolution{
		MainConf: "conf/mac.conf",
		Files: map[string]sourcesync.FileResolution{
			"conf/ios.conf": {Action: sourcesync.ActionDelete},
			"conf/mac.conf": {Action: sourcesync.ActionCustom, Content: editedMacConf},
			"policy.json":   {Action: sourcesync.ActionDelete},
		},
	}, `"main-etag-1"`, server.Client())
	if err != nil {
		t.Fatalf("SyncWithResolution main_conf + deletion: %v", err)
	}
	if res.Bundle.MainConf != "conf/mac.conf" {
		t.Fatalf("expected MainConf conf/mac.conf, got %q", res.Bundle.MainConf)
	}
	if _, exists := res.Bundle.Files["conf/ios.conf"]; exists {
		t.Fatalf("expected conf/ios.conf deleted, got %v", res.Bundle.Files)
	}
	if _, exists := res.Bundle.Files["policy.json"]; exists {
		t.Fatalf("expected policy.json deleted, got %v", res.Bundle.Files)
	}
	if res.Bundle.Files["conf/mac.conf"] != editedMacConf {
		t.Fatalf("expected edited conf/mac.conf, got %q", res.Bundle.Files["conf/mac.conf"])
	}
	wantDownloads := []string{"conf/ios.conf", "conf/mac.conf", "policy.json"}
	if !reflect.DeepEqual(res.Downloads, wantDownloads) {
		t.Fatalf("expected downloads %v (including deleted local keys so caller drops them), got %v", wantDownloads, res.Downloads)
	}
}

func quoteJSON(s string) string {
	replacer := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)
	return `"` + replacer.Replace(s) + `"`
}

func TestSyncWithResolutionNormalizesWeakETagAndDisablesGzipTransform(t *testing.T) {
	var (
		mu              sync.Mutex
		stored          = []byte(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":` + quoteJSON(confCloud) + `,"nodes.txt":` + quoteJSON(nodeB) + `}}`)
		strongETag      = `"r2-strong-1"`
		alwaysWeakOnGet bool
		puts            int
		getEncodings    []string
	)
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch req.Method {
		case http.MethodGet:
			ae := req.Header.Get("Accept-Encoding")
			getEncodings = append(getEncodings, ae)
			w.Header().Set("Content-Type", "application/json")
			// Simulate Cloudflare R2 / edge dynamic gzip compression:
			// whenever Accept-Encoding contains gzip (or a proxy forces weak ETag),
			// GET returns W/"<strongETag>" while PUT If-Match requires strong comparison.
			if strings.Contains(strings.ToLower(ae), "gzip") {
				w.Header().Set("Content-Encoding", "gzip")
				w.Header().Set("ETag", "W/"+strongETag)
				var buf bytes.Buffer
				gz := gzip.NewWriter(&buf)
				_, _ = gz.Write(stored)
				_ = gz.Close()
				_, _ = w.Write(buf.Bytes())
				return
			}
			if alwaysWeakOnGet {
				w.Header().Set("ETag", "W/"+strongETag)
			} else {
				w.Header().Set("ETag", strongETag)
			}
			_, _ = w.Write(stored)
		case http.MethodPut:
			ifMatch := req.Header.Get("If-Match")
			// RFC 9110 §13.1.1 & Cloudflare R2 PutObject: If-Match uses strong
			// comparison; any W/ weak validator fails with 412 Precondition Failed.
			if strings.HasPrefix(ifMatch, "W/") || strings.HasPrefix(ifMatch, "w/") || ifMatch != strongETag {
				http.Error(w, "PreconditionFailed: weak or mismatched If-Match "+ifMatch, http.StatusPreconditionFailed)
				return
			}
			body, _ := io.ReadAll(req.Body)
			puts++
			stored = body
			strongETag = fmt.Sprintf(`"r2-strong-%d"`, puts+1)
			w.Header().Set("ETag", strongETag)
		default:
			http.Error(w, req.Method, http.StatusMethodNotAllowed)
		}
	}))
	defer server.Close()

	// Use a standard http.Client cloned from server.Client()'s TLS config WITHOUT
	// DisableCompression=true (mirroring http.DefaultTransport in production).
	defaultLikeTransport := server.Client().Transport.(*http.Transport).Clone()
	defaultLikeTransport.DisableCompression = false
	prodClient := &http.Client{Transport: defaultLikeTransport}

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files: map[string]string{
			"conf/imported.conf": confDevice,
			"nodes.txt":          nodeA,
		},
	}

	_, err := sourcesync.Sync(context.Background(), settings, creds, local, sourcesync.Baseline{}, prodClient)
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected *ConflictError on initial sync, got %v", err)
	}
	if conflictErr.ETag != `"r2-strong-1"` {
		t.Fatalf("expected normalized strong ETag %q, got %q", `"r2-strong-1"`, conflictErr.ETag)
	}

	// Even if an intermediary unconditionally emits W/"..." on GET and caller passes W/"..." as reviewedETag,
	// SyncWithResolution must normalize both sides and send strong If-Match on PUT.
	mu.Lock()
	alwaysWeakOnGet = true
	mu.Unlock()

	res, err := sourcesync.SyncWithResolution(context.Background(), settings, creds, local, sourcesync.Baseline{}, sourcesync.Resolution{
		Files: map[string]sourcesync.FileResolution{
			"conf/imported.conf": {Action: sourcesync.ActionUseDevice},
			"nodes.txt":          {Action: sourcesync.ActionUseCloud},
		},
	}, `W/"r2-strong-1"`, prodClient)
	if err != nil {
		t.Fatalf("SyncWithResolution against R2 weak-ETag endpoint failed: %v", err)
	}
	if !res.Uploaded || puts != 1 {
		t.Fatalf("expected 1 successful conditional PUT, uploaded=%v puts=%d", res.Uploaded, puts)
	}
	for i, enc := range getEncodings {
		if enc != "identity" {
			t.Fatalf("GET #%d expected Accept-Encoding=identity to prevent edge gzip ETag weakening, got %q", i+1, enc)
		}
	}
}

func TestSyncWithResolutionRefreshesConflictSnapshotOnMidFlightPut412(t *testing.T) {
	var (
		mu             sync.Mutex
		stored         = []byte(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":` + quoteJSON(confCloud) + `}}`)
		currentETag    = `"raced-etag-1"`
		mutatedMidSync bool
		puts           int
	)
	const racedCloudConf = "[General]\nbypass-system = true\n[Rule]\nDOMAIN,cloud-raced-v2.example,PROXY\nFINAL,DIRECT\n"
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch req.Method {
		case http.MethodGet:
			w.Header().Set("ETag", currentETag)
			_, _ = w.Write(stored)
		case http.MethodPut:
			if !mutatedMidSync {
				// Simulate another device landing a PUT right between our GET and PUT.
				mutatedMidSync = true
				stored = []byte(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":` + quoteJSON(racedCloudConf) + `}}`)
				currentETag = `"raced-etag-2"`
			}
			if req.Header.Get("If-Match") != currentETag {
				http.Error(w, "PreconditionFailed", http.StatusPreconditionFailed)
				return
			}
			body, _ := io.ReadAll(req.Body)
			puts++
			stored = body
			currentETag = `"raced-etag-3"`
			w.Header().Set("ETag", currentETag)
		default:
			http.Error(w, req.Method, http.StatusMethodNotAllowed)
		}
	}))
	defer server.Close()

	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "bucket", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "test-access", SecretKey: "test-secret"}
	local := sourcesync.Bundle{
		Version:  1,
		MainConf: "conf/imported.conf",
		Files:    map[string]string{"conf/imported.conf": confDevice},
	}

	_, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, sourcesync.Baseline{}, sourcesync.ChoiceUseDevice, `"raced-etag-1"`, server.Client())
	var conflictErr *sourcesync.ConflictError
	if !errors.As(err, &conflictErr) {
		t.Fatalf("expected refreshed *ConflictError on mid-flight PUT 412 so mobile client updates reviewedETag, got %T (%v)", err, err)
	}
	if conflictErr.ETag != `"raced-etag-2"` {
		t.Fatalf("expected refreshed ETag %q, got %q", `"raced-etag-2"`, conflictErr.ETag)
	}
	if len(conflictErr.Files) != 1 || conflictErr.Files[0].Remote != racedCloudConf {
		t.Fatalf("expected refreshed remote snapshot %q, got %+v", racedCloudConf, conflictErr.Files)
	}

	// Second apply with the refreshed conflictErr.ETag must now succeed cleanly.
	res, err := sourcesync.SyncResolved(context.Background(), settings, creds, local, sourcesync.Baseline{}, sourcesync.ChoiceUseDevice, conflictErr.ETag, server.Client())
	if err != nil {
		t.Fatalf("retry with refreshed ETag failed: %v", err)
	}
	if !res.Uploaded || puts != 1 {
		t.Fatalf("expected retry PUT to upload once, uploaded=%v puts=%d", res.Uploaded, puts)
	}
}
