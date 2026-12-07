package experiment

import (
	"net"
	"regexp"
	"strings"
	"time"

	"github.com/sagernet/sing-box/daemon"
)

// sing-box 1.14 connection events omit failures. Correlate its error log with
// an observed TCP connection that had no matching route rule (route.final).
// Never infer a failure merely from zero traffic or a closed connection.
var directFailure = regexp.MustCompile(`(?i)connection: open connection to ([a-z0-9.-]+):(\d+) using outbound/direct\[direct\]:.*dial tcp .*i/o timeout`)
var directConnection = regexp.MustCompile(`(?i)connection: open connection to ([a-z0-9.-]+):(\d+) using outbound/direct\[direct\]`)

// Cloudflare's 1009 is the explicit country/region restriction. The text
// forms require a Cloudflare marker as well, avoiding generic HTTP 403s.
var cfRegionBlock = regexp.MustCompile(`(?i)(?:\b(?:error|code)\s*1009\b|\b1009\b.{0,80}(?:country|region)|cloudflare.{0,120}(?:country|region|error\s*1009)|(?:country|region).{0,120}(?:cloudflare|cf-ray))`)

type attempt struct {
	key, domain string
	seen        time.Time
}
type count struct {
	n           int
	first, last time.Time
}
type pendingFailure struct {
	message string
	seen    time.Time
}

type Tracker struct {
	active      map[string]attempt
	activeByKey map[string]map[string]struct{}
	counts      map[string]count
	threshold   int
	nextPrune   time.Time
	pending     map[string]pendingFailure
}

func NewTracker(threshold int) *Tracker {
	return &Tracker{
		active:      map[string]attempt{},
		activeByKey: map[string]map[string]struct{}{},
		counts:      map[string]count{},
		pending:     map[string]pendingFailure{},
		threshold:   threshold,
	}
}

func (t *Tracker) addActive(id string, a attempt) {
	if prev, ok := t.active[id]; ok {
		t.removeActiveKey(id, prev.key)
	}
	t.active[id] = a
	ids := t.activeByKey[a.key]
	if ids == nil {
		ids = map[string]struct{}{}
		t.activeByKey[a.key] = ids
	}
	ids[id] = struct{}{}
}

func (t *Tracker) removeActive(id string) {
	if a, ok := t.active[id]; ok {
		delete(t.active, id)
		t.removeActiveKey(id, a.key)
	}
}

func (t *Tracker) removeActiveKey(id, key string) {
	if ids := t.activeByKey[key]; ids != nil {
		delete(ids, id)
		if len(ids) == 0 {
			delete(t.activeByKey, key)
		}
	}
}

func (t *Tracker) consumeActiveByKey(key string, now time.Time) bool {
	ids := t.activeByKey[key]
	for id := range ids {
		a, ok := t.active[id]
		t.removeActive(id)
		if ok && now.Sub(a.seen) <= 2*time.Minute {
			return true
		}
	}
	return false
}

// prune bounds observed attempts even if no timeout error ever arrives.
func (t *Tracker) prune(now time.Time) {
	if now.Before(t.nextPrune) {
		return
	}
	t.nextPrune = now.Add(time.Second)
	for id, a := range t.active {
		if now.Sub(a.seen) > 2*time.Minute {
			t.removeActive(id)
		}
	}
	for key, failure := range t.pending {
		if now.Sub(failure.seen) > 2*time.Second {
			delete(t.pending, key)
		}
	}
	for domain, c := range t.counts {
		if now.Sub(c.first) >= 30*time.Minute {
			delete(t.counts, domain)
		}
	}
}

func (t *Tracker) Connection(ev *daemon.ConnectionEvent, now time.Time) {
	if ev == nil || ev.Connection == nil || ev.Type == daemon.ConnectionEventType_CONNECTION_EVENT_UPDATE {
		return
	}
	t.prune(now)
	c := ev.Connection
	if ev.Type == daemon.ConnectionEventType_CONNECTION_EVENT_CLOSED {
		if a, ok := t.active[ev.Id]; ok && c.DownlinkTotal > 0 {
			delete(t.counts, a.domain)
			delete(t.pending, a.key)
			t.removeActive(ev.Id) // A successful attempt must not match a later error.
		}
		// Keep closed attempts briefly: the error log can arrive after CLOSED.
		return
	}
	if ev.Type != daemon.ConnectionEventType_CONNECTION_EVENT_NEW || c.Network != "tcp" || c.Outbound != "direct" || c.Rule != "" {
		return
	}
	domain := Domain(c.Domain)
	if domain == "" {
		return
	}
	_, port, err := net.SplitHostPort(c.Destination)
	if err != nil || port == "" {
		return
	}
	if len(t.active) >= 4096 {
		return
	}
	t.addActive(ev.Id, attempt{key: domain + ":" + port, domain: domain, seen: now})
}

// CloudflareRegionBlock returns a direct hostname only for an explicit
// Cloudflare regional restriction, never for a generic 403 or challenge.
func (t *Tracker) CloudflareRegionBlock(log string, now time.Time, proxyHealthy bool) string {
	domain, _ := t.cloudflareRegionBlock(log, now, proxyHealthy)
	return domain
}

func (t *Tracker) cloudflareRegionBlock(log string, now time.Time, proxyHealthy bool) (string, string) {
	t.prune(now)
	if !proxyHealthy || !strings.Contains(log, "outbound/direct[direct]") || !cfRegionBlock.MatchString(log) {
		return "", ""
	}
	match := directConnection.FindStringSubmatch(log)
	if len(match) != 3 {
		return "", ""
	}
	domain := Domain(match[1])
	if domain == "" {
		return "", ""
	}
	if t.consumeActiveByKey(domain+":"+match[2], now) {
		return domain, match[2]
	}
	return "", ""
}

// Failure returns a newly learned domain only after spaced, independent
// direct timeouts. The caller must also establish a recent healthy proxy.
func (t *Tracker) Failure(log string, now time.Time, proxyHealthy bool) string {
	candidate, _, _ := t.observeFailure(directFailure, log, now, proxyHealthy)
	if candidate != nil && candidate.Failures >= t.threshold {
		delete(t.counts, candidate.Domain)
		return candidate.Domain
	}
	return ""
}

var directDialFailure = regexp.MustCompile(`(?i)connection: open connection to ([a-z0-9.-]+):(\d+) using outbound/direct\[direct\]:.*dial tcp .*(?:i/o timeout|connection refused|connection reset|network is unreachable|no route to host)`)

// ObserveFailure allows the desktop to corroborate one observed dial failure
// with a bounded direct/proxy comparison instead of waiting for user retries.
func (t *Tracker) ObserveFailure(log string, now time.Time, proxyHealthy bool) *Candidate {
	candidate, domain, port := t.observeFailure(directDialFailure, log, now, proxyHealthy)
	if candidate != nil || !proxyHealthy {
		return candidate
	}
	if domain != "" && port != "" && len(t.pending) < 256 {
		t.pending[domain+":"+port] = pendingFailure{message: log, seen: now}
	}
	return nil
}

// ObserveConnection tolerates the independent log/connection gRPC streams
// arriving in either order, but retains unmatched logs for only two seconds.
func (t *Tracker) ObserveConnection(ev *daemon.ConnectionEvent, now time.Time) *Candidate {
	t.Connection(ev, now)
	if ev == nil || ev.Connection == nil || ev.Type != daemon.ConnectionEventType_CONNECTION_EVENT_NEW {
		return nil
	}
	a, ok := t.active[ev.Id]
	if !ok {
		return nil
	}
	failure, ok := t.pending[a.key]
	if !ok {
		return nil
	}
	delete(t.pending, a.key)
	if now.Sub(failure.seen) > 2*time.Second {
		return nil
	}
	candidate, _, _ := t.observeFailure(directDialFailure, failure.message, now, true)
	return candidate
}

func (t *Tracker) observeFailure(pattern *regexp.Regexp, log string, now time.Time, proxyHealthy bool) (*Candidate, string, string) {
	t.prune(now)
	if !proxyHealthy || !strings.Contains(log, "outbound/direct[direct]") {
		return nil, "", ""
	}
	match := pattern.FindStringSubmatch(log)
	if len(match) != 3 {
		return nil, "", ""
	}
	domain := Domain(match[1])
	if domain == "" {
		return nil, "", ""
	}
	port := match[2]
	if !t.consumeActiveByKey(domain+":"+port, now) {
		return nil, domain, port
	}
	c := t.counts[domain]
	if c.first.IsZero() || now.Sub(c.first) >= 30*time.Minute {
		if len(t.counts) >= 1024 {
			return nil, domain, port
		}
		c = count{first: now}
	}
	if !c.last.IsZero() && now.Sub(c.last) < 10*time.Second {
		return nil, domain, port
	}
	c.n++
	c.last = now
	t.counts[domain] = c
	return &Candidate{Domain: domain, Port: port, Failures: c.n, Required: t.threshold, Reason: "observed unmatched direct TCP dial failure"}, domain, port
}

// ObserveRegionBlock retains the observed port for origin verification.
func (t *Tracker) ObserveRegionBlock(log string, now time.Time, proxyHealthy bool) *Candidate {
	domain, port := t.cloudflareRegionBlock(log, now, proxyHealthy)
	if domain == "" {
		return nil
	}
	return &Candidate{Domain: domain, Port: port, Failures: 1, Required: t.threshold, Reason: "explicit Cloudflare regional restriction on unmatched direct traffic"}
}

func (t *Tracker) Clear(domain string) { delete(t.counts, strings.ToLower(domain)) }
