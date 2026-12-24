// Package mobilegen owns filesystem/network generation separately from the
// pure mobilecore vocabulary/import-validation bridge.
package mobilegen

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"sync"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/gen"
	"github.com/pi-dal/sakamoto/internal/icloud"
	"github.com/pi-dal/sakamoto/pkg/regionaldns"
	"github.com/pi-dal/sakamoto/pkg/sourcesync"
	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
)

// ValidateProfileSourcesJSON checks the source snapshot before delivery.
func ValidateProfileSourcesJSON(raw string) error {
	_, err := decodeSources(raw)
	return err
}

func decodeSources(bundleJSON string) (sourcesync.Bundle, error) {
	if len(bundleJSON) > sourcesync.MaxBytes {
		return sourcesync.Bundle{}, fmt.Errorf("source bundle exceeds 32 MiB")
	}
	var bundle sourcesync.Bundle
	if json.Unmarshal([]byte(bundleJSON), &bundle) != nil || bundle.Version != 1 || len(bundle.Files) > 128 {
		return sourcesync.Bundle{}, fmt.Errorf("invalid source snapshot")
	}
	if bundle.MainConf == "" {
		for name := range bundle.Files {
			if strings.HasSuffix(strings.ToLower(name), ".conf") {
				return sourcesync.Bundle{}, fmt.Errorf("choose a main conf before generating")
			}
		}
	}
	// nodes.txt import accepts a UTF-8 BOM; the shared host parser expects
	// plain links. Normalize only the compilation copy, preserving sync bytes.
	nodeText, hasNodes := bundle.Files["nodes.txt"]
	if hasNodes {
		bundle.Files["nodes.txt"] = strings.TrimPrefix(nodeText, "\ufeff")
	}
	total := 0
	for name, body := range bundle.Files {
		total += len(body)
		if !icloud.ValidSourceName(name) || total > sourcesync.MaxBytes {
			return sourcesync.Bundle{}, fmt.Errorf("invalid source snapshot path or size")
		}
		if name != "nodes.txt" && name != "policy.json" && name != "subscriptions.json" && name != sourcesync.GroupsFile && !strings.HasSuffix(strings.ToLower(name), ".conf") {
			return sourcesync.Bundle{}, fmt.Errorf("unsupported source file")
		}
	}
	// iCloud preserves runtime-relative conf names; the host generator accepts
	// them. The S3-only conf/ prefix restriction is intentionally not applied.
	check := sourcesync.Bundle{Version: 1, Files: map[string]string{}}
	compiledFiles := map[string]string{}
	for _, name := range []string{"nodes.txt", "policy.json", "subscriptions.json", sourcesync.GroupsFile} {
		if value, ok := bundle.Files[name]; ok {
			check.Files[name] = value
			compiledFiles[name] = value
		}
	}
	if err := check.Validate(); err != nil {
		return sourcesync.Bundle{}, err
	}
	// Prefixing keeps the original relative topology while using the shared
	// S3 bundle's dependency/traversal checks. The validator follows only the
	// selected main configuration, so unrelated draft .conf files cannot block
	// generation.
	if bundle.MainConf != "" {
		if !icloud.ValidSourceName(bundle.MainConf) || !strings.HasSuffix(strings.ToLower(bundle.MainConf), ".conf") || bundle.Files[bundle.MainConf] == "" {
			return sourcesync.Bundle{}, fmt.Errorf("main source is missing")
		}
		visiting := map[string]bool{}
		var collect func(string, int) error
		collect = func(name string, depth int) error {
			if depth > 8 || visiting[name] {
				return fmt.Errorf("conf include cycle or depth limit")
			}
			if _, seen := compiledFiles[name]; seen {
				return nil
			}
			body, ok := bundle.Files[name]
			if !ok || !strings.HasSuffix(strings.ToLower(name), ".conf") {
				return fmt.Errorf("missing or invalid local conf include")
			}
			refs, err := icloud.LocalRuleIncludes([]byte(body))
			if err != nil {
				return err
			}
			visiting[name] = true
			defer delete(visiting, name)
			for _, ref := range refs {
				child := path.Join(path.Dir(name), ref)
				if _, exists := bundle.Files[child]; !exists || !strings.HasSuffix(strings.ToLower(child), ".conf") {
					return fmt.Errorf("missing or invalid local conf include")
				}
				if err := collect(child, depth+1); err != nil {
					return err
				}
			}
			compiledFiles[name] = body
			check.Files[path.Join("conf", name)] = body
			return nil
		}
		if err := collect(bundle.MainConf, 0); err != nil {
			return sourcesync.Bundle{}, err
		}
		check.MainConf = path.Join("conf", bundle.MainConf)
		if err := check.Validate(); err != nil {
			return sourcesync.Bundle{}, err
		}
	}
	bundle.Files = compiledFiles
	return bundle, nil
}

var geoIPCache struct {
	sync.Mutex
	path string
}

// SetGeoIPCacheDirectory keeps downloaded GeoIP rule sets between
// generations. Each generation otherwise works in a fresh temporary directory
// and needs GitHub to be reachable. An empty path disables the cache.
func SetGeoIPCacheDirectory(path string) {
	geoIPCache.Lock()
	geoIPCache.path = path
	geoIPCache.Unlock()
}

func geoIPCacheDirectory() string {
	geoIPCache.Lock()
	defer geoIPCache.Unlock()
	return geoIPCache.path
}

// GenerateProfileJSON compiles a content-only snapshot in a private temporary
// directory. It reuses the host parser, subscriptions and in-process SRS writer;
// it never executes system setup or invokes an external sing-box binary.
// The caller performs Libbox semantic validation before committing the result.
func GenerateProfileJSON(bundleJSON, settingsJSON string) (string, error) {
	return GenerateProfileWithFetcherJSON(bundleJSON, settingsJSON, nil)
}

// GenerateProfileWithFetcherJSON uses the platform source-fetching adapter.
func GenerateProfileWithFetcherJSON(bundleJSON, settingsJSON string, fetcher SourceFetcher) (string, error) {
	bundle, err := decodeSources(bundleJSON)
	if err != nil {
		return "", err
	}
	cfg := config.Default()
	cfg.TailscaleOptimize = false
	cfg.DNSGuard.Enabled = false
	cfg.MixedInbound.Enabled = false
	cfg.SystemProxy.Enabled = false
	cfg.SRJSONPath = ""
	cfg.AllowHosts = nil
	if raw, ok := bundle.Files[sourcesync.GroupsFile]; ok {
		groups, err := sourcesync.DecodeGroups(raw)
		if err != nil {
			return "", err
		}
		cfg.AutomaticGroupExclusions = groups
	}
	cfg.ChainEnabled = false
	var settings struct {
		HostGeneration struct {
			Nodes       []gen.SRNode `json:"nodes"`
			ChainExit   *string      `json:"chainExit"`
			Fingerprint string       `json:"fingerprint"`
		} `json:"hostGeneration"`
		DNSGuard      *config.MobileDNSGuard `json:"dnsGuard"`
		RegionalDNS   *regionaldns.Profile   `json:"regionalDNS"`
		Mode          string                 `json:"mode"`
		Threshold     int                    `json:"threshold"`
		CFRegionBlock bool                   `json:"cfRegionBlock"`
	}
	if settingsJSON != "" {
		if json.Unmarshal([]byte(settingsJSON), &settings) != nil {
			return "", fmt.Errorf("invalid Experiment settings")
		}
		cfg.Experiment.Mode = settings.Mode
		cfg.Experiment.Threshold = settings.Threshold
		cfg.Experiment.CFRegionBlock = settings.CFRegionBlock
	}
	if exit := settings.HostGeneration.ChainExit; exit != nil {
		cfg.ChainEnabled = true
		cfg.ChainExit = *exit
	}
	cfg.UTLSFingerprint = settings.HostGeneration.Fingerprint
	if guard := settings.DNSGuard; guard != nil {
		cfg.DNSGuard.Enabled = true
		cfg.DNSGuard.LocalDomains = guard.LocalDomains
		cfg.DNSGuard.BootstrapIP = guard.BootstrapIP
		cfg.DNSGuard.BootstrapServerName = guard.BootstrapServerName
	}
	if settings.RegionalDNS != nil {
		if err := settings.RegionalDNS.Validate(cfg.DNSGuard.LocalDomains); err != nil {
			return "", err
		}
	}
	if err := cfg.ValidateExperiment(); err != nil {
		return "", err
	}
	if raw := bundle.Files["policy.json"]; raw != "" {
		var policies []sourcesync.Policy
		_ = json.Unmarshal([]byte(raw), &policies)
		for _, p := range policies {
			cfg.PolicyRules = append(cfg.PolicyRules, config.PolicyRule{Match: p.Match, Action: p.Action})
		}
	}
	if raw := bundle.Files["subscriptions.json"]; raw != "" {
		var subs []sourcesync.Subscription
		_ = json.Unmarshal([]byte(raw), &subs)
		for _, s := range subs {
			cfg.Subscriptions = append(cfg.Subscriptions, config.SubSource{Name: s.Name, URL: s.URL, Format: s.Format})
		}
	}
	work, err := os.MkdirTemp("", "sakamoto-mobile-generate-")
	if err != nil {
		return "", err
	}
	defer func() { _ = os.RemoveAll(work) }()
	for name, body := range bundle.Files {
		p := filepath.Join(work, "sources", filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
			return "", err
		}
		if err := os.WriteFile(p, []byte(body), 0600); err != nil {
			return "", err
		}
	}
	main := bundle.MainConf
	if main == "" {
		main = "default.conf"
		if err := os.WriteFile(filepath.Join(work, "sources", main), []byte("[General]\ndns-server = 1.1.1.1\n[Rule]\nFINAL,DIRECT\n"), 0600); err != nil {
			return "", err
		}
	} else if !icloud.ValidSourceName(main) || !strings.HasSuffix(strings.ToLower(main), ".conf") || bundle.Files[main] == "" {
		return "", fmt.Errorf("main source is missing")
	}
	cfg.ConfPath = filepath.Join(work, "sources", filepath.FromSlash(main))
	cfg.NodesFile = filepath.Join(work, "sources", "nodes.txt")
	out := filepath.Join(work, "runtime")
	var sourceFinal string
	var root map[string]any
	if err := gen.Run(gen.Options{
		ProfileSRNodes:    settings.HostGeneration.Nodes,
		SourceFinal:       &sourceFinal,
		MobileProvider:    true,
		RegionalPreflight: settings.RegionalDNS,
		ConfPath:          cfg.ConfPath,
		NodesFile:         cfg.NodesFile,
		Cfg:               cfg,
		OutDir:            out,
		Quiet:             true,
		OmitLearningProbe: true,
		HTTPClient:        sourceClient(fetcher),
		GeoIPCacheDir:     geoIPCacheDirectory(),
		GeneratedConfig:   &root,
		SkipConfigWrite:   true,
	}); err != nil {
		return "", fmt.Errorf("generation failed: %s", sanitizeGenerationError(err))
	}
	// Refuse a direct-only placeholder: it must not be presented as a usable
	// proxy configuration just because a source file parsed successfully.
	leaf := false
	outbounds, _ := toMapSlice(root["outbounds"])
	for _, outbound := range outbounds {
		kind, _ := outbound["type"].(string)
		if kind != "selector" && kind != "urltest" && kind != "direct" && kind != "block" {
			leaf = true
			break
		}
	}
	if !leaf {
		return "", fmt.Errorf("add a node or subscription before generating")
	}
	// The host pipeline assumes populated buckets. A nodes-only mobile
	// profile still needs the named proxy/reject anchors, but they must match
	// nothing. Empty binary sets are valid; an empty route rule would match
	// everything, so remove those rules instead.
	route, _ := root["route"].(map[string]any)
	sets, _ := toMapSlice(route["rule_set"])
	known := map[string]bool{}
	for _, set := range sets {
		tag, _ := set["tag"].(string)
		known[tag] = true
	}
	for _, name := range []string{"proxy", "reject"} {
		if known["rs-"+name] {
			continue
		}
		p := filepath.Join(out, "rules", name+".srs")
		f, err := os.Create(p)
		if err != nil {
			return "", err
		}
		err = srs.Write(f, option.PlainRuleSet{Rules: []option.HeadlessRule{}}, C.RuleSetVersion3)
		closeErr := f.Close()
		if err != nil {
			return "", err
		}
		if closeErr != nil {
			return "", closeErr
		}
		sets = append(sets, map[string]any{"type": "local", "tag": "rs-" + name, "format": "binary", "path": "rules/" + name + ".srs"})
	}
	route["rule_set"] = sets
	routeRules, _ := toMapSlice(route["rules"])
	rules := make([]map[string]any, 0, len(routeRules))
	for _, rule := range routeRules {
		if rawNames, exists := rule["rule_set"]; exists && stringSliceEmpty(rawNames) {
			continue
		}
		rules = append(rules, rule)
	}
	route["rules"] = rules
	raw, err := json.Marshal(root)
	if err != nil {
		return "", err
	}
	files := map[string][]byte{}
	entries, err := os.ReadDir(filepath.Join(out, "rules"))
	if err != nil {
		return "", err
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		body, err := os.ReadFile(filepath.Join(out, "rules", entry.Name()))
		if err != nil {
			return "", err
		}
		files["rules/"+entry.Name()] = body
	}
	// Package the original source snapshot, not normalized compilation inputs.
	packageData := struct {
		Format             string            `json:"format"`
		Name               string            `json:"name"`
		Config             string            `json:"config"`
		Files              map[string][]byte `json:"files"`
		SourceBundleJSON   string            `json:"sourceBundleJSON"`
		SourceFinal        string            `json:"sourceFinal"`
		SourceDigest       string            `json:"sourceDigest"`
		RouteSourceVersion int               `json:"routeSourceVersion"`
	}{Format: "sakamoto-tunnel-v1", Name: "Generated on device", Config: string(raw), Files: files,
		SourceBundleJSON: bundleJSON, SourceFinal: sourceFinal, RouteSourceVersion: 1}
	encoded, err := json.Marshal(packageData)
	return string(encoded), err
}

var generationURL = regexp.MustCompile(`[a-zA-Z][a-zA-Z0-9+.-]*://[^\s"']+`)

func sanitizeGenerationError(err error) string {
	// Preserve stage/status/reason. URL paths, query tokens and credentials
	// never reach the UI, even when embedded in a nested network error.
	text := generationURL.ReplaceAllStringFunc(err.Error(), func(raw string) string {
		parsed, e := url.Parse(raw)
		if e != nil || parsed.Hostname() == "" {
			return "[remote source]"
		}
		return parsed.Hostname()
	})
	if len(text) > 1200 {
		text = text[:1200]
	}
	return text
}

func toMapSlice(v any) ([]map[string]any, bool) {
	switch s := v.(type) {
	case nil:
		return nil, true
	case []map[string]any:
		return s, true
	case []any:
		out := make([]map[string]any, len(s))
		for i, item := range s {
			m, ok := item.(map[string]any)
			if !ok {
				return nil, false
			}
			out[i] = m
		}
		return out, true
	default:
		return nil, false
	}
}

func stringSliceEmpty(v any) bool {
	switch s := v.(type) {
	case []string:
		return len(s) == 0
	case []any:
		return len(s) == 0
	default:
		return true
	}
}
