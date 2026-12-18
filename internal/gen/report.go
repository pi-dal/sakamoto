package gen

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/pi-dal/sakamoto/internal/config"
	"gopkg.in/yaml.v3"
)

// reporter routes generation diagnostics to a per-run writer without global
// locking across concurrent runs, while remaining safe for parallel fetches
// within a single run.
type reporter struct {
	mu sync.Mutex
	w  io.Writer
}

func newReporter(w io.Writer) *reporter {
	if w == nil {
		w = io.Discard
	}
	return &reporter{w: w}
}

func (r *reporter) printf(format string, args ...any) {
	if r == nil || r.w == nil || r.w == io.Discard {
		return
	}
	r.mu.Lock()
	_, _ = fmt.Fprintf(r.w, format, args...)
	r.mu.Unlock()
}

// writeTemplate leaves an existing user-managed sidecar untouched.
func writeTemplate(out string, cfg *config.Config, mainMembers []string, rep *reporter) ([]string, error) {
	var chain []string
	for _, t := range []string{"RealityAuto", "OthersAuto"} {
		for _, m := range mainMembers {
			if m == t {
				chain = append(chain, t)
			}
		}
	}
	sidecarPath := filepath.Join(out, "sakamoto.yaml")
	if _, err := os.Stat(sidecarPath); os.IsNotExist(err) {
		yamlText := fmt.Sprintf("api:\n  url: http://127.0.0.1:9090\n  secret: %s\n", cfg.API.Secret) +
			"check_interval: 30s\nrecover_after: 2\ntest_settle: 5s\nfallback_enabled: true\n"
		if len(chain) > 1 {
			yamlText += "fallbacks:\n  MainProxy: [" + strings.Join(chain, ", ") + "]\n"
		}
		if len(cfg.AutomaticGroupExclusions) > 0 {
			exclusions, err := yaml.Marshal(struct {
				Groups map[string][]string `yaml:"automatic_group_exclusions"`
			}{cfg.AutomaticGroupExclusions})
			if err != nil {
				return nil, fmt.Errorf("write automatic group settings: %w", err)
			}
			yamlText += string(exclusions)
		}
		yamlText += "# Add subscriptions in Config; put manual share links in nodes.txt.\nsubscriptions: []\n"
		if err := os.WriteFile(sidecarPath, []byte(yamlText), 0600); err != nil {
			return nil, fmt.Errorf("write template: %w", err)
		}
		rep.printf("→ %s (template)\n", sidecarPath)
	}
	return chain, nil
}

// reportGeneration lists unsupported source features without claiming parity.
func reportGeneration(p *parsedConf, cfgPath, finalTag, exitTag string, chain []string, rep *reporter) {
	if len(p.rewrites) > 0 {
		rep.printf("  ⚠ [URL Rewrite] %d entries omitted\n", len(p.rewrites))
	}
	if len(p.mitm) > 0 {
		rep.printf("  ⚠ [MITM] %d entries omitted\n", len(p.mitm))
	}
	if len(p.proxies) > 0 {
		rep.printf("  · [Proxy] %d entries omitted (nodes come from nodes.txt/subscriptions)\n", len(p.proxies))
	}
	if len(p.pgroups) > 0 {
		rep.printf("  · [Proxy Group] %d entries replaced by RealityAuto/OthersAuto/ManualPick/MainProxy\n", len(p.pgroups))
	}
	if len(p.scripts) > 0 {
		rep.printf("  ⚠ [Script]/[Host] %d entries omitted (no compatible script/host rewrite engine)\n", len(p.scripts))
	}
	// Report every unmapped [General] option for auditability.
	handled := map[string]bool{"ipv6": true, "prefer-ipv6": true, "bypass-system": true,
		"bypass-tun": true, "skip-proxy": true, "dns-server": true,
		"fallback-dns-server": true, "private-ip-answer": true, "dns-direct-system": true,
		"dns-direct-fallback-proxy": true, "icmp-auto-reply": true,
		"always-reject-url-rewrite": true, "hijack-dns": true,
		"tun-included-routes": true, "tun-excluded-routes": true,
		"always-real-ip": true}
	for k := range p.general {
		if !handled[k] {
			rep.printf("  ? [General] unmapped option omitted\n")
		}
	}
	rep.printf("→ %s  final route=%s, chain exit=%s (detour to MainProxy)\n", cfgPath, finalTag, exitTag)
	rep.printf("   fallback chain: %v\n", chain)
}
