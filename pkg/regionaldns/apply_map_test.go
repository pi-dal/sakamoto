package regionaldns_test

import (
	"bytes"
	"encoding/json"
	"testing"

	"github.com/pi-dal/sakamoto/pkg/regionaldns"
)

func buildGenStyleCoreMap(t *testing.T, withDNSRules, withEndpoints bool) map[string]any {
	t.Helper()
	relay := map[string]any{
		"type":        "trojan",
		"tag":         "Approved",
		"server":      "192.0.2.10",
		"server_port": 443,
		"password":    "fixture",
		"tls":         map[string]any{"enabled": true, "server_name": "relay.example"},
	}
	aux := map[string]any{
		"type":        "hysteria2",
		"tag":         "Aux",
		"server":      "198.51.100.20",
		"server_port": 443,
		"password":    "fixture",
		"tls":         map[string]any{"enabled": true, "server_name": "aux.example"},
		"realm": map[string]any{
			"server_url":   "https://realm.example/api",
			"stun_servers": []string{"stun.example:3478"},
		},
	}
	urltest := map[string]any{
		"type":      "urltest",
		"tag":       "OthersAuto",
		"outbounds": []string{"Approved", "Aux"},
		"url":       "https://www.gstatic.com/generate_204",
	}
	dnsMap := map[string]any{
		"servers": []map[string]any{
			{"tag": "remote0", "type": "https", "server": "192.0.2.53", "detour": "Approved", "domain_resolver": "dns-bootstrap"},
			{"tag": "dns-bootstrap", "type": "https", "server": "192.0.2.54", "tls": map[string]any{"enabled": true, "server_name": "bootstrap.example"}},
			{"tag": "local0", "type": "udp", "server": "192.168.1.1"},
			{"tag": "ts-dns", "type": "udp", "server": "100.100.100.100"},
		},
		"final":    "remote0",
		"strategy": "ipv4_only",
	}
	if withDNSRules {
		dnsMap["rules"] = []map[string]any{
			{"preferred_by": "tailscale", "action": "route", "server": "ts-dns"},
			{"domain_suffix": []string{"local", "lan"}, "action": "route", "server": "local0"},
			{"clash_mode": "Rule", "rule_set": []string{"rs-direct-domains"}, "server": "local0"},
			{"action": "evaluate", "server": "remote0"},
			{"match_response": true, "ip_is_private": true, "action": "reject"},
		}
	}
	root := map[string]any{
		"inbounds": []map[string]any{
			{"type": "direct", "tag": "protected-dns", "listen": "127.0.0.1", "listen_port": 53},
			{"type": "tun", "tag": "tun-in"},
		},
		"outbounds": []map[string]any{
			urltest,
			relay,
			aux,
			{"type": "direct", "tag": "direct"},
		},
		"dns": dnsMap,
		"route": map[string]any{
			"rules": []map[string]any{
				{"inbound": []string{"protected-dns"}, "action": "hijack-dns"},
				{"action": "sniff"},
				{"rule_set": []string{"rs-proxy"}, "action": "route", "outbound": "Approved"},
			},
			"final": "direct",
		},
	}
	if withEndpoints {
		root["endpoints"] = []map[string]any{
			{
				"type": "wireguard",
				"tag":  "wg0",
				"peers": []map[string]any{
					{"address": "198.51.100.55"},
				},
			},
		}
	}
	return root
}

func TestApplyMapByteForByteEquivalence(t *testing.T) {
	base := buildGenStyleCoreMap(t, true, true)
	rawBase, err := json.Marshal(base)
	if err != nil {
		t.Fatal(err)
	}
	pin, err := regionaldns.RelayFingerprint(rawBase, "Approved")
	if err != nil {
		t.Fatalf("RelayFingerprint: %v", err)
	}
	profile := regionaldns.Profile{
		Domains:          "voice.example,media.example",
		ResolverIP:       "192.0.2.12",
		TLSName:          "dns.example",
		Relay:            "Approved",
		RelayFingerprint: pin,
	}
	private := []string{"local", "lan"}

	for _, tc := range []struct {
		name      string
		dnsRules  bool
		endpoints bool
		prof      regionaldns.Profile
	}{
		{"full_config", true, true, profile},
		{"no_dns_rules_no_endpoints", false, false, profile},
		{"empty_domains_noop", true, true, regionaldns.Profile{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			inMem := buildGenStyleCoreMap(t, tc.dnsRules, tc.endpoints)
			raw, err := json.MarshalIndent(inMem, "", "  ")
			if err != nil {
				t.Fatal(err)
			}
			wantBytes, err := regionaldns.Apply(raw, tc.prof, private)
			if err != nil {
				t.Fatalf("Apply: %v", err)
			}
			if err := regionaldns.ApplyMap(inMem, tc.prof, private); err != nil {
				t.Fatalf("ApplyMap: %v", err)
			}
			gotBytes, err := json.MarshalIndent(inMem, "", "  ")
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(gotBytes, wantBytes) {
				t.Fatalf("ApplyMap diverges from Apply:\nwant:\n%s\ngot:\n%s", wantBytes, gotBytes)
			}
			if err := regionaldns.Verify(gotBytes, tc.prof, private); err != nil {
				t.Fatalf("Verify failed on ApplyMap output: %v", err)
			}
		})
	}
}

func TestApplyMapRejectsFailureModes(t *testing.T) {
	base := buildGenStyleCoreMap(t, true, true)
	rawBase, _ := json.Marshal(base)
	pin, err := regionaldns.RelayFingerprint(rawBase, "Approved")
	if err != nil {
		t.Fatal(err)
	}
	valid := regionaldns.Profile{
		Domains:          "voice.example",
		ResolverIP:       "192.0.2.12",
		TLSName:          "dns.example",
		Relay:            "Approved",
		RelayFingerprint: pin,
	}

	cases := []struct {
		name   string
		mutate func(m map[string]any, p *regionaldns.Profile)
	}{
		{"private_domain", func(_ map[string]any, p *regionaldns.Profile) { p.Domains = "corp.local" }},
		{"non_literal_resolver", func(_ map[string]any, p *regionaldns.Profile) { p.ResolverIP = "dns.example" }},
		{"wireguard_overlap", func(m map[string]any, _ *regionaldns.Profile) {
			m["endpoints"] = []map[string]any{{"type": "wireguard", "peers": []map[string]any{{"address": "VOICE.example."}}}}
		}},
		{"realm_stun_overlap", func(m map[string]any, _ *regionaldns.Profile) {
			outs := m["outbounds"].([]map[string]any)
			outs[2]["realm"] = map[string]any{"server_url": "https://realm.example", "stun_servers": []string{"voice.example:3478"}}
		}},
		{"urltest_overlap", func(m map[string]any, _ *regionaldns.Profile) {
			outs := m["outbounds"].([]map[string]any)
			outs[0]["url"] = "https://voice.example/check"
		}},
		{"relay_fingerprint_mismatch", func(m map[string]any, _ *regionaldns.Profile) {
			outs := m["outbounds"].([]map[string]any)
			outs[1]["server_port"] = 8443
		}},
		{"dns_rule_domain_suffix_overlap", func(m map[string]any, _ *regionaldns.Profile) {
			dns := m["dns"].(map[string]any)
			dns["rules"] = append(dns["rules"].([]map[string]any), map[string]any{"domain_suffix": []string{"voice.example"}, "action": "route", "server": "local0"})
		}},
		{"dns_rule_custom_key", func(m map[string]any, _ *regionaldns.Profile) {
			dns := m["dns"].(map[string]any)
			dns["rules"] = append(dns["rules"].([]map[string]any), map[string]any{"query_type": "A", "action": "route", "server": "local0"})
		}},
		{"route_conflict_resolve", func(m map[string]any, _ *regionaldns.Profile) {
			route := m["route"].(map[string]any)
			route["rules"] = append(route["rules"].([]map[string]any), map[string]any{"action": "resolve"})
		}},
		{"route_conflict_override", func(m map[string]any, _ *regionaldns.Profile) {
			route := m["route"].(map[string]any)
			route["rules"] = append(route["rules"].([]map[string]any), map[string]any{"override_address": "192.0.2.9"})
		}},
		{"duplicate_regional_resolver", func(m map[string]any, _ *regionaldns.Profile) {
			dns := m["dns"].(map[string]any)
			dns["servers"] = append(dns["servers"].([]map[string]any), map[string]any{"tag": regionaldns.ResolverTag, "type": "https", "server": "192.0.2.99"})
		}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			m := buildGenStyleCoreMap(t, true, true)
			p := valid
			tc.mutate(m, &p)
			if err := regionaldns.ApplyMap(m, p, []string{"local", "lan"}); err == nil {
				t.Fatalf("expected error for %s, got nil", tc.name)
			}
		})
	}
}

func TestValidateOutboundsMapParity(t *testing.T) {
	base := buildGenStyleCoreMap(t, true, false)
	outbounds := base["outbounds"].([]map[string]any)
	rawOutbounds, err := json.Marshal(outbounds)
	if err != nil {
		t.Fatal(err)
	}
	pin, err := regionaldns.RelayFingerprint(func() []byte {
		b, _ := json.Marshal(base)
		return b
	}(), "Approved")
	if err != nil {
		t.Fatal(err)
	}
	p := regionaldns.Profile{
		Domains:          "voice.example",
		ResolverIP:       "192.0.2.12",
		TLSName:          "dns.example",
		Relay:            "Approved",
		RelayFingerprint: pin,
	}
	if err := p.ValidateOutbounds(rawOutbounds); err != nil {
		t.Fatalf("ValidateOutbounds: %v", err)
	}
	if err := p.ValidateOutboundsMap(outbounds); err != nil {
		t.Fatalf("ValidateOutboundsMap: %v", err)
	}

	p.RelayFingerprint = "0000"
	if err := p.ValidateOutboundsMap(outbounds); err == nil {
		t.Fatal("expected error for mismatched fingerprint")
	}
}

func BenchmarkApplyVsApplyMap(b *testing.B) {
	base := func() map[string]any {
		relay := map[string]any{
			"type": "trojan", "tag": "Approved", "server": "192.0.2.10", "server_port": 443, "password": "fixture",
			"tls": map[string]any{"enabled": true, "server_name": "relay.example"},
		}
		outs := []map[string]any{relay, {"type": "direct", "tag": "direct"}}
		for i := 0; i < 50; i++ {
			outs = append(outs, map[string]any{
				"type": "trojan", "tag": "Node", "server": "192.0.2.11", "server_port": 443, "password": "fixture",
				"tls": map[string]any{"enabled": true, "server_name": "node.example"},
			})
		}
		return map[string]any{
			"outbounds": outs,
			"dns": map[string]any{
				"servers": []map[string]any{
					{"tag": "remote0", "type": "https", "server": "192.0.2.53", "detour": "Approved"},
					{"tag": "local0", "type": "udp", "server": "192.168.1.1"},
				},
				"rules": []map[string]any{{"clash_mode": "Rule", "rule_set": []string{"rs-direct-domains"}, "server": "local0"}},
			},
			"route": map[string]any{
				"rules": []map[string]any{{"action": "sniff"}},
			},
		}
	}
	initMap := base()
	raw, _ := json.MarshalIndent(initMap, "", "  ")
	pin, err := regionaldns.RelayFingerprint(raw, "Approved")
	if err != nil {
		b.Fatal(err)
	}
	p := regionaldns.Profile{Domains: "voice.example", ResolverIP: "192.0.2.12", TLSName: "dns.example", Relay: "Approved", RelayFingerprint: pin}

	b.Run("ApplyBytes", func(b *testing.B) {
		b.ReportAllocs()
		for i := 0; i < b.N; i++ {
			if _, err := regionaldns.Apply(raw, p, nil); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("ApplyMap", func(b *testing.B) {
		b.ReportAllocs()
		for i := 0; i < b.N; i++ {
			b.StopTimer()
			m := base()
			b.StartTimer()
			if err := regionaldns.ApplyMap(m, p, nil); err != nil {
				b.Fatal(err)
			}
		}
	})
}
