//go:build darwin || linux

package desktop

import (
	"encoding/json"
	"path/filepath"
	"testing"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/svc"
)

func TestParseRecoveryInfoFlagsStaleSupervisorAndMissingTailscaleCapability(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "sakamoto.yaml")

	oldCaps := []string{
		"native-dns-v1",
		"configuration-repair-v1",
		svc.ChainExitCapability,
		svc.RegionalDNSCapability,
	}
	currentCaps := append(append([]string{}, oldCaps...), "tailscale-optimize-v1")

	cases := []struct {
		name              string
		version           string
		caps              []string
		tailscaleOptimize bool
		wantSupported     bool
	}{
		{
			name:              "0.2.28_supervisor_requires_upgrade_with_tailscale",
			version:           "0.2.28",
			caps:              oldCaps,
			tailscaleOptimize: true,
			wantSupported:     false,
		},
		{
			name:              "0.2.28_supervisor_requires_upgrade_even_without_tailscale",
			version:           "0.2.28",
			caps:              currentCaps,
			tailscaleOptimize: false,
			wantSupported:     false,
		},
		{
			name:              "missing_tailscale_capability_requires_upgrade_when_enabled",
			version:           "",
			caps:              oldCaps,
			tailscaleOptimize: true,
			wantSupported:     false,
		},
		{
			name:              "missing_tailscale_capability_allowed_when_tailscale_disabled_and_unversioned",
			version:           "",
			caps:              oldCaps,
			tailscaleOptimize: false,
			wantSupported:     true,
		},
		{
			name:              "current_supervisor_supported_with_tailscale_enabled",
			version:           svc.GeneratorVersion,
			caps:              currentCaps,
			tailscaleOptimize: true,
			wantSupported:     true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := config.Default()
			cfg.ChainEnabled = false
			cfg.TailscaleOptimize = tc.tailscaleOptimize

			payload := map[string]any{
				"capabilities":  tc.caps,
				"known_working": map[string]any{"receipt_present": true},
			}
			if tc.version != "" {
				payload["version"] = tc.version
			}
			raw, err := json.Marshal(payload)
			if err != nil {
				t.Fatal(err)
			}
			known, supported, fallback := parseRecoveryInfoReply(string(raw), path, cfg, nil)
			if !known || !fallback {
				t.Fatalf("known=%v fallback=%v, want true/true", known, fallback)
			}
			if supported != tc.wantSupported {
				t.Fatalf("supported = %v, want %v", supported, tc.wantSupported)
			}
		})
	}
}
