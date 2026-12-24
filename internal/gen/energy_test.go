package gen

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/pi-dal/sakamoto/internal/config"
)

func TestGeneratedURLTestGroupsBoundIdleTimeout(t *testing.T) {
	dir := t.TempDir()
	nodesPath := filepath.Join(dir, "nodes.txt")
	links := "vless://11111111-1111-1111-1111-111111111111@198.51.100.10:443?security=reality&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA#Reality-1\n" +
		"ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ@198.51.100.11:8388#SS-1\n"
	if err := os.WriteFile(nodesPath, []byte(links), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := config.Default()
	cfg.ChainEnabled = false
	cfg.URLTest.Interval = "10m"
	outbounds, _, _, _, err := buildOutbounds(Options{NodesFile: nodesPath}, cfg, nil, tailscaleInfo{}, newReporter(nil))
	if err != nil {
		t.Fatal(err)
	}

	found := 0
	for _, ob := range outbounds {
		if ob["type"] != "urltest" {
			continue
		}
		found++
		if got := ob["idle_timeout"]; got != "10m" {
			t.Fatalf("group %v idle_timeout = %v; want 10m (not sing-box's 30m default)", ob["tag"], got)
		}
	}
	if found != 2 {
		t.Fatalf("found %d urltest groups; want 2", found)
	}

	// Custom interval longer than 10m must keep idle_timeout >= interval so sing-box check succeeds.
	cfg.URLTest.Interval = "20m"
	outboundsLong, _, _, _, err := buildOutbounds(Options{NodesFile: nodesPath}, cfg, nil, tailscaleInfo{}, newReporter(nil))
	if err != nil {
		t.Fatal(err)
	}
	for _, ob := range outboundsLong {
		if ob["type"] == "urltest" && ob["idle_timeout"] != "20m" {
			t.Fatalf("20m interval group %v idle_timeout = %v; want 20m", ob["tag"], ob["idle_timeout"])
		}
	}
}
