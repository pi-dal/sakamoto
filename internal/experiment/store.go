package experiment

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/pi-dal/sakamoto/internal/recovery"
)

const FileName = "auto-proxy.json"

var hostname = regexp.MustCompile(`(?i)^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)

type State struct {
	Domains    []string `json:"domains"`
	staged     bool
	generation string
}

func Domain(name string) string {
	name = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(name), "."))
	if len(name) > 253 || !strings.Contains(name, ".") || !hostname.MatchString(name) || net.ParseIP(name) != nil || strings.HasSuffix(name, ".local") || strings.HasSuffix(name, ".ts.net") {
		return ""
	}
	return name
}
func Load(dir string) (State, error) {
	b, err := os.ReadFile(filepath.Join(dir, FileName))
	if os.IsNotExist(err) {
		return State{}, nil
	}
	if err != nil {
		return State{}, err
	}
	var state State
	if err := json.Unmarshal(b, &state); err != nil {
		return State{}, err
	}
	if len(state.Domains) > 1000 {
		return State{}, errors.New("auto proxy learned too many domains")
	}
	for _, d := range state.Domains {
		if Domain(d) != d {
			return State{}, fmt.Errorf("invalid auto-proxy domain: %q", d)
		}
	}
	return state, nil
}
func Save(dir string, state State) error {
	unlock, err := recovery.LockRules(dir)
	if err != nil {
		return err
	}
	defer unlock()
	return saveState(dir, state)
}
func saveState(dir string, state State) error {
	if len(state.Domains) > 1000 {
		return errors.New("auto proxy learned too many domains")
	}
	set := map[string]bool{}
	for _, d := range state.Domains {
		if Domain(d) != d {
			return fmt.Errorf("invalid auto-proxy domain: %q", d)
		}
		set[d] = true
	}
	state.Domains = state.Domains[:0]
	for d := range set {
		state.Domains = append(state.Domains, d)
	}
	sort.Strings(state.Domains)
	b, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, FileName), b)
}
func writeAtomic(path string, b []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".auto-proxy-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	if _, err = f.Write(b); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

// ProxyOutbound extracts the configured chain exit instead of guessing a tag.
func ProxyOutbound(raw []byte) (string, error) {
	var cfg struct {
		Route struct {
			Rules []struct {
				RuleSet  []string `json:"rule_set"`
				Outbound string   `json:"outbound"`
			} `json:"rules"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return "", err
	}
	for _, r := range cfg.Route.Rules {
		if len(r.RuleSet) == 1 && r.RuleSet[0] == "rs-proxy" && r.Outbound != "" {
			return r.Outbound, nil
		}
	}
	return "", errors.New("no explicit proxy outbound")
}

// ProxyOutboundMap extracts the configured chain exit from an in-memory sing-box config map.
func ProxyOutboundMap(root map[string]any) (string, error) {
	route, _ := root["route"].(map[string]any)
	rules, ok := toAnySlice(route["rules"])
	if !ok {
		return "", errors.New("no explicit proxy outbound")
	}
	for _, item := range rules {
		rule, _ := item.(map[string]any)
		sets, ok := toStringSlice(rule["rule_set"])
		outbound, _ := rule["outbound"].(string)
		if ok && len(sets) == 1 && sets[0] == "rs-proxy" && outbound != "" {
			return outbound, nil
		}
	}
	return "", errors.New("no explicit proxy outbound")
}

func decodeJSONMap(raw []byte) (map[string]any, error) {
	var root map[string]any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&root); err != nil {
		return nil, err
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return nil, errors.New("unexpected trailing JSON data")
	}
	return root, nil
}

func toAnySlice(v any) ([]any, bool) {
	switch s := v.(type) {
	case nil:
		return nil, true
	case []any:
		return s, true
	case []map[string]any:
		out := make([]any, len(s))
		for i, m := range s {
			out[i] = m
		}
		return out, true
	default:
		return nil, false
	}
}

func toStringSlice(v any) ([]string, bool) {
	switch s := v.(type) {
	case []string:
		return s, true
	case []any:
		out := make([]string, 0, len(s))
		for _, item := range s {
			str, ok := item.(string)
			if !ok {
				return nil, false
			}
			out = append(out, str)
		}
		return out, true
	default:
		return nil, false
	}
}

func intFromAny(v any) (int, bool) {
	switch n := v.(type) {
	case int:
		return n, true
	case int64:
		return int(n), true
	case float64:
		return int(n), float64(int(n)) == n
	case json.Number:
		i, err := n.Int64()
		return int(i), err == nil
	default:
		return 0, false
	}
}

// AddRule inserts learned names after explicit DIRECT rules but before explicit
// PROXY rules. It never overrides a source REJECT or DIRECT rule.
func ReplaceLearnedRule(raw []byte, previous, domains []string, outbound string) ([]byte, error) {
	var data map[string]any
	if err := json.Unmarshal(raw, &data); err != nil {
		return nil, err
	}
	route, ok := data["route"].(map[string]any)
	if !ok {
		return nil, errors.New("missing route")
	}
	rules, ok := route["rules"].([]any)
	if !ok {
		return nil, errors.New("missing route.rules")
	}
	proxyAt := -1
	for i, r := range rules {
		m, ok := r.(map[string]any)
		if !ok {
			continue
		}
		sets, ok := m["rule_set"].([]any)
		if ok && len(sets) == 1 && sets[0] == "rs-proxy" {
			proxyAt = i
		}
		if m["_auto_proxy"] != nil {
			return nil, errors.New("invalid auto rule marker")
		}
	}
	if proxyAt < 0 {
		return nil, errors.New("missing explicit proxy rule")
	}
	if rules[proxyAt].(map[string]any)["outbound"] != outbound {
		return nil, errors.New("proxy outbound changed; refusing auto update")
	}
	// Older clients persisted learned names immediately before rs-proxy. Only
	// that position and the committed domain list together identify the slot.
	if proxyAt > 0 && len(previous) > 0 {
		rule, _ := rules[proxyAt-1].(map[string]any)
		names, _ := rule["domain"].([]any)
		if len(rule) == 3 && rule["action"] == "route" && rule["outbound"] == outbound && sameNames(names, previous) {
			rules = append(rules[:proxyAt-1], rules[proxyAt:]...)
			proxyAt--
		}
	}
	if len(domains) > 0 {
		values := make([]string, len(domains))
		copy(values, domains)
		rule := map[string]any{"domain": values, "action": "route", "outbound": outbound}
		rules = append(rules, nil)
		copy(rules[proxyAt+1:], rules[proxyAt:])
		rules[proxyAt] = rule
	}
	route["rules"] = rules
	return json.MarshalIndent(data, "", "  ")
}

func sameNames(names []any, previous []string) bool {
	if len(names) != len(previous) {
		return false
	}
	counts := make(map[string]int, len(previous))
	for _, name := range previous {
		counts[name]++
	}
	for _, value := range names {
		name, ok := value.(string)
		if !ok || counts[name] == 0 {
			return false
		}
		counts[name]--
	}
	return true
}

// Stage prepares and validates an updated generated config without activating it.
func Stage(dir, domain, outbound string) (func() error, error) {
	if Domain(domain) != domain {
		return nil, errors.New("invalid learned domain")
	}
	state, err := Load(dir)
	if err != nil {
		return nil, err
	}
	for _, v := range state.Domains {
		if v == domain {
			return nil, nil
		}
	}
	if len(state.Domains) >= 1000 {
		return nil, errors.New("auto proxy limit reached")
	}
	previous := append([]string(nil), state.Domains...)
	state.Domains = append(state.Domains, domain)
	sort.Strings(state.Domains)
	path := filepath.Join(dir, "config.json")
	old, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	newConfig, err := ReplaceLearnedRule(old, previous, state.Domains, outbound)
	if err != nil {
		return nil, err
	}
	if err := Validate(dir, newConfig); err != nil {
		return nil, err
	}
	prevState, stateErr := os.ReadFile(filepath.Join(dir, FileName))
	if stateErr != nil && !os.IsNotExist(stateErr) {
		return nil, stateErr
	}
	if err = Save(dir, state); err != nil {
		return nil, err
	}
	if err = writeAtomic(path, newConfig); err != nil {
		restoreState(dir, prevState)
		return nil, err
	}
	return func() error {
		if e := writeAtomic(path, old); e != nil {
			return e
		}
		restoreState(dir, prevState)
		return nil
	}, nil
}

// Validate uses a bounded native check and resolves Homebrew even in launchd's
// minimal PATH. It never activates a candidate configuration.
func Validate(dir string, raw []byte) error {
	candidate, err := os.CreateTemp(dir, ".auto-check-*.json")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(candidate.Name()) }()
	if _, err = candidate.Write(raw); err != nil {
		_ = candidate.Close()
		return err
	}
	if err = candidate.Close(); err != nil {
		return err
	}
	binary, err := exec.LookPath("sing-box")
	if err != nil {
		for _, path := range []string{"/opt/homebrew/bin/sing-box", "/usr/local/bin/sing-box"} {
			if info, e := os.Stat(path); e == nil && info.Mode()&0111 != 0 {
				binary = path
				break
			}
		}
	}
	if binary == "" {
		return fmt.Errorf("native core executable is unavailable")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if output, e := exec.CommandContext(ctx, binary, "check", "-D", dir, "-c", candidate.Name()).CombinedOutput(); e != nil {
		return fmt.Errorf("auto rule check: %w: %s", e, strings.TrimSpace(string(output)))
	}
	return nil
}

// StageProbe writes already checked verification ingress and provides rollback.
func StageProbe(dir string, raw []byte) (func() error, error) {
	path := filepath.Join(dir, "config.json")
	old, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if err = writeAtomic(path, raw); err != nil {
		return nil, err
	}
	return func() error { return writeAtomic(path, old) }, nil
}

func restoreState(dir string, prev []byte) {
	if prev == nil {
		_ = os.Remove(filepath.Join(dir, FileName))
		return
	}
	_ = writeAtomic(filepath.Join(dir, FileName), prev)
}
