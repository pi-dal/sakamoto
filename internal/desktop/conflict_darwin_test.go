//go:build darwin

package desktop

import (
	"context"
	"sync/atomic"
	"testing"
	"time"
)

func TestUtunConflictCacheSkipsScutilUntilUtunOrTTLExpires(t *testing.T) {
	cache := utunConflictCache{ttl: 30 * time.Second}
	var probes atomic.Int32
	utun := "utun0:1:fe80::1"
	conflict := false
	now := time.Now()

	checkAt := func(ts time.Time) bool {
		return cache.check(context.Background(), ts, func() string { return utun }, func(context.Context) bool {
			probes.Add(1)
			return conflict
		})
	}

	if checkAt(now) {
		t.Fatal("expected initial conflict=false")
	}
	for i := 1; i <= 10; i++ {
		if checkAt(now.Add(time.Duration(i*2) * time.Second)) {
			t.Fatal("expected cached conflict=false")
		}
	}
	if got := probes.Load(); got != 1 {
		t.Fatalf("10 steady 2s ticks spawned %d scutil probes; want 1", got)
	}

	// A new utun appearing invalidates the cache immediately before 30s TTL expires.
	utun = "utun0:1:fe80::1|utun6:1:198.18.0.1"
	conflict = true
	if !checkAt(now.Add(22 * time.Second)) {
		t.Fatal("expected conflict=true immediately after utun change")
	}
	if got := probes.Load(); got != 2 {
		t.Fatalf("expected 2 probes after utun change, got %d", got)
	}
}
