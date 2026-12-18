package experiment

import (
	"bytes"
	"encoding/json"
	"reflect"
	"testing"
)

func sampleGenConfigMap() map[string]any {
	return map[string]any{
		"log": map[string]any{"level": "info", "timestamp": true},
		"inbounds": []map[string]any{
			{"type": "direct", "tag": "protected-dns", "listen": "127.0.0.1", "listen_port": 53},
			{"type": "tun", "tag": "tun-in", "address": []string{"172.18.0.1/30"}},
		},
		"outbounds": []map[string]any{
			{"type": "selector", "tag": "MainProxy", "outbounds": []string{"ManualPick"}},
			{"type": "selector", "tag": "ManualPick", "outbounds": []string{"NodeA"}},
			{"type": "trojan", "tag": "NodeA", "server": "192.0.2.10", "server_port": 443, "password": "fixture"},
			{"type": "direct", "tag": "direct"},
		},
		"route": map[string]any{
			"rules": []map[string]any{
				{"inbound": []string{"protected-dns"}, "action": "hijack-dns"},
				{"action": "sniff"},
				{"protocol": "dns", "action": "hijack-dns"},
				{"rule_set": []string{"rs-reject"}, "action": "reject"},
				{"clash_mode": "Global", "action": "route", "outbound": "MainProxy"},
				{"domain": []string{"old.example", "alpha.example"}, "action": "route", "outbound": "MainProxy"},
				{"domain": []string{"keep.example"}, "action": "route", "outbound": "MainProxy"},
				{"rule_set": []string{"rs-proxy"}, "action": "route", "outbound": "MainProxy"},
			},
			"rule_set": []map[string]any{
				{"type": "inline", "tag": "rs-reject", "rules": []any{map[string]any{"domain_regex": []string{"a^"}}}},
				{"type": "inline", "tag": "rs-proxy", "rules": []any{map[string]any{"domain": []string{"explicit.example"}}}},
			},
			"final": "direct",
		},
	}
}

func cloneViaJSON(t *testing.T, m map[string]any) ([]byte, map[string]any) {
	t.Helper()
	raw, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatal(err)
	}
	return raw, out
}

func TestProxyOutboundMapMatchesJSON(t *testing.T) {
	inMem := sampleGenConfigMap()
	raw, decoded := cloneViaJSON(t, inMem)

	want, err := ProxyOutbound(raw)
	if err != nil {
		t.Fatalf("ProxyOutbound: %v", err)
	}
	if got, err := ProxyOutboundMap(inMem); err != nil || got != want {
		t.Fatalf("ProxyOutboundMap(inMem) = %q, %v; want %q", got, err, want)
	}
	if got, err := ProxyOutboundMap(decoded); err != nil || got != want {
		t.Fatalf("ProxyOutboundMap(decoded) = %q, %v; want %q", got, err, want)
	}

	if _, err := ProxyOutboundMap(map[string]any{}); err == nil {
		t.Fatal("expected error for missing route")
	}
	if _, err := ProxyOutboundMap(map[string]any{"route": map[string]any{"rules": []map[string]any{{"rule_set": []string{"rs-proxy"}}}}}); err == nil {
		t.Fatal("expected error for empty outbound")
	}
}

func TestPrepareProbeMapEquivalenceAndInvariants(t *testing.T) {
	for _, withHijackDNS := range []bool{true, false} {
		inMem := sampleGenConfigMap()
		if !withHijackDNS {
			route := inMem["route"].(map[string]any)
			rules := route["rules"].([]map[string]any)
			route["rules"] = rules[1:]
		}
		raw, _ := cloneViaJSON(t, inMem)

		wantBytes, err := PrepareProbe(raw)
		if err != nil {
			t.Fatalf("PrepareProbe: %v", err)
		}
		if err := PrepareProbeMap(inMem); err != nil {
			t.Fatalf("PrepareProbeMap: %v", err)
		}
		gotBytes, err := json.MarshalIndent(inMem, "", "  ")
		if err != nil {
			t.Fatalf("MarshalIndent: %v", err)
		}
		if !ProbeReady(gotBytes) {
			t.Fatalf("ProbeReady returned false on PrepareProbeMap output (hijackDNS=%v)", withHijackDNS)
		}

		// Normalize random ports and passwords to verify exact structural parity.
		var wantMap, gotMap map[string]any
		if err := json.Unmarshal(wantBytes, &wantMap); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(gotBytes, &gotMap); err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(wantMap["route"], gotMap["route"]) {
			t.Fatalf("route mismatch (hijackDNS=%v):\nwant: %#v\ngot:  %#v", withHijackDNS, wantMap["route"], gotMap["route"])
		}
		wantIn := wantMap["inbounds"].([]any)
		gotIn := gotMap["inbounds"].([]any)
		if len(wantIn) != len(gotIn) {
			t.Fatalf("inbound count mismatch: want %d got %d", len(wantIn), len(gotIn))
		}
		for i := range wantIn {
			wi := wantIn[i].(map[string]any)
			gi := gotIn[i].(map[string]any)
			if wi["tag"] != gi["tag"] || wi["type"] != gi["type"] || wi["listen"] != gi["listen"] {
				t.Fatalf("inbound[%d] mismatch: want %v got %v", i, wi, gi)
			}
		}

		// Idempotent re-run keeps existing listeners without duplication.
		beforeCount := len(inMem["inbounds"].([]any))
		if err := PrepareProbeMap(inMem); err != nil {
			t.Fatalf("second PrepareProbeMap failed: %v", err)
		}
		if len(inMem["inbounds"].([]any)) != beforeCount {
			t.Fatalf("second PrepareProbeMap duplicated listeners")
		}
	}

	// Reserved tag collision must fail.
	bad := sampleGenConfigMap()
	bad["inbounds"] = append(bad["inbounds"].([]map[string]any), map[string]any{"type": "direct", "tag": directProbeTag})
	if err := PrepareProbeMap(bad); err == nil {
		t.Fatal("expected error on reserved listener collision")
	}
	if err := PrepareProbeMap(map[string]any{}); err == nil {
		t.Fatal("expected error on missing route")
	}
}

func TestPrepareLiveRulesMapByteForByteEquivalence(t *testing.T) {
	dir := t.TempDir()
	committed := []string{"alpha.example", "old.example"}

	inMem := sampleGenConfigMap()
	raw, _ := cloneViaJSON(t, inMem)

	wantBytes, err := PrepareLiveRules(raw, dir, committed)
	if err != nil {
		t.Fatalf("PrepareLiveRules: %v", err)
	}
	if err := PrepareLiveRulesMap(inMem, dir, committed); err != nil {
		t.Fatalf("PrepareLiveRulesMap: %v", err)
	}
	gotBytes, err := json.MarshalIndent(inMem, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(gotBytes, wantBytes) {
		t.Fatalf("PrepareLiveRulesMap output differs from PrepareLiveRules:\nwant:\n%s\ngot:\n%s", wantBytes, gotBytes)
	}
	if !LiveRulesReady(gotBytes, dir) {
		t.Fatal("LiveRulesReady returned false")
	}

	// Duplicate reserved rule-set tag must fail.
	if err := PrepareLiveRulesMap(inMem, dir, committed); err == nil {
		t.Fatal("expected error when sakamoto-auto-proxy rule-set already exists")
	}

	// Missing rs-proxy rule must fail.
	noProxy := map[string]any{
		"route": map[string]any{
			"rules":    []map[string]any{{"action": "sniff"}},
			"rule_set": []map[string]any{},
		},
	}
	if err := PrepareLiveRulesMap(noProxy, dir, nil); err == nil {
		t.Fatal("expected error when rs-proxy rule is missing")
	}
}
