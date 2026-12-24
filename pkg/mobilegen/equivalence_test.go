package mobilegen

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"github.com/pi-dal/sakamoto/internal/icloud"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
	"github.com/sagernet/sing-box/common/srs"
)

func TestGenerateProfilePreservesRuleSetsAndRoutingSemantics(t *testing.T) {
	bundle := `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ndns-server = 192.0.2.53\n[Rule]\nDOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nDOMAIN-SUFFIX,proxied.example,PROXY\nFINAL,DIRECT\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n",
    "policy.json": "[{\"match\":\"override.example\",\"action\":\"proxy\"}]"
  }
}`
	encoded, err := GenerateProfileJSON(bundle, `{"mode":"auto","threshold":3}`)
	if err != nil {
		t.Fatalf("GenerateProfileJSON: %v", err)
	}
	var pkg struct {
		Format      string            `json:"format"`
		Config      string            `json:"config"`
		Files       map[string][]byte `json:"files"`
		SourceFinal string            `json:"sourceFinal"`
	}
	if err := json.Unmarshal([]byte(encoded), &pkg); err != nil {
		t.Fatalf("unmarshal package: %v", err)
	}
	if pkg.Format != "sakamoto-tunnel-v1" || pkg.SourceFinal != "DIRECT" {
		t.Fatalf("unexpected package metadata: format=%q sourceFinal=%q", pkg.Format, pkg.SourceFinal)
	}
	var root map[string]any
	if err := json.Unmarshal([]byte(pkg.Config), &root); err != nil {
		t.Fatalf("unmarshal generated config: %v", err)
	}
	route, ok := root["route"].(map[string]any)
	if !ok {
		t.Fatal("missing route object")
	}
	sets, _ := route["rule_set"].([]any)
	knownSets := map[string]bool{}
	for _, item := range sets {
		m, _ := item.(map[string]any)
		tag, _ := m["tag"].(string)
		knownSets[tag] = true
	}
	for _, required := range []string{"rs-proxy", "rs-direct", "rs-reject"} {
		if !knownSets[required] {
			t.Fatalf("missing expected rule_set %q in %v", required, knownSets)
		}
	}
	rules, _ := route["rules"].([]any)
	hasProxyRule, hasDirectRule, hasRejectRule := false, false, false
	for _, item := range rules {
		r, _ := item.(map[string]any)
		rs, _ := r["rule_set"].([]any)
		if len(rs) == 1 {
			switch rs[0] {
			case "rs-proxy":
				hasProxyRule = true
			case "rs-direct":
				hasDirectRule = true
			case "rs-reject":
				hasRejectRule = true
			}
		}
	}
	if !hasProxyRule || !hasDirectRule || !hasRejectRule {
		t.Fatalf("missing compiled rule_set route rules: proxy=%v direct=%v reject=%v", hasProxyRule, hasDirectRule, hasRejectRule)
	}
	for _, requiredFile := range []string{"rules/proxy.srs", "rules/direct.srs", "rules/reject.srs"} {
		if len(pkg.Files[requiredFile]) == 0 {
			t.Fatalf("missing packaged rule file %s", requiredFile)
		}
	}
}

func TestGenerateProfileNodesOnlyRetainsAnchorsAndPreflight(t *testing.T) {
	bundle := `{
  "version": 1,
  "files": {
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`
	basePkgJSON, err := GenerateProfileJSON(bundle, `{"mode":"off","threshold":3}`)
	if err != nil {
		t.Fatalf("baseline GenerateProfileJSON: %v", err)
	}
	var basePkg struct {
		Config string `json:"config"`
	}
	if err := json.Unmarshal([]byte(basePkgJSON), &basePkg); err != nil {
		t.Fatal(err)
	}
	pin, err := regionaldns.RelayFingerprint([]byte(basePkg.Config), "Approved")
	if err != nil {
		t.Fatalf("RelayFingerprint: %v", err)
	}
	settings, err := json.Marshal(map[string]any{
		"mode":      "off",
		"threshold": 3,
		"regionalDNS": regionaldns.Profile{
			Domains:          "voice.example",
			ResolverIP:       "192.0.2.31",
			TLSName:          "dns.example",
			Relay:            "Approved",
			RelayFingerprint: pin,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	preflightPkgJSON, err := GenerateProfileJSON(bundle, string(settings))
	if err != nil {
		t.Fatalf("GenerateProfileJSON with regionalDNS preflight: %v", err)
	}
	if !strings.Contains(preflightPkgJSON, "rs-proxy") || !strings.Contains(preflightPkgJSON, "rs-reject") {
		t.Fatalf("expected rs-proxy and rs-reject anchors in mobile config")
	}

	// Conflicting preflight resolver in conf must still be rejected.
	conflictBundle := `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ndns-server = https://voice.example/dns-query\n[Rule]\nFINAL,DIRECT\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`
	if _, err := GenerateProfileJSON(conflictBundle, string(settings)); err == nil {
		t.Fatal("expected preflight error when conf resolver overlaps protected regional DNS host")
	}
}

func BenchmarkGenerateProfileWithFetcherJSON(b *testing.B) {
	var confLines strings.Builder
	confLines.WriteString("[General]\ndns-server = 192.0.2.53\n[Rule]\n")
	for i := 0; i < 200; i++ {
		confLines.WriteString("DOMAIN-SUFFIX,d")
		confLines.WriteString(string(rune('a' + i%26)))
		confLines.WriteString(string(rune('a' + (i/26)%26)))
		confLines.WriteString(".example,PROXY\n")
	}
	confLines.WriteString("DOMAIN,direct.example,DIRECT\nDOMAIN,ads.example,REJECT\nFINAL,DIRECT\n")
	var nodesLines strings.Builder
	for i := 0; i < 20; i++ {
		nodesLines.WriteString("trojan://fixture@192.0.2.")
		nodesLines.WriteString(string(rune('1' + i%9)))
		nodesLines.WriteString(":443?sni=relay.example#Node")
		nodesLines.WriteString(string(rune('A' + i)))
		nodesLines.WriteString("\n")
	}
	bundleBytes, err := json.Marshal(map[string]any{
		"version":   1,
		"main_conf": "main.conf",
		"files": map[string]string{
			"main.conf": confLines.String(),
			"nodes.txt": nodesLines.String(),
		},
	})
	if err != nil {
		b.Fatal(err)
	}
	bundle := string(bundleBytes)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := GenerateProfileJSON(bundle, `{"mode":"auto","threshold":3}`); err != nil {
			b.Fatal(err)
		}
	}
}

func TestGenerateProfileIgnoresUnreachableDraftConfIncludes(t *testing.T) {
	bundle := `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ndns-server = 192.0.2.53\ninclude = nested/site.conf\n[Rule]\nFINAL,DIRECT\n",
    "nested/site.conf": "[Rule]\nDOMAIN,reachable.example,PROXY\n",
    "draft.conf": "[General]\ninclude = missing-draft-child.conf\n[Rule]\nFINAL,PROXY\n",
    "notes.conf": "# scratch draft without sections\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`
	if err := ValidateProfileSourcesJSON(bundle); err != nil {
		t.Fatalf("ValidateProfileSourcesJSON rejected bundle with unreachable draft conf: %v", err)
	}
	encoded, err := GenerateProfileJSON(bundle, `{"mode":"off","threshold":3}`)
	if err != nil {
		t.Fatalf("GenerateProfileJSON failed with unreachable draft conf: %v", err)
	}
	var pkg struct {
		Files            map[string][]byte `json:"files"`
		SourceBundleJSON string            `json:"sourceBundleJSON"`
	}
	if err := json.Unmarshal([]byte(encoded), &pkg); err != nil {
		t.Fatalf("unmarshal generated package: %v", err)
	}
	if pkg.SourceBundleJSON != bundle {
		t.Fatalf("expected original sourceBundleJSON to be preserved for sync baselines")
	}
	ruleSet, err := srs.Read(bytes.NewReader(pkg.Files["rules/proxy.srs"]), true)
	if err != nil {
		t.Fatalf("read proxy.srs: %v", err)
	}
	foundReachable := false
	for _, rule := range ruleSet.Options.Rules {
		for _, domain := range rule.DefaultOptions.Domain {
			if domain == "reachable.example" {
				foundReachable = true
			}
		}
	}
	if !foundReachable {
		t.Fatalf("expected reachable.example from nested/site.conf in compiled proxy.srs: %+v", ruleSet.Options.Rules)
	}
}

func TestValidateProfileSourcesRejectsBrokenSelectedIncludeGraph(t *testing.T) {
	cases := []struct {
		name    string
		bundle  string
		wantSub string
	}{
		{
			name: "missing direct include",
			bundle: `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ninclude = absent.conf\n[Rule]\nFINAL,DIRECT\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`,
			wantSub: "missing or invalid local conf include",
		},
		{
			name: "missing transitive include",
			bundle: `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ninclude = nested/site.conf\n[Rule]\nFINAL,DIRECT\n",
    "nested/site.conf": "[General]\ninclude = missing.conf\n[Rule]\nDOMAIN,a.example,PROXY\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`,
			wantSub: "missing or invalid local conf include",
		},
		{
			name: "non-conf local include",
			bundle: `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ninclude = extra.list\n[Rule]\nFINAL,DIRECT\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`,
			wantSub: "missing or invalid local conf include",
		},
		{
			name: "include cycle",
			bundle: `{
  "version": 1,
  "main_conf": "a.conf",
  "files": {
    "a.conf": "[General]\ninclude = b.conf\n[Rule]\nFINAL,DIRECT\n",
    "b.conf": "[General]\ninclude = a.conf\n[Rule]\nDOMAIN,a.example,PROXY\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`,
			wantSub: "cycle",
		},
		{
			name: "unsafe unselected filename",
			bundle: `{
  "version": 1,
  "main_conf": "main.conf",
  "files": {
    "main.conf": "[General]\ndns-server = 192.0.2.53\n[Rule]\nFINAL,DIRECT\n",
    "../escape.conf": "[Rule]\nFINAL,DIRECT\n",
    "nodes.txt": "trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"
  }
}`,
			wantSub: "invalid source snapshot path",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := ValidateProfileSourcesJSON(tc.bundle)
			if err == nil || !strings.Contains(strings.ToLower(err.Error()), tc.wantSub) {
				t.Fatalf("ValidateProfileSourcesJSON() error = %v, want substring %q", err, tc.wantSub)
			}
		})
	}
}

func TestLocalRuleIncludesSkipsCaseInsensitiveRemoteURL(t *testing.T) {
	refs, err := icloud.LocalRuleIncludes([]byte("[General]\ninclude = HTTPS://rules.example/remote.conf, sub/local.conf\n[Rule]\nFINAL,DIRECT\n"))
	if err != nil {
		t.Fatalf("LocalRuleIncludes failed on uppercase HTTPS URL: %v", err)
	}
	if len(refs) != 1 || refs[0] != "sub/local.conf" {
		t.Fatalf("LocalRuleIncludes() = %v, want [sub/local.conf]", refs)
	}
}
