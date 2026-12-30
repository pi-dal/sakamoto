package s3sync

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/pkg/sourcesync"
)

// fakeR2 enforces what Cloudflare R2 requires of this client: path-style
// /bucket/key addressing, SigV4 scoped to region "auto", ETags, and
// conditional PutObject (If-None-Match: * on create, If-Match on update).
type fakeR2 struct {
	mu       sync.Mutex
	object   []byte
	etag     string
	puts     int
	rejected []string
}

func (r *fakeR2) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	reject := func(code int, why string) {
		r.rejected = append(r.rejected, why)
		http.Error(w, why, code)
	}
	if req.URL.Path != "/sakamoto-sync/sakamoto/sources-v1.json" {
		reject(404, "not path-style bucket/key: "+req.URL.Path)
		return
	}
	auth := req.Header.Get("Authorization")
	if !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 Credential=r2-access/") || !strings.Contains(auth, "/auto/s3/aws4_request") {
		reject(403, "signature not scoped to region auto")
		return
	}
	switch req.Method {
	case "GET":
		if r.object == nil {
			http.Error(w, "NoSuchKey", 404)
			return
		}
		w.Header().Set("ETag", r.etag)
		_, _ = w.Write(r.object)
	case "PUT":
		body, _ := io.ReadAll(req.Body)
		if sum := sha256.Sum256(body); req.Header.Get("X-Amz-Content-Sha256") != hex.EncodeToString(sum[:]) {
			reject(400, "payload hash mismatch")
			return
		}
		match, none := req.Header.Get("If-Match"), req.Header.Get("If-None-Match")
		if (r.object == nil && none != "*") || (r.object != nil && match != r.etag) {
			reject(412, "unconditional or stale PUT")
			return
		}
		r.puts++
		r.object = body
		r.etag = fmt.Sprintf("\"v%d\"", r.puts)
		w.Header().Set("ETag", r.etag)
	default:
		reject(405, req.Method)
	}
}

func (r *fakeR2) bundle(t *testing.T) sourcesync.Bundle {
	t.Helper()
	r.mu.Lock()
	defer r.mu.Unlock()
	b, err := sourcesync.Decode(string(r.object))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// TestR2PortableSourcesEndToEnd syncs a Mac and an iPhone through R2 with the
// real sidecar adapter (Mac) and the shared engine the apps call (phone).
// Failure modes this guards, written before the code:
//
//  1. The Mac and the phone name the same conf differently (conf/macOS.conf vs
//     conf/sources/current/macOS.conf), so their first sync stops with
//     "main conf changed on both devices" and nothing syncs at all.
//  2. With conf sync off, the Mac still uploads its platform rule conf.
//  3. With conf sync off, a conf another device uploaded is deleted from the
//     bucket or downloaded and switched to as the Mac's rule profile.
//  4. Nodes or policies stop flowing in either direction.
//  5. Proxy chain settings or credentials leak into the bucket, or a
//     download overwrites the Mac's own chain.
//  6. An unchanged pass re-uploads every minute.
//  7. Conf hashes enter the baseline while excluded, so enabling conf later
//     silently overwrites another device's conf instead of reporting it.
//  8. The phone's adoption sees a conf change it did not make.
func TestR2PortableSourcesEndToEnd(t *testing.T) {
	r2 := &fakeR2{}
	server := httptest.NewTLSServer(r2)
	defer server.Close()
	client := server.Client()
	ctx := context.Background()
	evidence := map[string]any{}
	settings := sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "sakamoto-sync", Prefix: "sakamoto"}
	creds := sourcesync.Credentials{AccessKey: "r2-access", SecretKey: "r2-secret-value"}

	// The Mac: platform conf with a relative include, a chain, conf sync off.
	dir := t.TempDir()
	path := filepath.Join(dir, "sakamoto.yaml")
	confDir := filepath.Join(dir, "sources", "current")
	if err := os.MkdirAll(confDir, 0700); err != nil {
		t.Fatal(err)
	}
	macConf := "[General]\ninclude = extra.conf\n[Rule]\nDOMAIN,mac-only.example,DIRECT\nFINAL,PROXY\n"
	if err := os.WriteFile(filepath.Join(confDir, "macOS.conf"), []byte(macConf), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(confDir, "extra.conf"), []byte("[Rule]\nDOMAIN,extra.example,PROXY\n"), 0600); err != nil {
		t.Fatal(err)
	}
	nodes := "ss://YWVzLTEyOC1nY206c2VjcmV0@203.0.113.9:8388#Residential-Exit\n"
	cfg := config.Default()
	cfg.NodesFile = filepath.Join(dir, "nodes.txt")
	cfg.ConfPath = filepath.Join(confDir, "macOS.conf")
	cfg.ChainEnabled, cfg.ChainExit, cfg.UTLSFingerprint = true, "Residential-Exit", "firefox"
	cfg.PolicyRules = []config.PolicyRule{{Match: "*.corp.example", Action: "direct"}}
	cfg.S3 = settings
	off := false
	cfg.S3.IncludeConf = &off
	if err := os.WriteFile(cfg.NodesFile, []byte(nodes), 0600); err != nil {
		t.Fatal(err)
	}
	if err := cfg.Save(path); err != nil {
		t.Fatal(err)
	}
	if err := SaveCredentials(dir, creds); err != nil {
		t.Fatal(err)
	}
	mac := func(step string) []string {
		t.Helper()
		report, err := syncWithClient(ctx, path, client)
		if err != nil {
			t.Fatalf("%s: %v (server rejected: %v)", step, err, r2.rejected)
		}
		messages := report.Messages
		evidence[step] = messages
		return messages
	}
	load := func() *config.Config {
		t.Helper()
		c, err := config.Load(path)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	assertMacLocal := func(step string) {
		t.Helper()
		c := load()
		if c.ConfPath != filepath.Join(confDir, "macOS.conf") {
			t.Fatalf("failure mode 3 (%s): Mac switched rule profile to %s", step, c.ConfPath)
		}
		if _, err := os.Stat(filepath.Join(dir, "sources", "s3")); !os.IsNotExist(err) {
			t.Fatalf("failure mode 3 (%s): a remote conf was written locally", step)
		}
		if !c.ChainEnabled || c.ChainExit != "Residential-Exit" || c.UTLSFingerprint != "firefox" {
			t.Fatalf("failure mode 5 (%s): device-local chain changed", step)
		}
		var base sourcesync.Baseline
		raw, _ := os.ReadFile(filepath.Join(dir, StateFile))
		_ = json.Unmarshal(raw, &base)
		for name := range base.Hashes {
			if strings.HasPrefix(name, "conf/") || base.MainConf != "" {
				t.Fatalf("failure mode 7 (%s): excluded conf entered the baseline: %v", step, base)
			}
		}
	}

	// 1/2/5. The Mac publishes nodes and policies only.
	mac("1-mac-first-pass")
	remote := r2.bundle(t)
	evidence["bucket-after-mac"] = keys(remote)
	if remote.Files["nodes.txt"] != nodes || !strings.Contains(remote.Files["policy.json"], "*.corp.example") {
		t.Fatalf("failure mode 4: Mac sources missing from bucket: %v", keys(remote))
	}
	if remote.MainConf != "" || hasConf(remote) {
		t.Fatalf("failure mode 2: Mac uploaded its platform conf: %v", keys(remote))
	}
	raw, _ := json.Marshal(remote)
	for _, private := range []string{"chain", "Residential-Exit\"", "firefox", "r2-secret-value", load().API.Secret} {
		if strings.Contains(string(raw), private) {
			t.Fatalf("failure mode 5: bucket contains device-local %q", private)
		}
	}
	assertMacLocal("1")

	// 6. Idle pass: no upload.
	mac("2-mac-idle")
	if r2.puts != 1 {
		t.Fatalf("failure mode 6: idle pass uploaded (%d PUTs)", r2.puts)
	}

	// 1/8. The phone joins with its own conf name, as a host export creates it,
	// and the shared engine's default (conf included).
	phoneConf := "[General]\nbypass-system = true\n[Rule]\nDOMAIN,phone-only.example,DIRECT\nFINAL,PROXY\n"
	phone := sourcesync.Bundle{Version: 1, MainConf: "conf/sources/current/macOS.conf", Files: map[string]string{
		"nodes.txt":                       nodes,
		"policy.json":                     `[{"action":"direct","match":"*.corp.example"}]`,
		"conf/sources/current/macOS.conf": phoneConf,
	}}
	result, err := sourcesync.Sync(ctx, settings, creds, phone, sourcesync.Baseline{}, client)
	if err != nil {
		t.Fatalf("phone first sync: %v", err)
	}
	phoneBase := result.Baseline
	if result.Bundle.MainConf != phone.MainConf || len(result.Downloads) != 0 {
		t.Fatalf("failure mode 8: phone saw a conf change it did not make: %+v", result)
	}

	// 4. The phone adds a node and a rule (Swift JSON spelling).
	phoneNode := "vless://8a1c1f8e-0d6b-4a35-9d3f-6c2f0c1d2e3f@198.51.100.7:443?security=tls&sni=edge.example#Phone-Added\n"
	phone.Files["nodes.txt"] = nodes + phoneNode
	phone.Files["policy.json"] = `[{"action":"direct","match":"*.corp.example"},{"action":"proxy","match":"https:\/\/chat.example\/c"}]`
	if result, err = sourcesync.Sync(ctx, settings, creds, phone, phoneBase, client); err != nil {
		t.Fatalf("phone edit: %v", err)
	}
	phoneBase = result.Baseline
	evidence["bucket-after-phone"] = keys(r2.bundle(t))

	// 3/4/5. The Mac adopts nodes and rules but neither the phone's conf nor
	// a different chain.
	mac("3-mac-adopts-phone")
	got := load()
	if raw, _ := os.ReadFile(got.NodesFile); string(raw) != nodes+phoneNode {
		t.Fatalf("failure mode 4: phone node not adopted: %q", raw)
	}
	want := []config.PolicyRule{{Match: "*.corp.example", Action: "direct"}, {Match: "https://chat.example/c", Action: "proxy"}}
	if !reflect.DeepEqual(got.PolicyRules, want) {
		t.Fatalf("failure mode 4: phone rules not adopted: %+v", got.PolicyRules)
	}
	assertMacLocal("3")
	puts := r2.puts
	mac("4-mac-idle-after-phone")
	if r2.puts != puts {
		t.Fatalf("failure mode 6: idle pass after adoption uploaded")
	}
	if b := r2.bundle(t); b.Files["conf/sources/current/macOS.conf"] != phoneConf || b.MainConf != phone.MainConf {
		t.Fatalf("failure mode 3: Mac removed the phone's conf from the bucket: %v", keys(b))
	}

	// 4/8. A Mac node edit reaches the phone; the phone keeps its own conf.
	if err := os.WriteFile(got.NodesFile, []byte(phoneNode), 0600); err != nil {
		t.Fatal(err)
	}
	mac("5-mac-edits-nodes")
	if result, err = sourcesync.Sync(ctx, settings, creds, phone, phoneBase, client); err != nil {
		t.Fatalf("phone pull: %v", err)
	}
	if result.Bundle.Files["nodes.txt"] != phoneNode || !reflect.DeepEqual(result.Downloads, []string{"nodes.txt"}) {
		t.Fatalf("failure mode 4: Mac node edit did not reach the phone: %v", result.Downloads)
	}
	if result.Bundle.Files["conf/sources/current/macOS.conf"] != phoneConf {
		t.Fatalf("failure mode 8: phone conf changed")
	}
	evidence["phone-downloads-after-mac-edit"] = result.Downloads

	// 1/7. Turning conf sync on later is a reported conflict, never a silent
	// overwrite of the phone's conf or a profile switch on the Mac.
	enabled := load()
	enabled.S3.IncludeConf = nil
	if err := enabled.Save(path); err != nil {
		t.Fatal(err)
	}
	before := r2.bundle(t)
	if _, err := syncWithClient(ctx, path, client); err == nil {
		t.Fatal("failure mode 7: enabling conf sync overwrote a different remote conf without a conflict")
	} else {
		evidence["6-enable-conf-reports-conflict"] = err.Error()
	}
	if after := r2.bundle(t); !reflect.DeepEqual(before, after) {
		t.Fatal("failure mode 7: conflicting pass modified the bucket")
	}
	assertMacLocal("6")

	if len(r2.rejected) != 0 {
		t.Fatalf("R2 contract violated: %v", r2.rejected)
	}
	evidence["puts"] = r2.puts
	if out := os.Getenv("SAKAMOTO_TEST_ARTIFACT_DIR"); out != "" {
		raw, _ := json.MarshalIndent(evidence, "", "  ")
		if err := os.MkdirAll(out, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(out, "r2-portable-sources.json"), raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func keys(b sourcesync.Bundle) []string {
	out := []string{"main_conf=" + b.MainConf}
	for name := range b.Files {
		out = append(out, name)
	}
	return out
}

func hasConf(b sourcesync.Bundle) bool {
	for name := range b.Files {
		if strings.HasPrefix(name, "conf/") {
			return true
		}
	}
	return false
}

func TestS3SyncReportCarriesAdoptionAutoApply(t *testing.T) {
	for _, tc := range []struct {
		name            string
		start, adoption bool
	}{
		{"opted in", true, true},
		{"revoked during GET", true, false},
		{"enabled during GET", false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "sakamoto.yaml")
			r2 := &fakeR2{etag: `"v1"`, object: []byte(`{"version":1,"files":{"policy.json":"[]"}}`)}
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				if req.Method == "GET" && tc.start != tc.adoption {
					edited, err := config.Load(path)
					if err != nil {
						t.Error(err)
						return
					}
					edited.S3AutoApply = tc.adoption
					if err := edited.Save(path); err != nil {
						t.Error(err)
					}
				}
				r2.ServeHTTP(w, req)
			}))
			defer server.Close()
			cfg := config.Default()
			cfg.NodesFile = filepath.Join(dir, "nodes.txt")
			cfg.ConfPath = ""
			cfg.S3 = sourcesync.Settings{Enabled: true, Endpoint: server.URL, Region: "auto", Bucket: "sakamoto-sync", Prefix: "sakamoto"}
			cfg.S3AutoApply = tc.start
			if err := cfg.Save(path); err != nil {
				t.Fatal(err)
			}
			if err := SaveCredentials(dir, sourcesync.Credentials{AccessKey: "r2-access", SecretKey: "r2-secret-value"}); err != nil {
				t.Fatal(err)
			}
			report, err := syncWithClient(t.Context(), path, server.Client())
			if err != nil {
				t.Fatal(err)
			}
			after, err := config.Load(path)
			if err != nil {
				t.Fatal(err)
			}
			if !report.Downloaded || report.S3AutoApply != tc.adoption || after.S3AutoApply != tc.adoption {
				t.Fatalf("report=%+v saved opt-in=%t, want download with opt-in=%t", report, after.S3AutoApply, tc.adoption)
			}
		})
	}
}
