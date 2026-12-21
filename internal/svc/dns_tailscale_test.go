package svc

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/gen"
)

func TestDNSPlanAcceptsTailscaleBoundInterfaceAndRejectsUDPDetour(t *testing.T) {
	dir := t.TempDir()
	conf := filepath.Join(dir, "rules.conf")
	nodes := filepath.Join(dir, "nodes.txt")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=192.168.1.1,https://dns.google/dns-query\n[Rule]\nFINAL,DIRECT\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(nodes, []byte("trojan://fixture@192.0.2.30:443?sni=relay.example#Approved\n"), 0600); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.ConfPath = conf
	cfg.NodesFile = nodes
	cfg.ChainEnabled = false
	cfg.DNSGuard.Enabled = true
	cfg.TailscaleOptimize = true
	if err := cfg.Save(filepath.Join(dir, "sakamoto.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := gen.Run(gen.Options{ConfPath: conf, NodesFile: nodes, Cfg: cfg, OutDir: dir, Quiet: true}); err != nil {
		t.Fatalf("gen.Run: %v", err)
	}
	cfgPath := filepath.Join(dir, "config.json")
	raw, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatal(err)
	}

	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	dnsMap := doc["dns"].(map[string]any)
	servers := dnsMap["servers"].([]any)
	var tsServer map[string]any
	for _, item := range servers {
		m := item.(map[string]any)
		if m["tag"] == "ts-dns" {
			tsServer = m
			break
		}
	}
	if tsServer == nil {
		// Host without Tailscale installed: still exercise dnsPlanFor with a
		// synthetic bound ts-dns server and rule matching gen's output shape.
		tsServer = map[string]any{
			"tag":            "ts-dns",
			"type":           "udp",
			"server":         "100.100.100.100",
			"bind_interface": "utun9",
		}
		dnsMap["servers"] = append(servers, tsServer)
		rules := dnsMap["rules"].([]any)
		dnsMap["rules"] = append([]any{map[string]any{"domain_suffix": []string{"ts.net"}, "server": "ts-dns"}}, rules...)
		outbounds := doc["outbounds"].([]any)
		doc["outbounds"] = append(outbounds, map[string]any{
			"type":            "direct",
			"tag":             "direct-tailscale",
			"bind_interface":  "utun9",
			"domain_resolver": "ts-dns",
		})
		patched, err := json.MarshalIndent(doc, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(cfgPath, patched, 0600); err != nil {
			t.Fatal(err)
		}
	} else if tsServer["bind_interface"] == nil || tsServer["bind_interface"] == "" {
		t.Fatalf("expected generated ts-dns to bind active Tailscale interface, got %v", tsServer)
	}

	// Config with bind_interface on ts-dns (and no detour) must be accepted by dnsPlanFor.
	if _, enabled, err := dnsPlanFor(dir, cfgPath); err != nil || !enabled {
		t.Fatalf("dnsPlanFor rejected Tailscale DNSGuard config with bind_interface: enabled=%v err=%v", enabled, err)
	}

	// Mutating ts-dns to use detour instead of bind_interface must be rejected by dnsPlanFor.
	delete(tsServer, "bind_interface")
	tsServer["detour"] = "direct-tailscale"
	badRaw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	badPath := filepath.Join(dir, "bad-detour-config.json")
	if err := os.WriteFile(badPath, badRaw, 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := dnsPlanFor(dir, badPath); err == nil {
		t.Fatal("expected dnsPlanFor to reject ts-dns with UDP detour")
	}
}
