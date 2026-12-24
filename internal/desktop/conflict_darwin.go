//go:build darwin

package desktop

import (
	"context"
	"fmt"
	"net"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"
)

// ShadowrocketConnected only observes conflicts; the supervisor enforces them.
func ShadowrocketConnected(ctx context.Context) bool {
	out, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--nc", "list").Output()
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(out), "\n") {
		if strings.Contains(line, "(Connected)") && strings.Contains(line, "com.liguangming.Shadowrocket") {
			return true
		}
	}
	return false
}

type utunConflictCache struct {
	mu        sync.Mutex
	valid     bool
	value     bool
	utunSig   string
	checkedAt time.Time
	ttl       time.Duration
}

func (c *utunConflictCache) check(ctx context.Context, now time.Time, utunFn func() string, probeFn func(context.Context) bool) bool {
	sig := ""
	if utunFn != nil {
		sig = utunFn()
	}
	ttl := c.ttl
	if ttl <= 0 {
		ttl = conflictCacheTTL
	}
	c.mu.Lock()
	if c.valid && sig != "" && sig == c.utunSig && now.Sub(c.checkedAt) < ttl {
		val := c.value
		c.mu.Unlock()
		return val
	}
	c.mu.Unlock()

	val := probeFn(ctx)
	if ctx.Err() == nil {
		c.mu.Lock()
		c.valid = true
		c.value = val
		c.utunSig = sig
		c.checkedAt = now
		c.mu.Unlock()
	}
	return val
}

func currentUtunSignature() string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}
	var entries []string
	for _, iface := range ifaces {
		if !strings.HasPrefix(iface.Name, "utun") {
			continue
		}
		addrs, err := iface.Addrs()
		var addrList []string
		if err == nil {
			for _, a := range addrs {
				addrList = append(addrList, a.String())
			}
			sort.Strings(addrList)
		}
		entries = append(entries, fmt.Sprintf("%s:%d:%s", iface.Name, iface.Flags, strings.Join(addrList, ",")))
	}
	sort.Strings(entries)
	return strings.Join(entries, "|")
}

var sharedConflictCache = utunConflictCache{ttl: conflictCacheTTL}

// ShadowrocketConnectedCached avoids spawning /usr/sbin/scutil every 2s in UI
// pollers while invalidating immediately when active utun interfaces change.
func ShadowrocketConnectedCached(ctx context.Context) bool {
	return sharedConflictCache.check(ctx, time.Now(), currentUtunSignature, ShadowrocketConnected)
}
