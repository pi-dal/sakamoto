package experiment

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"

	"github.com/pi-dal/sakamoto/internal/recovery"
)

const LiveRuleSetTag = "sakamoto-auto-proxy"
const LiveRuleFileName = "auto-proxy-rules.json"

// PrepareLiveRules is a generation operation, never an activation operation.
// The native local rule-set watcher later replaces domain matching in place.
func PrepareLiveRules(raw []byte, dir string, committed []string) ([]byte, error) {
	root, err := decodeJSONMap(raw)
	if err != nil {
		return nil, err
	}
	if err := PrepareLiveRulesMap(root, dir, committed); err != nil {
		return nil, err
	}
	return json.MarshalIndent(root, "", "  ")
}

// PrepareLiveRulesMap mutates an in-memory sing-box configuration map to wire
// the live auto-proxy rule-set before the explicit rs-proxy route rule.
func PrepareLiveRulesMap(root map[string]any, dir string, committed []string) error {
	proxy, err := ProxyOutboundMap(root)
	if err != nil {
		return err
	}
	route, rules, sets, err := extractLiveRouteState(root)
	if err != nil {
		return err
	}
	next, inserted := rewriteLiveRules(rules, proxy, committed)
	if !inserted {
		return fmt.Errorf("missing explicit proxy rule")
	}
	path, err := filepath.Abs(filepath.Join(dir, LiveRuleFileName))
	if err != nil {
		return err
	}
	route["rules"] = next
	route["rule_set"] = append(sets, map[string]any{"type": "local", "tag": LiveRuleSetTag, "format": "source", "path": path})
	return nil
}

func extractLiveRouteState(root map[string]any) (route map[string]any, rules, sets []any, err error) {
	route, ok := root["route"].(map[string]any)
	if !ok {
		return nil, nil, nil, fmt.Errorf("missing route")
	}
	if route["rules"] == nil {
		return nil, nil, nil, fmt.Errorf("missing route rules")
	}
	rules, ok = toAnySlice(route["rules"])
	if !ok {
		return nil, nil, nil, fmt.Errorf("missing route rules")
	}
	sets, _ = toAnySlice(route["rule_set"])
	for _, item := range sets {
		set, _ := item.(map[string]any)
		if set["tag"] == LiveRuleSetTag {
			return nil, nil, nil, fmt.Errorf("reserved automatic rule-set already exists")
		}
	}
	return route, rules, sets, nil
}

func rewriteLiveRules(rules []any, proxy string, committed []string) ([]any, bool) {
	old := slices.Clone(committed)
	sort.Strings(old)
	next := make([]any, 0, len(rules)+1)
	inserted := false
	for _, item := range rules {
		rule, _ := item.(map[string]any)
		if isMatchingLegacyLearnedRule(rule, proxy, old) {
			continue
		}
		refs, _ := toStringSlice(rule["rule_set"])
		if !inserted && len(refs) == 1 && refs[0] == "rs-proxy" {
			next = append(next, map[string]any{"rule_set": []string{LiveRuleSetTag}, "action": "route", "outbound": proxy})
			inserted = true
		}
		next = append(next, item)
	}
	return next, inserted
}

func isMatchingLegacyLearnedRule(rule map[string]any, proxy string, sortedCommitted []string) bool {
	if len(sortedCommitted) == 0 || len(rule) != 3 || rule["action"] != "route" || rule["outbound"] != proxy {
		return false
	}
	values, ok := toStringSlice(rule["domain"])
	if !ok {
		return false
	}
	sorted := slices.Clone(values)
	sort.Strings(sorted)
	return slices.Equal(sorted, sortedCommitted)
}

func LiveRulesReady(raw []byte, dir string) bool {
	var root struct {
		Route struct {
			RuleSets []struct{ Type, Tag, Format, Path string } `json:"rule_set"`
			Rules    []struct {
				RuleSets         []string `json:"rule_set"`
				Action, Outbound string
			}
		}
	}
	if json.Unmarshal(raw, &root) != nil {
		return false
	}
	expected, err := filepath.Abs(filepath.Join(dir, LiveRuleFileName))
	if err != nil {
		return false
	}
	proxy, err := ProxyOutbound(raw)
	if err != nil {
		return false
	}
	found := false
	for _, set := range root.Route.RuleSets {
		if set.Tag == LiveRuleSetTag {
			if found || set.Type != "local" || set.Format != "source" || filepath.Clean(set.Path) != expected {
				return false
			}
			found = true
		}
	}
	if !found {
		return false
	}
	for _, rule := range root.Route.Rules {
		if slices.Equal(rule.RuleSets, []string{LiveRuleSetTag}) {
			return rule.Action == "route" && rule.Outbound == proxy
		}
	}
	return false
}

var ErrLiveRulesChanged = errors.New("live rules belong to a newer runtime transaction")

func liveRulesBytes(domains []string) ([]byte, error) {
	if len(domains) > 1000 {
		return nil, fmt.Errorf("learned domain limit reached")
	}
	for _, domain := range domains {
		if Domain(domain) != domain {
			return nil, fmt.Errorf("invalid learned domain")
		}
	}
	rules := []any{}
	if len(domains) > 0 {
		rules = append(rules, map[string]any{"domain": domains})
	}
	return json.Marshal(map[string]any{"version": 4, "rules": rules})
}
func writeLiveRules(dir string, domains []string) error {
	raw, err := liveRulesBytes(domains)
	if err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, LiveRuleFileName), raw)
}
func WriteLiveRules(dir string, domains []string) error {
	raw, err := liveRulesBytes(domains)
	if err != nil {
		return err
	}
	unlock, err := recovery.LockRules(dir)
	if err != nil {
		return err
	}
	defer unlock()
	if _, err = recovery.AdvanceRulesGeneration(dir); err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, LiveRuleFileName), raw)
}

// StageLiveRules changes only the owned file. The rollback and commit compare
// their staged bytes under the same lock used by runtime restoration.
func StageLiveRules(dir, domain string) (State, func() error, error) {
	unlock, err := recovery.LockRules(dir)
	if err != nil {
		return State{}, nil, err
	}
	defer unlock()
	previous, err := Load(dir)
	if err != nil {
		return State{}, nil, err
	}
	if Domain(domain) != domain || len(previous.Domains) >= 1000 || slices.Contains(previous.Domains, domain) {
		return State{}, nil, fmt.Errorf("invalid or already learned domain")
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil || !LiveRulesReady(raw, dir) {
		return State{}, nil, fmt.Errorf("live learning slot is unavailable; apply configuration explicitly")
	}
	next := State{Domains: append(slices.Clone(previous.Domains), domain)}
	sort.Strings(next.Domains)
	staged, err := liveRulesBytes(next.Domains)
	if err != nil {
		return State{}, nil, err
	}
	next.generation, err = recovery.AdvanceRulesGeneration(dir)
	if err != nil {
		return State{}, nil, err
	}
	next.staged = true
	if err = writeAtomic(filepath.Join(dir, LiveRuleFileName), staged); err != nil {
		return State{}, nil, err
	}
	return next, func() error {
		unlock, err := recovery.LockRules(dir)
		if err != nil {
			return err
		}
		defer unlock()
		generation, err := recovery.RulesGeneration(dir)
		if err != nil {
			return err
		}
		if generation != next.generation {
			return ErrLiveRulesChanged
		}
		current, err := os.ReadFile(filepath.Join(dir, LiveRuleFileName))
		if err != nil || !bytes.Equal(current, staged) {
			return ErrLiveRulesChanged
		}
		return writeLiveRules(dir, previous.Domains)
	}, nil
}

// CommitLiveRules cannot save an old worker's metadata after runtime rollback.
func CommitLiveRules(dir string, next State) error {
	unlock, err := recovery.LockRules(dir)
	if err != nil {
		return err
	}
	defer unlock()
	generation, err := recovery.RulesGeneration(dir)
	if err != nil {
		return err
	}
	if !next.staged || generation != next.generation {
		return ErrLiveRulesChanged
	}
	staged, err := liveRulesBytes(next.Domains)
	if err != nil {
		return err
	}
	current, err := os.ReadFile(filepath.Join(dir, LiveRuleFileName))
	if err != nil || !bytes.Equal(current, staged) {
		return ErrLiveRulesChanged
	}
	return saveState(dir, next)
}
