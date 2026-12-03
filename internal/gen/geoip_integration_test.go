package gen

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json/badoption"
)

// Older desktop builds saved any HTTP 200 body as geoip-<cc>.srs and reused
// it forever. A file that is not a rule set must be replaced, a valid one
// reused without a request.
func TestDesktopGeoIPReplacesInvalidCachedFile(t *testing.T) {
	var valid bytes.Buffer
	rule := option.HeadlessRule{Type: C.RuleTypeDefault, DefaultOptions: option.DefaultHeadlessRule{
		IPCIDR: badoption.Listable[string]{netip.MustParsePrefix("198.51.100.0/24").String()}}}
	if err := srs.Write(&valid, option.PlainRuleSet{Rules: []option.HeadlessRule{rule}}, C.RuleSetVersion3); err != nil {
		t.Fatal(err)
	}
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		_, _ = w.Write(valid.Bytes())
	}))
	defer server.Close()
	original := geoIPURL
	geoIPURL = func(cc string) string { return server.URL + "/" + cc + ".srs" }
	defer func() { geoIPURL = original }()

	target := filepath.Join(t.TempDir(), "rules", "geoip-cn.srs")
	if err := os.MkdirAll(filepath.Dir(target), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, []byte("<html>Sign in</html>"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := obtainGeoIP(server.Client(), "CN", target, ""); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(target); !bytes.Equal(data, valid.Bytes()) || requests != 1 {
		t.Fatalf("invalid cached file not replaced (requests=%d)", requests)
	}
	if err := obtainGeoIP(server.Client(), "CN", target, ""); err != nil || requests != 1 {
		t.Fatalf("valid file not reused (requests=%d): %v", requests, err)
	}
}
