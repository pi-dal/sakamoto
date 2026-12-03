package mobilegen

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json/badoption"
)

type geoIPFetcher struct {
	sync.Mutex
	status   int32
	body     []byte
	requests int
}

func (f *geoIPFetcher) Fetch(source string) (*SourceResponse, error) {
	f.Lock()
	defer f.Unlock()
	if strings.Contains(source, "/geo/geoip/") {
		f.requests++
	}
	return &SourceResponse{StatusCode: f.status, Body: f.body}, nil
}

func (f *geoIPFetcher) serve(status int32, body []byte) {
	f.Lock()
	f.status, f.body, f.requests = status, body, 0
	f.Unlock()
}

func geoIPRuleSet(t *testing.T, prefix string) []byte {
	t.Helper()
	var buffer bytes.Buffer
	rule := option.HeadlessRule{Type: C.RuleTypeDefault, DefaultOptions: option.DefaultHeadlessRule{
		IPCIDR: badoption.Listable[string]{netip.MustParsePrefix(prefix).String()}}}
	if err := srs.Write(&buffer, option.PlainRuleSet{Rules: []option.HeadlessRule{rule}}, C.RuleSetVersion3); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

// The on-device generator works in a fresh temporary directory, so without a
// cache every Generate needed GitHub, and any HTTP 200 body became routing
// data. Drive the real iOS entry point through each cache state.
func TestGeoIPCacheSurvivesOutagesAndRejectsInvalidDownloads(t *testing.T) {
	cache := filepath.Join(t.TempDir(), "GeoIP")
	SetGeoIPCacheDirectory(cache)
	t.Cleanup(func() { SetGeoIPCacheDirectory("") })
	bundle := `{"version":1,"main_conf":"main.conf","files":{"main.conf":"[General]\ndns-server = 1.1.1.1\n[Rule]\nGEOIP,CN,DIRECT\nFINAL,PROXY\n","nodes.txt":"socks://fixture:synthetic@203.0.113.10:9000#Synthetic\n"}}`
	fetcher := &geoIPFetcher{}
	cached := filepath.Join(cache, "geoip-cn.srs")
	generate := func() ([]byte, error) {
		encoded, err := GenerateProfileWithFetcherJSON(bundle, `{"mode":"off","threshold":3}`, fetcher)
		if err != nil {
			return nil, err
		}
		var profile struct{ Files map[string][]byte }
		if err := json.Unmarshal([]byte(encoded), &profile); err != nil {
			return nil, err
		}
		for name, data := range profile.Files {
			if strings.HasSuffix(name, "geoip-cn.srs") {
				return data, nil
			}
		}
		t.Fatal("generated profile has no geoip-cn.srs")
		return nil, nil
	}
	report := map[string]any{}
	first, second := geoIPRuleSet(t, "198.51.100.0/24"), geoIPRuleSet(t, "203.0.113.0/24")

	// No cache and a truncated body (HTML pages are already refused by the
	// native transport): refused, nothing cached.
	truncated := first[:len(first)/2]
	fetcher.serve(200, truncated)
	if _, err := generate(); err == nil || !strings.Contains(err.Error(), "geoip") {
		t.Fatalf("truncated rule set accepted: %v", err)
	}
	if _, err := os.Stat(cached); !os.IsNotExist(err) {
		t.Fatal("invalid download was cached")
	}
	report["invalid_body_rejected"] = true

	// No cache and no network: generation still fails, as before.
	fetcher.serve(404, nil)
	if _, err := generate(); err == nil {
		t.Fatal("generation succeeded without GeoIP data")
	}
	report["offline_without_cache_fails"] = true

	// A valid download is used and cached.
	fetcher.serve(200, first)
	if data, err := generate(); err != nil || !bytes.Equal(data, first) {
		t.Fatalf("valid download not used: %v", err)
	}
	if data, _ := os.ReadFile(cached); !bytes.Equal(data, first) {
		t.Fatal("valid download not cached")
	}
	report["download_cached"] = true

	// A fresh cache is used without any request.
	fetcher.serve(404, nil)
	if data, err := generate(); err != nil || !bytes.Equal(data, first) {
		t.Fatalf("fresh cache not used offline: %v", err)
	}
	if fetcher.requests != 0 {
		t.Fatalf("fresh cache still fetched %d times", fetcher.requests)
	}
	report["fresh_cache_requests"] = fetcher.requests

	// A stale cache is refreshed, and kept when the refresh fails or is invalid.
	stale := time.Now().Add(-8 * 24 * time.Hour)
	for _, body := range [][]byte{nil, truncated} {
		if err := os.Chtimes(cached, stale, stale); err != nil {
			t.Fatal(err)
		}
		status := int32(404)
		if body != nil {
			status = 200
		}
		fetcher.serve(status, body)
		if data, err := generate(); err != nil || !bytes.Equal(data, first) {
			t.Fatalf("stale cache not kept after failed refresh (HTTP %d): %v", status, err)
		}
		if fetcher.requests == 0 {
			t.Fatal("stale cache was not refreshed")
		}
	}
	report["stale_cache_kept_on_failed_refresh"] = true
	if err := os.Chtimes(cached, stale, stale); err != nil {
		t.Fatal(err)
	}
	fetcher.serve(200, second)
	if data, err := generate(); err != nil || !bytes.Equal(data, second) {
		t.Fatalf("stale cache not replaced: %v", err)
	}
	if data, _ := os.ReadFile(cached); !bytes.Equal(data, second) {
		t.Fatal("refreshed data not cached")
	}
	report["stale_cache_replaced"] = true

	// An unusable cache location never fails generation.
	blocked := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(blocked, nil, 0600); err != nil {
		t.Fatal(err)
	}
	SetGeoIPCacheDirectory(filepath.Join(blocked, "GeoIP"))
	fetcher.serve(200, first)
	if data, err := generate(); err != nil || !bytes.Equal(data, first) {
		t.Fatalf("unwritable cache failed generation: %v", err)
	}
	report["unwritable_cache_tolerated"] = true

	if dir := os.Getenv("SAKAMOTO_TEST_ARTIFACT_DIR"); dir != "" {
		data, _ := json.MarshalIndent(report, "", "  ")
		if err := os.WriteFile(filepath.Join(dir, "mobile-geoip-cache.json"), append(data, '\n'), 0600); err != nil {
			t.Fatal(err)
		}
	}
}
