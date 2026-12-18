package gen

import (
	"bufio"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/pkg/mobileconf"
	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
)

func portableRulePath(rulesDir, path string) string {
	return filepath.ToSlash(filepath.Join(filepath.Base(rulesDir), filepath.Base(path)))
}

// applyPolicyRules adds user-owned overrides before compiling SRS. Direct rules
// are intentionally compiled into the direct set, which has priority over proxy.
func applyPolicyRules(p *parsedConf, cfg *config.Config) error {
	for i, rule := range cfg.PolicyRules {
		action := strings.ToLower(strings.TrimSpace(rule.Action))
		match, kind, err := normalizePolicyMatch(rule.Match)
		if err != nil {
			return fmt.Errorf("policy[%d]: %w", i, err)
		}
		p.addOverride(action, kind, match)
	}
	return nil
}

func (p *parsedConf) addOverride(action, kind, value string) {
	bkAdd(p.bk, action, kind, value)
	p.overrides = append(p.overrides, mobileconf.OrderedRule{Target: action, Kind: kind, Value: value})
}

// normalizePolicyMatch delegates to the shared implementation in
// pkg/mobileconf, which also backs the iOS Policy validation — both sides
// accept and fold matches identically.
func normalizePolicyMatch(raw string) (string, string, error) {
	return mobileconf.NormalizePolicyMatch(raw)
}

// buildRules resolves all direct overrides BEFORE compiling SRS so DNS and route sets agree.
func buildRules(p *parsedConf, rulesDir, geoIPCacheDir string, hc *http.Client, ts tailscaleInfo, rep *reporter) ([]map[string]any, error) {
	addDirectRuleOverrides(p, ts, rep)
	p.prefix = orderedPrefix(p)
	srsEntries, err := compileBucketRuleSets(p, rulesDir, rep)
	if err != nil {
		return nil, err
	}
	geoEntries, err := buildGeoIPRuleSets(p, rulesDir, geoIPCacheDir, hc, rep)
	if err != nil {
		return nil, err
	}
	return append(srsEntries, geoEntries...), nil
}

func addDirectRuleOverrides(p *parsedConf, ts tailscaleInfo, rep *reporter) {
	// Add skip-proxy domains and prefixes to direct before compiling SRS.
	for _, it := range splitCSV(p.general["skip-proxy"]) {
		switch {
		case strings.HasPrefix(it, "*."):
			p.addOverride("direct", "domain_suffix", it[2:])
		case strings.Contains(it, "/"):
			p.addOverride("direct", "ip_cidr", it)
		case net.ParseIP(it) != nil:
			bits := 128
			if net.ParseIP(it).To4() != nil {
				bits = 32
			}
			p.addOverride("direct", "ip_cidr", fmt.Sprintf("%s/%d", it, bits))
		default:
			p.addOverride("direct", "domain", it) // Includes localhost and captive.apple.com.
		}
	}

	// always-real-ip controls real versus synthetic DNS answers. We already
	// return real addresses; it confers no permission to connect directly.
	if ts.Present {
		rep.printf("  + Tailscale detected: MagicDNS=%s\n", ts.MagicDNSSuffix)
		for _, cidr := range []string{"100.64.0.0/10", "fd7a:115c:a1e0::/48"} {
			p.addOverride("direct", "ip_cidr", cidr)
		}
	}
}

func compileBucketRuleSets(p *parsedConf, rulesDir string, rep *reporter) ([]map[string]any, error) {
	var srsEntries []map[string]any
	for _, b := range []string{"reject", "proxy", "direct"} {
		m := p.bk[b]
		if len(m) == 0 {
			if b != "direct" {
				srsEntries = append(srsEntries, map[string]any{"type": "inline", "tag": "rs-" + b, "rules": []any{map[string]any{"domain_regex": []string{"a^"}}}})
			}
			continue
		}
		hr := buildHeadlessRuleFromBucket(m)
		srsPath := filepath.Join(rulesDir, b+".srs")
		if err := writeSRSFile(srsPath, "rs-"+b, option.PlainRuleSet{
			Rules: []option.HeadlessRule{{Type: "default", DefaultOptions: hr}},
		}); err != nil {
			return nil, err
		}
		srsEntries = append(srsEntries, map[string]any{
			"type": "local", "tag": "rs-" + b, "format": "binary", "path": portableRulePath(rulesDir, srsPath)})
		rep.printf("  rs-%s: %d entries\n", b, len(m["domain"])+len(m["domain_suffix"])+len(m["domain_keyword"])+len(m["ip_cidr"]))

		domEntry, err := compileBucketDomainsRuleSet(p, b, m, hr, rulesDir)
		if err != nil {
			return nil, err
		}
		if domEntry != nil {
			srsEntries = append(srsEntries, domEntry)
		}
	}
	return srsEntries, nil
}

func buildHeadlessRuleFromBucket(m map[string]map[string]bool) option.DefaultHeadlessRule {
	hr := option.DefaultHeadlessRule{}
	for _, k := range []string{"domain", "domain_suffix", "domain_keyword", "ip_cidr"} {
		if len(m[k]) == 0 {
			continue
		}
		items := make([]string, 0, len(m[k]))
		for it := range m[k] {
			items = append(items, it)
		}
		sort.Strings(items)
		switch k {
		case "domain":
			hr.Domain = items
		case "domain_suffix":
			hr.DomainSuffix = items
		case "domain_keyword":
			hr.DomainKeyword = items
		case "ip_cidr":
			hr.IPCIDR = items
		}
	}
	return hr
}

func compileBucketDomainsRuleSet(p *parsedConf, bucket string, m map[string]map[string]bool, hr option.DefaultHeadlessRule, rulesDir string) (map[string]any, error) {
	// DNS request matching must not send an earlier proxy domain to the
	// local resolver just because it also appears in the direct tail.
	excluded := option.DefaultHeadlessRule{Invert: true}
	if bucket == "direct" {
		for _, r := range p.prefix {
			if r.Target != "proxy" {
				continue
			}
			switch r.Kind {
			case "domain":
				excluded.Domain = append(excluded.Domain, r.Value)
			case "domain_suffix":
				excluded.DomainSuffix = append(excluded.DomainSuffix, r.Value)
			case "domain_keyword":
				excluded.DomainKeyword = append(excluded.DomainKeyword, r.Value)
			}
		}
	}
	if len(m["ip_cidr"]) == 0 && !excluded.IsValid() {
		return nil, nil
	}
	hrDom := option.DefaultHeadlessRule{
		Domain: hr.Domain, DomainSuffix: hr.DomainSuffix, DomainKeyword: hr.DomainKeyword}
	domainRule := option.HeadlessRule{Type: "default", DefaultOptions: hrDom}
	if excluded.IsValid() && hrDom.IsValid() {
		domainRule = option.HeadlessRule{
			Type:           "logical",
			LogicalOptions: option.LogicalHeadlessRule{Mode: "and", Rules: []option.HeadlessRule{domainRule, {Type: "default", DefaultOptions: excluded}}},
		}
	}
	domPath := filepath.Join(rulesDir, bucket+"-domains.srs")
	if bucket == "direct" {
		p.directDomainSet = "rs-direct-domains"
	}
	if err := writeSRSFile(domPath, "rs-"+bucket+"-domains", option.PlainRuleSet{
		Rules: []option.HeadlessRule{domainRule},
	}); err != nil {
		return nil, err
	}
	return map[string]any{
		"type": "local", "tag": "rs-" + bucket + "-domains", "format": "binary", "path": portableRulePath(rulesDir, domPath),
	}, nil
}

func writeSRSFile(path, label string, ruleSet option.PlainRuleSet) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	bw := bufio.NewWriterSize(f, 64*1024)
	err = srs.Write(bw, ruleSet, C.RuleSetVersion3)
	flushErr := bw.Flush()
	closeErr := f.Close()
	if err != nil {
		return fmt.Errorf("compile %s: %w", label, err)
	}
	if flushErr != nil {
		return fmt.Errorf("flush %s: %w", label, flushErr)
	}
	if closeErr != nil {
		return fmt.Errorf("flush %s: %w", label, closeErr)
	}
	return nil
}

func buildGeoIPRuleSets(p *parsedConf, rulesDir, geoIPCacheDir string, hc *http.Client, rep *reporter) ([]map[string]any, error) {
	seenCountry := map[string]string{}
	type geoTask struct {
		cc      string
		srsPath string
	}
	var geoTasks []geoTask
	for _, gp := range p.geoip {
		cc, tgt := gp[0], gp[1]
		if len(cc) != 2 || strings.Trim(cc, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != "" {
			return nil, fmt.Errorf("invalid GEOIP country code")
		}
		if previous, seen := seenCountry[cc]; seen {
			if previous != tgt {
				return nil, fmt.Errorf("conflicting GEOIP policies for %s", cc)
			}
			continue
		}
		seenCountry[cc] = tgt
		geoTasks = append(geoTasks, geoTask{
			cc:      cc,
			srsPath: filepath.Join(rulesDir, "geoip-"+strings.ToLower(cc)+".srs"),
		})
	}
	if len(geoTasks) == 1 {
		if err := obtainGeoIPWithReport(hc, geoTasks[0].cc, geoTasks[0].srsPath, geoIPCacheDir, rep); err != nil {
			return nil, err
		}
	} else if len(geoTasks) > 1 {
		errs := make([]error, len(geoTasks))
		sem := make(chan struct{}, 4)
		var wg sync.WaitGroup
		for i, t := range geoTasks {
			wg.Add(1)
			sem <- struct{}{}
			go func(idx int, task geoTask) {
				defer wg.Done()
				defer func() { <-sem }()
				errs[idx] = obtainGeoIPWithReport(hc, task.cc, task.srsPath, geoIPCacheDir, rep)
			}(i, t)
		}
		wg.Wait()
		for _, err := range errs {
			if err != nil {
				return nil, err
			}
		}
	}
	srsEntries := make([]map[string]any, 0, len(geoTasks))
	for _, t := range geoTasks {
		srsEntries = append(srsEntries, map[string]any{
			"type": "local", "tag": "geoip-" + strings.ToLower(t.cc),
			"format": "binary", "path": portableRulePath(rulesDir, t.srsPath)})
	}
	return srsEntries, nil
}
