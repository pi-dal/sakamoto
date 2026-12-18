package experiment

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

const directProbeTag = "learning-direct"
const proxyProbeTag = "learning-proxy"
const routeProbeTag = "learning-route"
const probeUser = "sakamoto-learning"

// Candidate contains observed fallback traffic, never a URL or app credentials.
type Candidate struct {
	Domain   string `json:"domain"`
	Port     string `json:"port"`
	Failures int    `json:"failures"`
	Required int    `json:"required"`
	Reason   string `json:"reason"`
}

type ProbeResult struct {
	HTTPStatus int    `json:"http_status,omitempty"`
	Reachable  bool   `json:"reachable"`
	Error      string `json:"error,omitempty"`
}

type probeConfig struct {
	Inbounds []struct {
		Type, Tag, Listen string
		Port              int `json:"listen_port"`
		Users             []struct{ Username, Password string }
	} `json:"inbounds"`
	Route struct {
		Rules []struct {
			Inbound          []string
			Mode             string `json:"clash_mode"`
			Action, Outbound string
		}
	} `json:"route"`
}

func (pc *probeConfig) urlFor(raw []byte, tag, cachedOutbound string) (*url.URL, error) {
	expected := "direct"
	if tag == proxyProbeTag {
		if cachedOutbound != "" {
			expected = cachedOutbound
		} else {
			var err error
			expected, err = ProxyOutbound(raw)
			if err != nil {
				return nil, err
			}
		}
	}
	return pc.urlForExpected(tag, expected)
}

func (pc *probeConfig) urlForExpected(tag, expected string) (*url.URL, error) {
	for _, in := range pc.Inbounds {
		if in.Tag != tag {
			continue
		}
		if in.Type != "mixed" || in.Listen != "127.0.0.1" || in.Port < 1 || in.Port > 65535 || len(in.Users) != 1 || in.Users[0].Username != probeUser || len(in.Users[0].Password) < 32 {
			break
		}
		endpoint := &url.URL{Scheme: "socks5h", Host: net.JoinHostPort(in.Listen, strconv.Itoa(in.Port)), User: url.UserPassword(probeUser, in.Users[0].Password)}
		if tag == routeProbeTag {
			return endpoint, nil
		}
		for i, r := range pc.Route.Rules {
			if len(r.Inbound) == 1 && r.Inbound[0] == tag && r.Action == "route" && r.Outbound == expected {
				if tag == directProbeTag {
					if r.Mode != "Rule" || i+1 == len(pc.Route.Rules) {
						break
					}
					deny := pc.Route.Rules[i+1]
					if len(deny.Inbound) != 1 || deny.Inbound[0] != tag || deny.Action != "reject" || deny.Mode != "" {
						break
					}
				}
				return endpoint, nil
			}
		}
	}
	return nil, fmt.Errorf("private learning listener %s is unavailable; regenerate the core configuration", tag)
}

func parseProbeConfigMap(data map[string]any) (probeConfig, bool) {
	var pc probeConfig
	inbounds, ok := toAnySlice(data["inbounds"])
	if !ok {
		return pc, false
	}
	for _, item := range inbounds {
		m, ok := item.(map[string]any)
		if !ok {
			if item != nil {
				return pc, false
			}
			continue
		}
		typ, _ := m["type"].(string)
		tag, _ := m["tag"].(string)
		listen, _ := m["listen"].(string)
		port := 0
		if rawPort, exists := m["listen_port"]; exists && rawPort != nil {
			var valid bool
			port, valid = intFromAny(rawPort)
			if !valid {
				return pc, false
			}
		}
		users, ok := parseProbeUsers(m["users"])
		if !ok {
			return pc, false
		}
		pc.Inbounds = append(pc.Inbounds, struct {
			Type, Tag, Listen string
			Port              int `json:"listen_port"`
			Users             []struct{ Username, Password string }
		}{Type: typ, Tag: tag, Listen: listen, Port: port, Users: users})
	}
	route, _ := data["route"].(map[string]any)
	rules, ok := toAnySlice(route["rules"])
	if !ok {
		return pc, false
	}
	for _, item := range rules {
		m, ok := item.(map[string]any)
		if !ok {
			if item != nil {
				return pc, false
			}
			continue
		}
		var inbound []string
		if rawIn, exists := m["inbound"]; exists && rawIn != nil {
			inbound, ok = toStringSlice(rawIn)
			if !ok {
				return pc, false
			}
		}
		mode, _ := m["clash_mode"].(string)
		action, _ := m["action"].(string)
		outbound, _ := m["outbound"].(string)
		pc.Route.Rules = append(pc.Route.Rules, struct {
			Inbound          []string
			Mode             string `json:"clash_mode"`
			Action, Outbound string
		}{Inbound: inbound, Mode: mode, Action: action, Outbound: outbound})
	}
	return pc, true
}

func parseProbeUsers(v any) ([]struct{ Username, Password string }, bool) {
	if v == nil {
		return nil, true
	}
	var out []struct{ Username, Password string }
	switch s := v.(type) {
	case []map[string]string:
		for _, u := range s {
			out = append(out, struct{ Username, Password string }{u["username"], u["password"]})
		}
		return out, true
	case []map[string]any:
		for _, u := range s {
			user, _ := u["username"].(string)
			pass, _ := u["password"].(string)
			out = append(out, struct{ Username, Password string }{user, pass})
		}
		return out, true
	case []any:
		for _, item := range s {
			u, ok := item.(map[string]any)
			if !ok {
				if item == nil {
					out = append(out, struct{ Username, Password string }{})
					continue
				}
				return nil, false
			}
			user, _ := u["username"].(string)
			pass, _ := u["password"].(string)
			out = append(out, struct{ Username, Password string }{user, pass})
		}
		return out, true
	default:
		return nil, false
	}
}

// PrepareProbe adds private authenticated ingress for comparing the exact
// configured exits without changing routes for ordinary application traffic.
// Existing valid listeners are reused across generation and restarts.
func PrepareProbe(raw []byte) ([]byte, error) {
	data, err := decodeJSONMap(raw)
	if err != nil {
		return nil, err
	}
	if err := PrepareProbeMap(data); err != nil {
		return nil, err
	}
	return json.MarshalIndent(data, "", "  ")
}

// PrepareProbeMap mutates an in-memory sing-box configuration map to add the
// private authenticated ingress listeners and rules for origin verification.
func PrepareProbeMap(data map[string]any) error {
	route, ok := data["route"].(map[string]any)
	if !ok {
		return fmt.Errorf("missing route")
	}
	outbound, err := ProxyOutboundMap(data)
	if err != nil {
		return err
	}
	pc, pcValid := parseProbeConfigMap(data)
	inbounds, _ := toAnySlice(data["inbounds"])
	rules, _ := toAnySlice(route["rules"])
	for _, tag := range []string{directProbeTag, proxyProbeTag, routeProbeTag} {
		expected := "direct"
		if tag == proxyProbeTag {
			expected = outbound
		}
		if pcValid {
			if _, err := pc.urlForExpected(tag, expected); err == nil {
				continue
			}
		}
		inbounds, rules, err = addProbeListener(inbounds, rules, tag, expected)
		if err != nil {
			return err
		}
	}
	data["inbounds"] = inbounds
	route["rules"] = rules
	return nil
}

func addProbeListener(inbounds, rules []any, tag, expected string) ([]any, []any, error) {
	// Never silently take over an unrelated listener using a reserved tag.
	for _, v := range inbounds {
		if m, ok := v.(map[string]any); ok && m["tag"] == tag {
			return nil, nil, fmt.Errorf("invalid reserved listener %s", tag)
		}
	}
	port, secret, err := allocateProbeCredentials()
	if err != nil {
		return nil, nil, err
	}
	inbounds = append(inbounds, map[string]any{
		"type":        "mixed",
		"tag":         tag,
		"listen":      "127.0.0.1",
		"listen_port": port,
		"users":       []any{map[string]any{"username": probeUser, "password": secret}},
	})
	if tag != routeProbeTag {
		rules = insertProbeRouteRules(rules, tag, expected)
	}
	return inbounds, rules, nil
}

func allocateProbeCredentials() (int, string, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, "", err
	}
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		return 0, "", err
	}
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		return 0, "", err
	}
	return port, hex.EncodeToString(secret), nil
}

func insertProbeRouteRules(rules []any, tag, expected string) []any {
	at := 0
	if len(rules) > 0 {
		first, _ := rules[0].(map[string]any)
		if first["action"] == "hijack-dns" {
			at = 1
		}
	}
	allow := map[string]any{"inbound": []string{tag}, "action": "route", "outbound": expected}
	insert := []any{allow}
	if tag == directProbeTag {
		allow["clash_mode"] = "Rule"
		insert = append(insert, map[string]any{"inbound": []string{tag}, "action": "reject"})
	}
	return append(rules[:at:at], append(insert, rules[at:]...)...)
}

// ProbeReady requires both private listeners and their matching routes.
func ProbeReady(raw []byte) bool {
	var pc probeConfig
	if err := json.Unmarshal(raw, &pc); err != nil {
		return false
	}
	outbound, _ := ProxyOutbound(raw)
	for _, tag := range []string{directProbeTag, proxyProbeTag, routeProbeTag} {
		if _, err := pc.urlFor(raw, tag, outbound); err != nil {
			return false
		}
	}
	return true
}

func probeURL(raw []byte, tag string) (*url.URL, error) {
	var pc probeConfig
	if err := json.Unmarshal(raw, &pc); err != nil {
		return nil, err
	}
	return pc.urlFor(raw, tag, "")
}

// Probe checks only an origin HEAD response. It deliberately rejects denials,
// rate limits and server errors, and never follows redirects to another host.
func Probe(ctx context.Context, raw []byte, c Candidate, viaProxy bool) ProbeResult {
	tag := directProbeTag
	if viaProxy {
		tag = proxyProbeTag
	}
	return probeOrigin(ctx, raw, c, tag)
}

// ProbeRoute verifies the installed ordinary route, including rule precedence.
func ProbeRoute(ctx context.Context, raw []byte, c Candidate) ProbeResult {
	return probeOrigin(ctx, raw, c, routeProbeTag)
}

func probeOrigin(ctx context.Context, raw []byte, c Candidate, tag string) ProbeResult {
	if Domain(c.Domain) != c.Domain || (c.Port != "80" && c.Port != "443") {
		return ProbeResult{Error: "only observed HTTP(S) destinations on ports 80/443 can be verified"}
	}
	endpoint, err := probeURL(raw, tag)
	if err != nil {
		return ProbeResult{Error: err.Error()}
	}
	scheme := "http"
	if c.Port == "443" {
		scheme = "https"
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodHead, scheme+"://"+net.JoinHostPort(c.Domain, c.Port)+"/", nil)
	if err != nil {
		return ProbeResult{Error: "invalid observed destination"}
	}
	transport := &http.Transport{Proxy: http.ProxyURL(endpoint), DialContext: (&net.Dialer{Timeout: 6 * time.Second}).DialContext, DisableKeepAlives: true, MaxResponseHeaderBytes: 32 << 10, TLSHandshakeTimeout: 6 * time.Second, ResponseHeaderTimeout: 6 * time.Second}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Do(request)
	if err != nil {
		// Do not persist transport errors containing private probe credentials.
		if ctx.Err() != nil {
			return ProbeResult{Error: "verification canceled"}
		}
		return ProbeResult{Error: "origin request failed (connection, TLS or response timeout)"}
	}
	_ = response.Body.Close()
	code := response.StatusCode
	ok := (code >= 200 && code < 400) || code == 401 || code == 404 || code == 405
	result := ProbeResult{HTTPStatus: code, Reachable: ok}
	if !ok {
		result.Error = fmt.Sprintf("origin returned HTTP %d", code)
	}
	return result
}
