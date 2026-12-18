package gen

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sagernet/sing-box/common/srs"
)

// geoIPRefreshAge bounds how long a cached GeoIP rule set is reused before a
// refresh is attempted. A failed refresh keeps the cached copy.
const geoIPRefreshAge = 7 * 24 * time.Hour

var geoIPURL = func(cc string) string {
	return fmt.Sprintf("https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/%s.srs", cc)
}

// validGeoIP reports whether data is a readable binary rule set. Routing
// depends on these bytes, so an HTTP 200 carrying a captive-portal page or a
// truncated body must never be saved or reused.
func validGeoIP(data []byte) bool {
	if len(data) == 0 || len(data) > maxConfBytes {
		return false
	}
	_, err := srs.Read(bytes.NewReader(data), false)
	return err == nil
}

func readValidGeoIP(path string) ([]byte, os.FileInfo, bool) {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxConfBytes {
		return nil, nil, false
	}
	data, err := os.ReadFile(path)
	if err != nil || !validGeoIP(data) {
		return nil, nil, false
	}
	return data, info, true
}

// writeAtomic replaces path without ever exposing a partial file.
func writeAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	_, writeErr := tmp.Write(data)
	syncErr := tmp.Sync()
	closeErr := tmp.Close()
	if writeErr == nil {
		writeErr = syncErr
	}
	if writeErr == nil {
		writeErr = closeErr
	}
	if writeErr == nil {
		writeErr = os.Chmod(name, 0600)
	}
	if writeErr == nil {
		writeErr = os.Rename(name, path)
	}
	if writeErr != nil {
		_ = os.Remove(name)
	}
	return writeErr
}

func downloadGeoIP(hc *http.Client, cc string) ([]byte, error) {
	resp, err := hc.Get(geoIPURL(cc))
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxConfBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxConfBytes {
		return nil, fmt.Errorf("file exceeds the size limit")
	}
	if !validGeoIP(data) {
		return nil, fmt.Errorf("response is not a binary rule set")
	}
	return data, nil
}

// obtainGeoIP places a valid geoip-<cc>.srs at target.
//
// Without a cache directory (desktop), a valid file already at target is
// reused and an invalid one is replaced. With a cache directory (mobile, whose
// target is a fresh temporary directory), a cached copy younger than
// geoIPRefreshAge is used without network access; an older one is refreshed,
// and kept if the refresh fails. The cache is best-effort: failing to update
// it never fails generation.
func obtainGeoIP(hc *http.Client, cc, target, cacheDir string) error {
	return obtainGeoIPWithReport(hc, cc, target, cacheDir, nil)
}

func obtainGeoIPWithReport(hc *http.Client, cc, target, cacheDir string, rep *reporter) error {
	lower := strings.ToLower(cc)
	if cacheDir == "" {
		if _, _, ok := readValidGeoIP(target); ok {
			return nil
		}
		data, err := downloadGeoIP(hc, lower)
		if err != nil {
			return fmt.Errorf("download geoip-%s: %w", cc, err)
		}
		if err := writeAtomic(target, data); err != nil {
			return fmt.Errorf("save geoip-%s: %w", cc, err)
		}
		rep.printf("  geoip-%s.srs downloaded\n", lower)
		return nil
	}
	cached := filepath.Join(cacheDir, "geoip-"+lower+".srs")
	data, info, ok := readValidGeoIP(cached)
	if !ok || time.Since(info.ModTime()) > geoIPRefreshAge {
		fresh, err := downloadGeoIP(hc, lower)
		switch {
		case err == nil:
			data = fresh
			if writeAtomic(cached, fresh) != nil {
				rep.printf("  geoip-%s.srs downloaded; cache not updated\n", lower)
			} else {
				rep.printf("  geoip-%s.srs downloaded\n", lower)
			}
		case ok:
			rep.printf("  geoip-%s.srs refresh failed; using cached copy\n", lower)
		default:
			return fmt.Errorf("download geoip-%s: %w", cc, err)
		}
	}
	if err := writeAtomic(target, data); err != nil {
		return fmt.Errorf("save geoip-%s: %w", cc, err)
	}
	return nil
}
