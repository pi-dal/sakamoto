package mobilecore

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

func mustJSON(t *testing.T, raw string) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		t.Fatalf("invalid JSON %q: %v", raw, err)
	}
	return out
}

func chainTestBaseConfig() string {
	return `{
  "log": {"level": "warn"},
  "outbounds": [
    {"type": "selector", "tag": "MainProxy", "outbounds": ["Entries", "ExitOnly"], "default": "ExitOnly"},
    {"type": "urltest", "tag": "Entries", "outbounds": ["Entry", "Landing"]},
    {"type": "selector", "tag": "ExitOnly", "outbounds": ["Landing"]},
    {"type": "vless", "tag": "Entry", "server": "192.0.2.1", "server_port": 18001, "uuid": "00000000-0000-4000-8000-000000000001"},
    {"type": "vless", "tag": "Landing", "server": "192.0.2.2", "server_port": 18002, "uuid": "00000000-0000-4000-8000-000000000001"},
    {"type": "vmess", "tag": "Other", "server": "198.51.100.1", "server_port": 18003, "uuid": "00000000-0000-4000-8000-000000000001", "security": "auto"},
    {"type": "direct", "tag": "direct"},
    {"type": "block", "tag": "block"},
    {"type": "dns", "tag": "dns-out"}
  ],
  "route": {
    "final": "MainProxy",
    "rules": [
      {"clash_mode": "Global", "action": "route", "outbound": "MainProxy"},
      {"rule_set": ["rs-proxy"], "action": "route", "outbound": "MainProxy"},
      {"type": "logical", "mode": "or", "rules": [{"domain": ["example.com"]}], "outbound": "MainProxy", "action": "route"},
      {"domain": ["direct.example"], "outbound": "direct", "action": "route"}
    ]
  },
  "dns": {
    "servers": [
      {"type": "https", "tag": "remote", "server": "dns.example", "detour": "MainProxy"},
      {"type": "udp", "tag": "local", "server": "127.0.0.1", "detour": "direct"}
    ]
  }
}`
}

func TestImportedProxyChainJSON(t *testing.T) {
	t.Run("no chain returns empty string", func(t *testing.T) {
		got, err := ImportedProxyChainJSON(chainTestBaseConfig())
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got != "" {
			t.Fatalf("expected empty string, got %q", got)
		}
	})

	t.Run("detects chain via rs-proxy rule", func(t *testing.T) {
		cfg := `{
			"outbounds": [
				{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},
				{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443},
				{"type":"trojan","tag":"Exit","server":"198.51.100.1","server_port":443,"detour":"MainProxy"}
			],
			"route": {
				"final": "direct",
				"rules": [
					{"rule_set": ["rs-proxy"], "outbound": "Exit"}
				]
			}
		}`
		got, err := ImportedProxyChainJSON(cfg)
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got != `{"enabled":true,"upstream":"MainProxy","exit":"Exit"}` {
			t.Fatalf("unexpected chain JSON: %s", got)
		}
	})

	t.Run("detects chain via case-insensitive global clash_mode or route.final", func(t *testing.T) {
		for _, route := range []string{
			`{"final":"direct","rules":[{"clash_mode":"global","outbound":"Exit"}]}`,
			`{"final":"Exit","rules":[{"rule_set":["rs-proxy"],"action":"sniff"},{"domain":["example.com"],"outbound":"direct"}]}`,
			`{"final":"Exit","rules":[{"domain":["example.com"],"outbound":"direct"}]}`,
		} {
			cfg := `{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080,"detour":"MainProxy"}],"route":` + route + `}`
			got, err := ImportedProxyChainJSON(cfg)
			if err != nil {
				t.Fatalf("unexpected error for %s: %v", route, err)
			}
			parsed := mustJSON(t, got)
			if parsed["enabled"] != true || parsed["upstream"] != "MainProxy" || parsed["exit"] != "Exit" {
				t.Fatalf("unexpected parsed chain for %s: %v", route, parsed)
			}
		}
	})

	t.Run("non-chainable target or missing detour returns empty", func(t *testing.T) {
		cfg := `{
			"outbounds": [
				{"type":"selector","tag":"MainProxy","outbounds":["Entry"],"detour":"Other"},
				{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443,"detour":""}
			],
			"route": {"final":"MainProxy"}
		}`
		got, err := ImportedProxyChainJSON(cfg)
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got != "" {
			t.Fatalf("expected empty string, got %q", got)
		}
	})

	t.Run("invalid json returns error", func(t *testing.T) {
		if _, err := ImportedProxyChainJSON("{invalid"); err == nil {
			t.Fatal("expected error for invalid JSON")
		}
	})
}

func TestApplyAndUnchainProxyChainJSON(t *testing.T) {
	applied, err := ApplyProxyChainJSON(chainTestBaseConfig(), "MainProxy", "Landing")
	if err != nil {
		t.Fatalf("ApplyProxyChainJSON failed: %v", err)
	}

	root := mustJSON(t, applied)
	outbounds := root["outbounds"].([]any)
	foundLanding := false
	for _, raw := range outbounds {
		row := raw.(map[string]any)
		tag := row["tag"].(string)
		if tag == "ExitOnly" {
			t.Fatal("empty group ExitOnly should have been pruned")
		}
		if members, ok := row["outbounds"].([]any); ok {
			for _, m := range members {
				if m == "Landing" {
					t.Fatalf("exit Landing should be removed from group %s", tag)
				}
			}
		}
		if tag == "MainProxy" && row["default"] != "Entries" {
			t.Fatalf("expected MainProxy default repaired to Entries, got %v", row["default"])
		}
		if tag == "Landing" {
			foundLanding = true
			if row["detour"] != "MainProxy" {
				t.Fatalf("expected Landing detour=MainProxy, got %v", row["detour"])
			}
		}
	}
	if !foundLanding {
		t.Fatal("Landing outbound missing after apply")
	}

	route := root["route"].(map[string]any)
	if route["final"] != "Landing" {
		t.Fatalf("expected route.final=Landing, got %v", route["final"])
	}
	rules := route["rules"].([]any)
	if rules[0].(map[string]any)["outbound"] != "Landing" {
		t.Fatalf("expected Global rule rewritten to Landing, got %v", rules[0])
	}
	if rules[1].(map[string]any)["outbound"] != "Landing" {
		t.Fatalf("expected rs-proxy rule rewritten to Landing, got %v", rules[1])
	}
	if rules[2].(map[string]any)["outbound"] != "Landing" {
		t.Fatalf("expected logical rule rewritten to Landing, got %v", rules[2])
	}
	if rules[3].(map[string]any)["outbound"] != "direct" {
		t.Fatalf("expected direct rule untouched, got %v", rules[3])
	}

	dnsServers := root["dns"].(map[string]any)["servers"].([]any)
	if dnsServers[0].(map[string]any)["detour"] != "Landing" {
		t.Fatalf("expected remote DNS detour rewritten to Landing, got %v", dnsServers[0])
	}
	if dnsServers[1].(map[string]any)["detour"] != "direct" {
		t.Fatalf("expected local DNS detour untouched, got %v", dnsServers[1])
	}

	imported, err := ImportedProxyChainJSON(applied)
	if err != nil {
		t.Fatalf("ImportedProxyChainJSON failed: %v", err)
	}
	if imported != `{"enabled":true,"upstream":"MainProxy","exit":"Landing"}` {
		t.Fatalf("expected round-tripped imported chain, got %s", imported)
	}

	unchained, err := UnchainConfigJSON(applied)
	if err != nil {
		t.Fatalf("UnchainConfigJSON failed: %v", err)
	}
	unchainedImported, err := ImportedProxyChainJSON(unchained)
	if err != nil {
		t.Fatalf("ImportedProxyChainJSON after unchain failed: %v", err)
	}
	if unchainedImported != "" {
		t.Fatalf("expected no chain after unchain, got %s", unchainedImported)
	}
	unchainedRoot := mustJSON(t, unchained)
	for _, raw := range unchainedRoot["outbounds"].([]any) {
		row := raw.(map[string]any)
		if row["tag"] == "Landing" {
			if _, hasDetour := row["detour"]; hasDetour {
				t.Fatal("Landing detour should be removed by unchain")
			}
		}
	}
	uRoute := unchainedRoot["route"].(map[string]any)
	if uRoute["final"] != "MainProxy" {
		t.Fatalf("expected unchained route.final=MainProxy, got %v", uRoute["final"])
	}
	uDNS := unchainedRoot["dns"].(map[string]any)["servers"].([]any)
	if uDNS[0].(map[string]any)["detour"] != "MainProxy" {
		t.Fatalf("expected unchained DNS detour=MainProxy, got %v", uDNS[0])
	}
}

func TestApplyProxyChainJSON_CustomUpstreamAndNestedRules(t *testing.T) {
	cfg := `{
		"outbounds": [
			{"type":"selector","tag":"MainProxy","outbounds":["Entries"]},
			{"type":"urltest","tag":"Entries","outbounds":["Entry","Exit"]},
			{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443},
			{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080},
			{"type":"direct","tag":"direct"}
		],
		"route": {
			"final": "Entries",
			"rules": [
				{"type":"logical","mode":"and","rules":[{"type":"logical","mode":"or","rules":[{"domain":["a.example"]}],"outbound":"Entries"}],"outbound":"MainProxy"}
			]
		},
		"dns": {"servers": [{"type":"https","tag":"remote","server":"dns.example","detour":"Entries"}]}
	}`
	applied, err := ApplyProxyChainJSON(cfg, "Entries", "Exit")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	root := mustJSON(t, applied)
	route := root["route"].(map[string]any)
	if route["final"] != "Exit" {
		t.Fatalf("expected route.final=Exit, got %v", route["final"])
	}
	outer := route["rules"].([]any)[0].(map[string]any)
	if outer["outbound"] != "Exit" {
		t.Fatalf("expected outer rule outbound=Exit, got %v", outer["outbound"])
	}
	nested := outer["rules"].([]any)[0].(map[string]any)
	if nested["outbound"] != "Exit" {
		t.Fatalf("expected nested rule outbound=Exit, got %v", nested["outbound"])
	}
}

func TestApplyProxyChainJSON_FailureModes(t *testing.T) {
	base := chainTestBaseConfig()
	cases := []struct {
		name     string
		cfg      string
		upstream string
		exit     string
	}{
		{"invalid json", "{bad", "MainProxy", "Landing"},
		{"missing exit", base, "MainProxy", "Missing"},
		{"non-chainable selector exit", base, "Entries", "ExitOnly"},
		{"non-chainable direct exit", base, "MainProxy", "direct"},
		{"non-chainable block exit", base, "MainProxy", "block"},
		{"non-chainable dns exit", base, "MainProxy", "dns-out"},
		{"upstream equals exit", base, "Landing", "Landing"},
		{"missing upstream", base, "Missing", "Landing"},
		{"direct upstream", base, "direct", "Landing"},
		{"block upstream", base, "block", "Landing"},
		{"dns upstream", base, "dns-out", "Landing"},
		{"upstream emptied by removing exit", base, "ExitOnly", "Landing"},
		{
			"cascading empty upstream",
			`{"outbounds":[{"type":"selector","tag":"Outer","outbounds":["Inner"]},{"type":"selector","tag":"Inner","outbounds":["Exit"]},{"type":"socks","tag":"Exit","server":"192.0.2.1","server_port":1080}]}`,
			"Outer",
			"Exit",
		},
		{
			"duplicate outbound tags",
			`{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443},{"type":"vless","tag":"Entry","server":"192.0.2.2","server_port":443},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}`,
			"MainProxy",
			"Exit",
		},
		{
			"routing cycle through detour",
			`{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443,"detour":"Exit"},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}`,
			"MainProxy",
			"Exit",
		},
		{
			"routing cycle between groups",
			`{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["GroupA"]},{"type":"selector","tag":"GroupA","outbounds":["GroupB"]},{"type":"selector","tag":"GroupB","outbounds":["GroupA"]},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}`,
			"MainProxy",
			"Exit",
		},
		{
			"missing dependency in group",
			`{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["MissingMember"]},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}]}`,
			"MainProxy",
			"Exit",
		},
		{
			"missing dependency in endpoint",
			`{"outbounds":[{"type":"selector","tag":"MainProxy","outbounds":["Entry"]},{"type":"vless","tag":"Entry","server":"192.0.2.1","server_port":443},{"type":"socks","tag":"Exit","server":"198.51.100.1","server_port":1080}],"endpoints":[{"type":"tailscale","tag":"ts-ep","detour":"MissingDetour"}]}`,
			"MainProxy",
			"Exit",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got, err := ApplyProxyChainJSON(tc.cfg, tc.upstream, tc.exit); err == nil {
				t.Fatalf("expected error for %s, got %s", tc.name, got)
			}
		})
	}
}

func TestUnchainConfigJSON_NoopAndInvalid(t *testing.T) {
	base := chainTestBaseConfig()
	got, err := UnchainConfigJSON(base)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != base {
		t.Fatalf("expected config unchanged when no chain exists")
	}
	if _, err := UnchainConfigJSON("{bad"); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
}

func TestInspectNodeLinkJSON(t *testing.T) {
	vmessJSON := `{"v":"2","ps":"Tokyo Node","add":"192.0.2.10","port":"8443","id":"00000000-0000-4000-8000-000000000001","aid":"0","net":"ws","tls":"tls"}`
	vmessLink := "vmess://" + base64.StdEncoding.EncodeToString([]byte(vmessJSON))

	vmessIntPort := `{"v":"2","ps":"","add":"192.0.2.11","port":2053,"id":"00000000-0000-4000-8000-000000000001"}`
	vmessIntLink := "vmess://" + base64.RawURLEncoding.EncodeToString([]byte(vmessIntPort))

	srAuth := base64.StdEncoding.EncodeToString([]byte("none:00000000-0000-4000-8000-000000000001@198.51.100.2:443"))
	srVless := "vless://" + srAuth + "?remarks=SR%20Node&security=tls"

	cases := []struct {
		name    string
		raw     string
		remark  string
		server  string
		port    int
		hasPort bool
	}{
		{"vmess json string port", vmessLink, "Tokyo Node", "192.0.2.10", 8443, true},
		{"vmess json int port and empty ps fallback", vmessIntLink, "192.0.2.11", "192.0.2.11", 2053, true},
		{"vless with fragment", "vless://00000000-0000-4000-8000-000000000001@a.example:443?security=reality#My%20VLESS", "My VLESS", "a.example", 443, true},
		{"shadowrocket base64 authority and remarks", srVless, "SR Node", "198.51.100.2", 443, true},
		{"socks5 default port 1080", "socks5://user:pass@b.example#SocksNode", "SocksNode", "b.example", 1080, true},
		{"hysteria2 mport range", "hy2://pass@192.0.2.1:443?mport=2000-3000#HopNode", "HopNode", "192.0.2.1", 0, false},
		{"ipv6 brackets stripped", "trojan://pass@[2001:db8::1]:8443#V6Node", "V6Node", "2001:db8::1", 8443, true},
		{"wireguard default port", "wireguard://privkey@203.0.113.1:51820?publickey=pub#WG", "WG", "203.0.113.1", 51820, true},
		{"host fallback when no fragment or remarks", "tuic://00000000-0000-4000-8000-000000000001:pass@node.example", "node.example", "node.example", 443, true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := InspectNodeLinkJSON(tc.raw)
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			m := mustJSON(t, got)
			if m["remark"] != tc.remark || m["server"] != tc.server || int(m["port"].(float64)) != tc.port || m["has_port"] != tc.hasPort {
				t.Fatalf("got %s, want remark=%q server=%q port=%d has_port=%v", got, tc.remark, tc.server, tc.port, tc.hasPort)
			}
		})
	}

	badLinks := []string{
		"",
		"not-a-link",
		"https://example.com/sub",
		"sub://example.com/sub",
		"vless://00000000-0000-4000-8000-000000000001@:443#missing-host",
		"vmess://not-valid-base64",
		"vmess://" + base64.StdEncoding.EncodeToString([]byte(`{"ps":"no-add"}`)),
	}
	for _, raw := range badLinks {
		if got, err := InspectNodeLinkJSON(raw); err == nil {
			t.Fatalf("expected error for %q, got %s", raw, got)
		}
	}
}

func TestUpdateNodeLink(t *testing.T) {
	t.Run("vmess json preserves extra fields and honors port<=0", func(t *testing.T) {
		orig := `{"add":"192.0.2.1","aid":"0","id":"00000000-0000-4000-8000-000000000001","net":"ws","port":"443","ps":"Old","tls":"tls"}`
		raw := "vmess://" + base64.StdEncoding.EncodeToString([]byte(orig))

		updated, err := UpdateNodeLink(raw, "  New Tokyo  ", " 198.51.100.5 ", 8443)
		if err != nil {
			t.Fatalf("UpdateNodeLink failed: %v", err)
		}
		inspected, err := InspectNodeLinkJSON(updated)
		if err != nil {
			t.Fatalf("InspectNodeLinkJSON failed: %v", err)
		}
		m := mustJSON(t, inspected)
		if m["remark"] != "New Tokyo" || m["server"] != "198.51.100.5" || int(m["port"].(float64)) != 8443 {
			t.Fatalf("unexpected inspected result: %s", inspected)
		}
		decodedBytes, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(updated, "vmess://"))
		if err != nil {
			t.Fatalf("expected standard base64 vmess payload: %v", err)
		}
		payload := mustJSON(t, string(decodedBytes))
		if payload["id"] != "00000000-0000-4000-8000-000000000001" || payload["net"] != "ws" || payload["port"] != "8443" {
			t.Fatalf("lost vmess fields or wrong port type: %v", payload)
		}

		keptPort, err := UpdateNodeLink(updated, "Renamed", "203.0.113.9", 0)
		if err != nil {
			t.Fatalf("UpdateNodeLink port=0 failed: %v", err)
		}
		inspected2 := mustJSON(t, func() string { s, _ := InspectNodeLinkJSON(keptPort); return s }())
		if int(inspected2["port"].(float64)) != 8443 || inspected2["server"] != "203.0.113.9" {
			t.Fatalf("expected existing port preserved when port<=0, got %v", inspected2)
		}
	})

	t.Run("url links preserve query/credentials and handle ipv6 and mport", func(t *testing.T) {
		raw := "vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?security=reality&pbk=ABC#Old"
		updated, err := UpdateNodeLink(raw, "V6 Node", "2001:db8::2", 2443)
		if err != nil {
			t.Fatalf("UpdateNodeLink failed: %v", err)
		}
		if !strings.Contains(updated, "@[2001:db8::2]:2443?") || !strings.Contains(updated, "pbk=ABC") {
			t.Fatalf("unexpected updated URL: %s", updated)
		}
		inspected, err := InspectNodeLinkJSON(updated)
		if err != nil {
			t.Fatalf("InspectNodeLinkJSON failed: %v", err)
		}
		m := mustJSON(t, inspected)
		if m["remark"] != "V6 Node" || m["server"] != "2001:db8::2" || int(m["port"].(float64)) != 2443 {
			t.Fatalf("unexpected inspected v6: %s", inspected)
		}

		hy2 := "hy2://secret@192.0.2.1:443?mport=1000-2000#OldHop"
		hy2Updated, err := UpdateNodeLink(hy2, "NewHop", "198.51.100.1", -1)
		if err != nil {
			t.Fatalf("UpdateNodeLink hy2 failed: %v", err)
		}
		hy2Info, err := InspectNodeLinkJSON(hy2Updated)
		if err != nil {
			t.Fatalf("InspectNodeLinkJSON hy2 failed: %v", err)
		}
		hm := mustJSON(t, hy2Info)
		if hm["remark"] != "NewHop" || hm["server"] != "198.51.100.1" || hm["has_port"] != false || int(hm["port"].(float64)) != 0 {
			t.Fatalf("expected mport preserved with has_port=false, got %s", hy2Info)
		}
	})

	t.Run("validation failures", func(t *testing.T) {
		raw := "trojan://pass@192.0.2.1:443#Node"
		badInputs := []struct {
			remark string
			server string
			port   int
		}{
			{"", "192.0.2.2", 443},
			{"   ", "192.0.2.2", 443},
			{"bad\nremark", "192.0.2.2", 443},
			{"bad\rremark", "192.0.2.2", 443},
			{"bad\x00remark", "192.0.2.2", 443},
			{"Good", "", 443},
			{"Good", "bad host", 443},
			{"Good", "https://192.0.2.2", 443},
			{"Good", "192.0.2.2/path", 443},
			{"Good", "192.0.2.2:443", 443},
			{"Good", "[2001:db8::1", 443},
			{"Good", "192.0.2.2", 65536},
		}
		for _, tc := range badInputs {
			if got, err := UpdateNodeLink(raw, tc.remark, tc.server, tc.port); err == nil {
				t.Fatalf("expected error for (%q, %q, %d), got %s", tc.remark, tc.server, tc.port, got)
			}
		}
	})

	t.Run("shadowrocket base64 authority and html chars", func(t *testing.T) {
		srAuth := base64.StdEncoding.EncodeToString([]byte("none:00000000-0000-4000-8000-000000000001@192.0.2.1:443"))
		raw := "vless://" + srAuth + "?remarks=Old&security=tls"
		updated, err := UpdateNodeLink(raw, "A & B", "198.51.100.3", 8443)
		if err != nil {
			t.Fatalf("UpdateNodeLink failed: %v", err)
		}
		if !strings.Contains(updated, "none:00000000-0000-4000-8000-000000000001@198.51.100.3:8443?remarks=Old&security=tls#") {
			t.Fatalf("unexpected updated SR link: %s", updated)
		}
		info := mustJSON(t, func() string { s, _ := InspectNodeLinkJSON(updated); return s }())
		if info["remark"] != "A & B" || info["server"] != "198.51.100.3" || int(info["port"].(float64)) != 8443 {
			t.Fatalf("unexpected inspected SR link: %v", info)
		}
	})
}

func TestApplyGroupSelectionJSON(t *testing.T) {
	cfg := chainTestBaseConfig()

	updated, err := ApplyGroupSelectionJSON(cfg, "MainProxy", "Entries")
	if err != nil {
		t.Fatalf("ApplyGroupSelectionJSON failed: %v", err)
	}
	root := mustJSON(t, updated)
	outbounds := root["outbounds"].([]any)
	if outbounds[0].(map[string]any)["default"] != "Entries" {
		t.Fatalf("expected MainProxy default=Entries, got %v", outbounds[0])
	}

	failures := []struct {
		name     string
		cfg      string
		group    string
		selected string
	}{
		{"invalid json", "{bad", "MainProxy", "Entries"},
		{"missing group", cfg, "Unknown", "Entries"},
		{"urltest group", cfg, "Entries", "Entry"},
		{"leaf outbound", cfg, "Entry", "Landing"},
		{"non-member selection", cfg, "MainProxy", "Other"},
		{"empty selection", cfg, "MainProxy", ""},
	}
	for _, tc := range failures {
		t.Run(tc.name, func(t *testing.T) {
			if got, err := ApplyGroupSelectionJSON(tc.cfg, tc.group, tc.selected); err == nil {
				t.Fatalf("expected error for %s, got %s", tc.name, got)
			}
		})
	}
}
