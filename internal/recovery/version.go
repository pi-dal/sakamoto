package recovery

import (
	"strconv"
	"strings"
)

const TailscaleOptimizeCapability = "tailscale-optimize-v1"

func parseReleaseSemver(v string) ([3]int, string, bool) {
	v = strings.TrimSpace(v)
	v = strings.TrimPrefix(v, "v")
	v, _, _ = strings.Cut(v, "+")
	core, pre, _ := strings.Cut(v, "-")
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return [3]int{}, "", false
	}
	var nums [3]int
	for i, part := range parts {
		if part == "" {
			return [3]int{}, "", false
		}
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 {
			return [3]int{}, "", false
		}
		nums[i] = n
	}
	return nums, pre, true
}

// VersionOlderThan reports whether got is an older release than want. Empty or
// "development" versions return false so unversioned local/test builds rely on
// explicit capability flags.
func VersionOlderThan(got, want string) bool {
	got = strings.TrimSpace(got)
	want = strings.TrimSpace(want)
	if got == "" || got == "development" || want == "" || want == "development" {
		return false
	}
	wantNums, wantPre, okWant := parseReleaseSemver(want)
	if !okWant {
		return false
	}
	gotNums, gotPre, okGot := parseReleaseSemver(got)
	if !okGot {
		return got != want
	}
	for i := range 3 {
		if gotNums[i] != wantNums[i] {
			return gotNums[i] < wantNums[i]
		}
	}
	if gotPre != "" && wantPre == "" {
		return true
	}
	if gotPre != "" && wantPre != "" {
		return gotPre < wantPre
	}
	return false
}
