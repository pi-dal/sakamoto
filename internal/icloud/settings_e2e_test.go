package icloud_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/icloud"
)

// TestPortableSettingsSyncEndToEnd drives Mac ↔ phone ↔ second Mac through one
// shared iCloud folder using the watcher's real entry point (SyncConfig) and
// real sidecar files. Failure modes this guards, written before the code:
//
//  1. Desktop routing policies never reach the cloud (iOS/Android see none).
//  2. A phone policy/subscription edit only lands in a mirror file and never
//     reaches sakamoto.yaml, so generation keeps the old rules.
//  3. Swift/Kotlin JSON spelling (sorted keys, escaped slashes, "" format)
//     fabricates a conflict or an upload loop every minute.
//  4. Clearing every rule is mistaken for "absent" and is never propagated,
//     or the cleared rules are resurrected from the cloud copy.
//  5. An invalid remote rule is written into sakamoto.yaml, after which the
//     sidecar no longer loads and the desktop stops working.
//  6. Device-local settings (proxy chain, chain exit, uTLS fingerprint, API
//     secret, iCloud settings) leak to the cloud or get overwritten by a peer.
//  7. Edits on both sides without a shared baseline silently overwrite one.
//  8. A second computer joining with its own chain loses that chain.
func TestPortableSettingsSyncEndToEnd(t *testing.T) {
	cloud := t.TempDir()
	evidence := map[string]any{}

	newMac := func(name, exit string, rules []config.PolicyRule) (string, *config.Config) {
		t.Helper()
		dir := filepath.Join(t.TempDir(), name)
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		cfg := config.Default()
		cfg.ICloud.Enabled, cfg.ICloud.IncludeConf = true, false
		cfg.ICloud.Directory, cfg.ICloud.Files = cloud, []string{"nodes.txt"}
		cfg.NodesFile = filepath.Join(dir, "nodes.txt")
		cfg.ChainEnabled, cfg.ChainExit = true, exit
		cfg.UTLSFingerprint = "firefox"
		cfg.PolicyRules = rules
		path := filepath.Join(dir, "sakamoto.yaml")
		if err := cfg.Save(path); err != nil {
			t.Fatal(err)
		}
		loaded, err := config.Load(path)
		if err != nil {
			t.Fatal(err)
		}
		return path, loaded
	}
	pass := func(step, path string) []string {
		t.Helper()
		cfg, err := config.Load(path)
		if err != nil {
			t.Fatalf("%s: sidecar no longer loads: %v", step, err)
		}
		updates, err := icloud.SyncConfig(path, cfg)
		if err != nil {
			t.Fatalf("%s: %v", step, err)
		}
		evidence[step] = updates
		return updates
	}
	load := func(path string) *config.Config {
		t.Helper()
		cfg, err := config.Load(path)
		if err != nil {
			t.Fatal(err)
		}
		return cfg
	}
	cloudJSON := func(name string, into any) {
		t.Helper()
		raw, err := os.ReadFile(filepath.Join(cloud, name))
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(raw, into); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	phoneWrites := func(name, raw string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(cloud, name), []byte(raw), 0600); err != nil {
			t.Fatal(err)
		}
	}

	// 1. The Mac publishes its rules alongside nodes.
	macRules := []config.PolicyRule{{Match: "*.corp.example", Action: "direct"}, {Match: "keyword:tracker", Action: "reject"}}
	mac, _ := newMac("mac", "Residential-Exit", macRules)
	nodes := "ss://YWVzLTEyOC1nY206c2VjcmV0@203.0.113.9:8388#Residential-Exit\n"
	if err := os.WriteFile(load(mac).NodesFile, []byte(nodes), 0600); err != nil {
		t.Fatal(err)
	}
	pass("1-mac-first-pass", mac)
	var cloudRules []map[string]string
	cloudJSON("policy.json", &cloudRules)
	if len(cloudRules) != 2 || cloudRules[0]["match"] != "*.corp.example" || cloudRules[1]["action"] != "reject" {
		t.Fatalf("failure mode 1: desktop policies did not reach the cloud: %v", cloudRules)
	}

	// 6. Only portable sources are in the cloud; device settings are not.
	secret := load(mac).API.Secret
	var cloudFiles []string
	_ = filepath.WalkDir(cloud, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		rel, _ := filepath.Rel(cloud, path)
		cloudFiles = append(cloudFiles, rel)
		raw, _ := os.ReadFile(path)
		for _, private := range []string{secret, "chain_exit", "chain_enabled", "firefox", "icloud"} {
			if strings.Contains(string(raw), private) {
				t.Fatalf("failure mode 6: %s leaked device-local %q", rel, private)
			}
		}
		return nil
	})
	sort.Strings(cloudFiles)
	evidence["cloud-files-after-first-pass"] = cloudFiles
	for _, name := range cloudFiles {
		if name != "nodes.txt" && name != "policy.json" && name != "groups.json" {
			t.Fatalf("failure mode 6: unexpected cloud file %s", name)
		}
	}

	// 3. Idempotent: an unchanged pass neither uploads nor downloads.
	if updates := pass("2-mac-idle-pass", mac); len(updates) != 0 {
		t.Fatalf("failure mode 3: idle pass changed files: %v", updates)
	}

	// 2/3. The phone rewrites both files in Swift JSONEncoder spelling.
	phoneWrites("policy.json", `[{"action":"proxy","match":"https:\/\/chat.example\/c"},{"action":"direct","match":"cidr:10.0.0.0\/8"}]`)
	phoneWrites("subscriptions.json", `[{"format":"","name":"Phone sub","url":"https:\/\/sub.example\/s"}]`)
	pass("3-mac-adopts-phone-edit", mac)
	got := load(mac)
	wantRules := []config.PolicyRule{{Match: "https://chat.example/c", Action: "proxy"}, {Match: "cidr:10.0.0.0/8", Action: "direct"}}
	if !reflect.DeepEqual(got.PolicyRules, wantRules) {
		t.Fatalf("failure mode 2: phone policy not adopted into sakamoto.yaml: %+v", got.PolicyRules)
	}
	if len(got.Subscriptions) != 1 || got.Subscriptions[0].Name != "Phone sub" || got.Subscriptions[0].URL != "https://sub.example/s" {
		t.Fatalf("failure mode 2: phone subscription not adopted: %+v", got.Subscriptions)
	}
	if !got.ChainEnabled || got.ChainExit != "Residential-Exit" || got.UTLSFingerprint != "firefox" || got.API.Secret != secret {
		t.Fatalf("failure mode 6: adoption overwrote device-local settings: chain=%v exit=%q fp=%q", got.ChainEnabled, got.ChainExit, got.UTLSFingerprint)
	}
	if updates := pass("4-mac-idle-after-phone", mac); len(updates) != 0 {
		t.Fatalf("failure mode 3: foreign JSON spelling caused churn: %v", updates)
	}

	// 8. A second Mac with its own chain joins and receives nodes and rules.
	other, _ := newMac("other-mac", "Office-Exit", nil)
	pass("5-second-mac-joins", other)
	joined := load(other)
	if !reflect.DeepEqual(joined.PolicyRules, wantRules) || len(joined.Subscriptions) != 1 {
		t.Fatalf("second computer did not receive portable settings: %+v %+v", joined.PolicyRules, joined.Subscriptions)
	}
	if raw, _ := os.ReadFile(joined.NodesFile); string(raw) != nodes {
		t.Fatalf("second computer did not receive nodes: %q", raw)
	}
	if !joined.ChainEnabled || joined.ChainExit != "Office-Exit" {
		t.Fatalf("failure mode 8: second computer lost its own chain: %v %q", joined.ChainEnabled, joined.ChainExit)
	}

	// 4. Clearing every rule propagates as an explicit empty list.
	cleared := load(mac)
	cleared.PolicyRules = nil
	if err := cleared.Save(mac); err != nil {
		t.Fatal(err)
	}
	pass("6-mac-clears-rules", mac)
	var empty []map[string]string
	cloudJSON("policy.json", &empty)
	if empty == nil || len(empty) != 0 {
		t.Fatalf("failure mode 4: cleared rules were not published as []: %v", empty)
	}
	pass("7-second-mac-receives-clear", other)
	if rules := load(other).PolicyRules; len(rules) != 0 {
		t.Fatalf("failure mode 4: clear did not propagate: %+v", rules)
	}
	if updates := pass("8-mac-idle-after-clear", mac); len(updates) != 0 {
		t.Fatalf("failure mode 4: cleared rules resurrected or churned: %v", updates)
	}

	// 5. An invalid remote rule is refused and the sidecar stays loadable.
	phoneWrites("policy.json", `[{"action":"chain","match":"bad.example"}]`)
	cfg := load(mac)
	if _, err := icloud.SyncConfig(mac, cfg); err == nil {
		t.Fatal("failure mode 5: invalid remote policy was accepted")
	} else {
		evidence["9-invalid-remote-refused"] = err.Error()
	}
	if rules := load(mac).PolicyRules; len(rules) != 0 {
		t.Fatalf("failure mode 5: invalid rule reached sakamoto.yaml: %+v", rules)
	}
	phoneWrites("policy.json", `[]`)

	// 7. Edits on both sides stop the pass without overwriting either copy.
	local := load(mac)
	local.PolicyRules = []config.PolicyRule{{Match: "mac.example", Action: "direct"}}
	if err := local.Save(mac); err != nil {
		t.Fatal(err)
	}
	phoneWrites("policy.json", `[{"action":"proxy","match":"phone.example"}]`)
	if _, err := icloud.SyncConfig(mac, load(mac)); err == nil || !strings.Contains(err.Error(), "both sides") {
		t.Fatalf("failure mode 7: simultaneous edits were not reported as a conflict: %v", err)
	} else {
		evidence["10-conflict-reported"] = err.Error()
	}
	cloudJSON("policy.json", &cloudRules)
	if rules := load(mac).PolicyRules; len(rules) != 1 || rules[0].Match != "mac.example" || len(cloudRules) != 1 || cloudRules[0]["match"] != "phone.example" {
		t.Fatalf("failure mode 7: a conflicting copy was overwritten: local=%+v cloud=%v", rules, cloudRules)
	}

	if dir := os.Getenv("SAKAMOTO_TEST_ARTIFACT_DIR"); dir != "" {
		raw, _ := json.MarshalIndent(evidence, "", "  ")
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "icloud-portable-settings.json"), raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
}
