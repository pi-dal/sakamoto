package mobilecore

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
)

type bridgeTestS3 struct {
	mu     sync.Mutex
	object []byte
	etag   string
	puts   int
}

func (s *bridgeTestS3) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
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
		if s.object != nil && req.Header.Get("If-Match") != s.etag {
			http.Error(w, "stale If-Match", http.StatusPreconditionFailed)
			return
		}
		s.puts++
		s.object = body
		s.etag = fmt.Sprintf("\"v%d\"", s.puts)
		w.Header().Set("ETag", s.etag)
	default:
		http.Error(w, req.Method, http.StatusMethodNotAllowed)
	}
}

func TestS3SyncRequestConflictMetadataAndResolution(t *testing.T) {
	store := &bridgeTestS3{
		object: []byte(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":"[Rule]\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"}}`),
		etag:   `"bridge-etag-1"`,
	}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := fmt.Sprintf(`{"enabled":true,"endpoint":%q,"region":"auto","bucket":"b","prefix":"sakamoto"}`, server.URL)
	creds := `{"access_key":"fixture","secret_key":"fixture"}`
	local := `{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":"[Rule]\nDOMAIN,device.example,PROXY\nFINAL,DIRECT\n"}}`

	req := NewS3SyncRequest()
	req.client = server.Client()
	_, err := req.Run(settings, creds, local, "")
	if err == nil || !strings.Contains(err.Error(), "sync conflict:") {
		t.Fatalf("expected sync conflict error, got %v", err)
	}
	if req.ConflictETag() != `"bridge-etag-1"` {
		t.Fatalf("expected ConflictETag %q, got %q", `"bridge-etag-1"`, req.ConflictETag())
	}
	var names []string
	if err := json.Unmarshal([]byte(req.ConflictNamesJSON()), &names); err != nil {
		t.Fatalf("unmarshal ConflictNamesJSON(%q): %v", req.ConflictNamesJSON(), err)
	}
	if !reflect.DeepEqual(names, []string{"conf/imported.conf"}) {
		t.Fatalf("expected conflict names [conf/imported.conf], got %v", names)
	}

	resolveReq := NewS3SyncRequest()
	resolveReq.client = server.Client()
	raw, err := resolveReq.RunWithChoice(settings, creds, local, "", "use_device", req.ConflictETag())
	if err != nil {
		t.Fatalf("RunWithChoice(use_device): %v", err)
	}
	if resolveReq.ConflictETag() != "" || resolveReq.ConflictNamesJSON() != "" {
		t.Fatalf("expected cleared conflict metadata on resolved pass, got etag=%q names=%q", resolveReq.ConflictETag(), resolveReq.ConflictNamesJSON())
	}
	var parsed struct {
		Uploaded bool `json:"uploaded"`
		Bundle   struct {
			Files map[string]string `json:"files"`
		} `json:"bundle"`
	}
	if err := json.Unmarshal([]byte(raw), &parsed); err != nil {
		t.Fatal(err)
	}
	if !parsed.Uploaded || !strings.Contains(parsed.Bundle.Files["conf/imported.conf"], "device.example") {
		t.Fatalf("unexpected resolved payload: %+v", parsed)
	}
}

func TestS3SyncRequestConflictSnapshotAndCustomResolution(t *testing.T) {
	store := &bridgeTestS3{
		object: []byte(`{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":"[Rule]\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"}}`),
		etag:   `"bridge-etag-custom-1"`,
	}
	server := httptest.NewTLSServer(store)
	defer server.Close()

	settings := fmt.Sprintf(`{"enabled":true,"endpoint":%q,"region":"auto","bucket":"b","prefix":"sakamoto"}`, server.URL)
	creds := `{"access_key":"fixture","secret_key":"fixture"}`
	local := `{"version":1,"main_conf":"conf/imported.conf","files":{"conf/imported.conf":"[Rule]\nDOMAIN,device.example,PROXY\nFINAL,DIRECT\n"}}`

	req := NewS3SyncRequest()
	req.client = server.Client()
	_, err := req.Run(settings, creds, local, "")
	if err == nil {
		t.Fatal("expected conflict error")
	}
	var snap struct {
		ETag  string `json:"etag"`
		Files []struct {
			Name      string `json:"name"`
			Local     string `json:"local"`
			HasLocal  bool   `json:"has_local"`
			Remote    string `json:"remote"`
			HasRemote bool   `json:"has_remote"`
		} `json:"files"`
	}
	if err := json.Unmarshal([]byte(req.ConflictSnapshotJSON()), &snap); err != nil {
		t.Fatalf("unmarshal ConflictSnapshotJSON(%q): %v", req.ConflictSnapshotJSON(), err)
	}
	if snap.ETag != `"bridge-etag-custom-1"` || len(snap.Files) != 1 || snap.Files[0].Name != "conf/imported.conf" ||
		!snap.Files[0].HasLocal || !strings.Contains(snap.Files[0].Local, "device.example") ||
		!snap.Files[0].HasRemote || !strings.Contains(snap.Files[0].Remote, "cloud.example") {
		t.Fatalf("unexpected conflict snapshot: %+v", snap)
	}

	mergedConf := "[Rule]\nDOMAIN,device.example,PROXY\nDOMAIN,cloud.example,PROXY\nFINAL,DIRECT\n"
	resolutionJSON, _ := json.Marshal(map[string]any{
		"files": map[string]any{
			"conf/imported.conf": map[string]any{
				"action":  "custom",
				"content": mergedConf,
			},
		},
	})
	resolveReq := NewS3SyncRequest()
	resolveReq.client = server.Client()
	raw, err := resolveReq.RunWithResolution(settings, creds, local, "", string(resolutionJSON), snap.ETag)
	if err != nil {
		t.Fatalf("RunWithResolution: %v", err)
	}
	if resolveReq.ConflictSnapshotJSON() != "" {
		t.Fatalf("expected cleared snapshot after resolved pass, got %q", resolveReq.ConflictSnapshotJSON())
	}
	var result struct {
		Uploaded  bool     `json:"uploaded"`
		Downloads []string `json:"downloads"`
		Bundle    struct {
			Files map[string]string `json:"files"`
		} `json:"bundle"`
	}
	if err := json.Unmarshal([]byte(raw), &result); err != nil {
		t.Fatal(err)
	}
	if !result.Uploaded || result.Bundle.Files["conf/imported.conf"] != mergedConf {
		t.Fatalf("unexpected custom-resolved bundle: %+v", result)
	}
	if !reflect.DeepEqual(result.Downloads, []string{"conf/imported.conf"}) {
		t.Fatalf("expected downloads [conf/imported.conf], got %v", result.Downloads)
	}
}

func TestValidateSourceFileAcceptsBothS3AndICloudConfNamesAndRejectsInvalidContent(t *testing.T) {
	if err := ValidateSourceFile("main.conf", "[Rule]\nDOMAIN,ok.example,PROXY\nFINAL,DIRECT\n"); err != nil {
		t.Fatalf("expected unprefixed iCloud .conf to pass, got %v", err)
	}
	if err := ValidateSourceFile("conf/nested/leaf.conf", "[Rule]\nDOMAIN,leaf.example,DIRECT\n"); err != nil {
		t.Fatalf("expected prefixed S3 .conf to pass, got %v", err)
	}
	if err := ValidateSourceFile("nodes.txt", "not-a-share-link\n"); err == nil {
		t.Fatal("expected invalid node share link to fail")
	}
	if err := ValidateSourceFile("policy.json", `[{"match":"*.example","action":"invalid-action"}]`); err == nil {
		t.Fatal("expected invalid policy action to fail")
	}
	if err := ValidateSourceFile("../escape.conf", "[Rule]\nFINAL,DIRECT\n"); err == nil {
		t.Fatal("expected traversal path to fail")
	}
}
