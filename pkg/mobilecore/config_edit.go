package mobilecore

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

type proxyChainState struct {
	Enabled  bool   `json:"enabled"`
	Upstream string `json:"upstream"`
	Exit     string `json:"exit"`
}

type nodeLinkEndpoint struct {
	Remark  string `json:"remark"`
	Server  string `json:"server"`
	Port    int    `json:"port"`
	HasPort bool   `json:"has_port"`
}

var supportedNodeSchemes = map[string]bool{
	"vless":     true,
	"vmess":     true,
	"trojan":    true,
	"ss":        true,
	"ssr":       true,
	"hysteria":  true,
	"hysteria2": true,
	"hy2":       true,
	"tuic":      true,
	"socks":     true,
	"socks5":    true,
	"wireguard": true,
	"anytls":    true,
	"naive":     true,
	"ssh":       true,
}

var base64AuthoritySchemes = map[string]bool{
	"vmess":  true,
	"vless":  true,
	"socks":  true,
	"socks5": true,
	"ss":     true,
}

// ImportedProxyChainJSON inspects a generated sing-box config JSON for an
// active detour chain on the primary proxy exit outbound. Returns "" (empty
// string, nil error) when no active chain is present, or a JSON object
// {"enabled":true,"upstream":"...","exit":"..."}.
func ImportedProxyChainJSON(configJSON string) (string, error) {
	root, err := decodeJSONObject(configJSON)
	if err != nil {
		return "", err
	}
	chain := detectImportedProxyChain(root)
	if chain == nil {
		return "", nil
	}
	return encodeJSONCompact(chain)
}

// UnchainConfigJSON reverses an imported proxy chain, removing detour on the
// chain exit and rewriting route references and DNS server detours back to the
// chain upstream. When no active chain is detected, validates and returns
// configJSON unchanged.
func UnchainConfigJSON(configJSON string) (string, error) {
	root, err := decodeJSONObject(configJSON)
	if err != nil {
		return "", err
	}
	chain := detectImportedProxyChain(root)
	if chain == nil {
		return configJSON, nil
	}
	outbounds, ok := objectSlice(root["outbounds"])
	if !ok {
		return configJSON, nil
	}
	for _, row := range outbounds {
		if tag, _ := row["tag"].(string); tag == chain.Exit {
			delete(row, "detour")
		}
	}
	root["outbounds"] = outbounds
	fromSet := map[string]bool{chain.Exit: true}
	if route, ok := root["route"].(map[string]any); ok {
		rewriteRouteMap(route, fromSet, chain.Upstream)
	}
	rewriteDNSDetour(root, fromSet, chain.Upstream)
	return encodeJSONCompact(root)
}

// ApplyProxyChainJSON configures exit to dial through upstream, prunes exit and
// any emptied groups from group memberships (repairing defaults), validates a
// cycle-free outbound/endpoint graph, and rewrites route and DNS server detours
// from {"MainProxy", upstream} to exit.
func ApplyProxyChainJSON(configJSON, upstream, exit string) (string, error) {
	root, err := decodeJSONObject(configJSON)
	if err != nil {
		return "", err
	}
	outbounds, ok := objectSlice(root["outbounds"])
	if !ok {
		return "", errors.New("config outbounds must be a list of objects")
	}

	exitIdx := -1
	hasUpstream := false
	for i, row := range outbounds {
		tag, _ := row["tag"].(string)
		kind, _ := row["type"].(string)
		if exitIdx < 0 && exit != "" && tag == exit && isChainableOutbound(row) {
			exitIdx = i
		}
		if upstream != "" && tag == upstream && kind != "direct" && kind != "block" && kind != "dns" {
			hasUpstream = true
		}
	}
	if exitIdx < 0 || upstream == exit || !hasUpstream {
		return "", errors.New("choose an existing upstream and leaf proxy exit for the proxy chain")
	}

	outbounds[exitIdx]["detour"] = upstream
	removed := map[string]bool{exit: true}
	for changed := true; changed; {
		changed = false
		for _, row := range outbounds {
			members, ok := stringSlice(row["outbounds"])
			if !ok {
				continue
			}
			remaining := make([]string, 0, len(members))
			for _, member := range members {
				if !removed[member] {
					remaining = append(remaining, member)
				}
			}
			row["outbounds"] = remaining
			if len(remaining) == 0 {
				if tag, _ := row["tag"].(string); tag != "" && !removed[tag] {
					removed[tag] = true
					changed = true
				}
			} else if def, hasDefault := row["default"].(string); hasDefault && !slices.Contains(remaining, def) {
				row["default"] = remaining[0]
			}
		}
	}
	if removed[upstream] {
		return "", errors.New("the chain needs an upstream node other than its exit")
	}

	kept := make([]map[string]any, 0, len(outbounds))
	for _, row := range outbounds {
		tag, _ := row["tag"].(string)
		if tag != exit && removed[tag] {
			continue
		}
		kept = append(kept, row)
	}

	var endpoints []map[string]any
	if rawEndpoints, exists := root["endpoints"]; exists && rawEndpoints != nil {
		endpoints, ok = objectSlice(rawEndpoints)
		if !ok {
			return "", errors.New("config endpoints must be a list of objects")
		}
	}

	if err := validateOutboundGraph(kept, endpoints); err != nil {
		return "", err
	}

	root["outbounds"] = kept
	fromSet := map[string]bool{"MainProxy": true, upstream: true}
	if route, ok := root["route"].(map[string]any); ok {
		rewriteRouteMap(route, fromSet, exit)
	}
	rewriteDNSDetour(root, fromSet, exit)
	return encodeJSONCompact(root)
}

// InspectNodeLinkJSON parses a vmess:// JSON or URL-based share link and
// returns a credential-free JSON summary:
// {"remark":"...","server":"...","port":443,"has_port":true}.
// Links carrying an mport= port range report {"port":0,"has_port":false}.
func InspectNodeLinkJSON(raw string) (string, error) {
	if m, ok := parseVMessJSONLink(raw); ok {
		host, _ := m["add"].(string)
		remark, _ := m["ps"].(string)
		if remark == "" {
			remark = host
		}
		port := parseVMessPort(m["port"])
		return encodeJSONCompact(nodeLinkEndpoint{
			Remark:  remark,
			Server:  host,
			Port:    port,
			HasPort: true,
		})
	}

	u, err := parseNodeLinkURL(raw)
	if err != nil {
		return "", err
	}
	host := u.Hostname()
	q := u.Query()
	remark := u.Fragment
	if remark == "" {
		remark = q.Get("remarks")
	}
	if remark == "" {
		remark = host
	}
	if q.Get("mport") != "" {
		return encodeJSONCompact(nodeLinkEndpoint{
			Remark:  remark,
			Server:  host,
			Port:    0,
			HasPort: false,
		})
	}
	port := defaultSchemePort(u.Scheme)
	if rawPort := u.Port(); rawPort != "" {
		parsed, err := strconv.Atoi(rawPort)
		if err != nil || parsed < 1 || parsed > 65535 {
			return "", errors.New("this node has an invalid port")
		}
		port = parsed
	}
	return encodeJSONCompact(nodeLinkEndpoint{
		Remark:  remark,
		Server:  host,
		Port:    port,
		HasPort: true,
	})
}

// UpdateNodeLink updates remark, server, and optionally port (> 0) on a vmess://
// JSON or URL-based share link while preserving credentials and query options.
// When port <= 0, any existing port is preserved without adding or overriding one.
func UpdateNodeLink(raw, remark, server string, port int) (string, error) {
	name := strings.TrimSpace(remark)
	host := strings.TrimSpace(server)
	if name == "" || containsControlNewline(name) ||
		host == "" || containsWhitespace(host) ||
		strings.Contains(host, "://") || strings.Contains(host, "/") {
		return "", errors.New("enter a remark and an IP address or hostname")
	}
	if port > 65535 {
		return "", errors.New("port must be 1–65535")
	}
	bareHost, err := normalizeNodeHost(host)
	if err != nil {
		return "", err
	}

	if m, ok := parseVMessJSONLink(raw); ok {
		m["ps"] = name
		m["add"] = bareHost
		if port > 0 {
			m["port"] = strconv.Itoa(port)
		}
		encoded, err := encodeJSONCompact(m)
		if err != nil {
			return "", err
		}
		return "vmess://" + base64.StdEncoding.EncodeToString([]byte(encoded)), nil
	}

	u, err := parseNodeLinkURL(raw)
	if err != nil {
		return "", err
	}
	targetPort := u.Port()
	if port > 0 {
		targetPort = strconv.Itoa(port)
	}
	if targetPort != "" {
		u.Host = net.JoinHostPort(bareHost, targetPort)
	} else if strings.Contains(bareHost, ":") {
		u.Host = "[" + bareHost + "]"
	} else {
		u.Host = bareHost
	}
	u.Fragment = name
	u.RawFragment = ""
	return u.String(), nil
}

// ApplyGroupSelectionJSON sets a selector outbound's "default" field to
// selectedTag after verifying groupTag is a selector and selectedTag is a
// member of its outbounds list.
func ApplyGroupSelectionJSON(configJSON, groupTag, selectedTag string) (string, error) {
	root, err := decodeJSONObject(configJSON)
	if err != nil {
		return "", err
	}
	outbounds, ok := objectSlice(root["outbounds"])
	if !ok {
		return "", errors.New("config outbounds must be a list of objects")
	}
	for _, row := range outbounds {
		if tag, _ := row["tag"].(string); tag != groupTag || groupTag == "" {
			continue
		}
		if kind, _ := row["type"].(string); kind != "selector" {
			return "", errors.New("automatic groups choose by latency")
		}
		members, ok := stringSlice(row["outbounds"])
		if !ok || selectedTag == "" || !slices.Contains(members, selectedTag) {
			return "", errors.New("node is not a member of this group")
		}
		row["default"] = selectedTag
		root["outbounds"] = outbounds
		return encodeJSONCompact(root)
	}
	return "", errors.New("group no longer exists")
}

func isChainableOutbound(row map[string]any) bool {
	kind, ok := row["type"].(string)
	if !ok || kind == "" {
		return false
	}
	switch kind {
	case "selector", "urltest", "direct", "block", "dns":
		return false
	default:
		return true
	}
}

func detectImportedProxyChain(root map[string]any) *proxyChainState {
	outbounds, ok := objectSlice(root["outbounds"])
	if !ok {
		return nil
	}
	route, _ := root["route"].(map[string]any)
	proxyTag := ""
	if route != nil {
		if rules, ok := objectSlice(route["rules"]); ok {
			for _, rule := range rules {
				ruleSet, hasRuleSet := stringSlice(rule["rule_set"])
				clashMode, _ := rule["clash_mode"].(string)
				if (hasRuleSet && len(ruleSet) == 1 && ruleSet[0] == "rs-proxy") || strings.EqualFold(clashMode, "global") {
					if outbound, _ := rule["outbound"].(string); outbound != "" {
						proxyTag = outbound
					}
					break
				}
			}
		}
		if proxyTag == "" {
			proxyTag, _ = route["final"].(string)
		}
	}
	if proxyTag == "" {
		return nil
	}
	for _, row := range outbounds {
		tag, _ := row["tag"].(string)
		if tag == proxyTag && isChainableOutbound(row) {
			if upstream, _ := row["detour"].(string); upstream != "" {
				return &proxyChainState{Enabled: true, Upstream: upstream, Exit: tag}
			}
			return nil
		}
	}
	return nil
}

func validateOutboundGraph(outbounds, endpoints []map[string]any) error {
	graph := make(map[string][]string, len(outbounds)+len(endpoints))
	order := make([]string, 0, len(outbounds)+len(endpoints))
	for _, rows := range [][]map[string]any{outbounds, endpoints} {
		for _, row := range rows {
			tag, _ := row["tag"].(string)
			if tag == "" {
				return errors.New("proxy chain requires unique outbound tags")
			}
			if _, exists := graph[tag]; exists {
				return errors.New("proxy chain requires unique outbound tags")
			}
			var deps []string
			if members, ok := stringSlice(row["outbounds"]); ok {
				deps = append(deps, members...)
			}
			if detour, _ := row["detour"].(string); detour != "" {
				deps = append(deps, detour)
			}
			graph[tag] = deps
			order = append(order, tag)
		}
	}
	visiting := make(map[string]bool, len(order))
	visited := make(map[string]bool, len(order))
	var visit func(string) error
	visit = func(tag string) error {
		if visiting[tag] {
			return errors.New("this proxy chain creates a routing cycle")
		}
		if visited[tag] {
			return nil
		}
		deps, ok := graph[tag]
		if !ok {
			return fmt.Errorf("proxy chain references a missing outbound: %s", tag)
		}
		visiting[tag] = true
		for _, dep := range deps {
			if err := visit(dep); err != nil {
				return err
			}
		}
		delete(visiting, tag)
		visited[tag] = true
		return nil
	}
	for _, tag := range order {
		if err := visit(tag); err != nil {
			return err
		}
	}
	return nil
}

func rewriteRouteMap(route map[string]any, from map[string]bool, to string) {
	if route == nil {
		return
	}
	for _, key := range []string{"outbound", "final"} {
		if tag, ok := route[key].(string); ok && from[tag] {
			route[key] = to
		}
	}
	if rules, ok := objectSlice(route["rules"]); ok {
		for _, rule := range rules {
			rewriteRouteMap(rule, from, to)
		}
		route["rules"] = rules
	}
}

func rewriteDNSDetour(root map[string]any, from map[string]bool, to string) {
	dns, ok := root["dns"].(map[string]any)
	if !ok || dns == nil {
		return
	}
	servers, ok := objectSlice(dns["servers"])
	if !ok {
		return
	}
	for _, server := range servers {
		if detour, ok := server["detour"].(string); ok && from[detour] {
			server["detour"] = to
		}
	}
	dns["servers"] = servers
}

func parseVMessJSONLink(raw string) (map[string]any, bool) {
	if len(raw) < 8 || !strings.EqualFold(raw[:8], "vmess://") {
		return nil, false
	}
	decoded, err := decodeBase64Flexible(raw[8:])
	if err != nil {
		return nil, false
	}
	m, err := decodeJSONObject(string(decoded))
	if err != nil {
		return nil, false
	}
	add, ok := m["add"].(string)
	if !ok || add == "" {
		return nil, false
	}
	return m, true
}

func parseVMessPort(raw any) int {
	switch v := raw.(type) {
	case json.Number:
		if n, err := strconv.Atoi(v.String()); err == nil && n > 0 && n <= 65535 {
			return n
		}
	case string:
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil && n > 0 && n <= 65535 {
			return n
		}
	}
	return 443
}

func parseNodeLinkURL(raw string) (*url.URL, error) {
	if raw == "" || strings.ContainsAny(raw, "\r\n\x00") {
		return nil, errors.New("this node could not be opened")
	}
	schemeRaw, rest, found := strings.Cut(raw, "://")
	if !found || schemeRaw == "" {
		return nil, errors.New("this node could not be opened")
	}
	scheme := strings.ToLower(schemeRaw)
	if !supportedNodeSchemes[scheme] {
		return nil, fmt.Errorf("unsupported node link scheme %q", schemeRaw)
	}

	if base64AuthoritySchemes[scheme] {
		authority, suffix := splitAuthorityAndSuffix(rest)
		if !strings.Contains(authority, "@") {
			if dec, err := decodeBase64Flexible(strings.TrimSuffix(authority, "/")); err == nil &&
				utf8.Valid(dec) && strings.Contains(string(dec), "@") {
				if expanded, err := url.Parse(schemeRaw + "://" + string(dec) + suffix); err == nil && expanded.Hostname() != "" {
					if err := validateParsedURLPort(expanded); err != nil {
						return nil, err
					}
					return expanded, nil
				}
			}
		}
	}

	u, err := url.Parse(raw)
	if err != nil {
		return nil, errors.New("this node could not be opened")
	}
	if scheme == "vmess" && u.User == nil {
		return nil, errors.New("invalid VMess link")
	}
	if u.Hostname() == "" {
		return nil, errors.New("this node is missing its server")
	}
	if err := validateParsedURLPort(u); err != nil {
		return nil, err
	}
	return u, nil
}

func validateParsedURLPort(u *url.URL) error {
	rawPort := u.Port()
	if rawPort == "" {
		return nil
	}
	p, err := strconv.Atoi(rawPort)
	if err != nil || p < 1 || p > 65535 {
		return errors.New("this node has an invalid port")
	}
	return nil
}

func splitAuthorityAndSuffix(rest string) (string, string) {
	idx := strings.IndexAny(rest, "?#")
	if idx < 0 {
		return rest, ""
	}
	return rest[:idx], rest[idx:]
}

func defaultSchemePort(scheme string) int {
	switch strings.ToLower(scheme) {
	case "socks", "socks5":
		return 1080
	default:
		return 443
	}
}

func normalizeNodeHost(host string) (string, error) {
	if strings.HasPrefix(host, "[") || strings.HasSuffix(host, "]") {
		if !strings.HasPrefix(host, "[") || !strings.HasSuffix(host, "]") {
			return "", errors.New("enter a valid IP address or hostname")
		}
		inner := host[1 : len(host)-1]
		addr, err := netip.ParseAddr(inner)
		if err != nil || !addr.Is6() {
			return "", errors.New("enter a valid IP address or hostname")
		}
		return inner, nil
	}
	if strings.Contains(host, ":") {
		addr, err := netip.ParseAddr(host)
		if err != nil || !addr.Is6() {
			return "", errors.New("enter a valid IP address or hostname")
		}
	}
	return host, nil
}

func decodeBase64Flexible(s string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		if b, err := enc.DecodeString(s); err == nil {
			return b, nil
		}
	}
	return nil, errors.New("invalid base64 payload")
}

func containsControlNewline(s string) bool {
	return strings.ContainsAny(s, "\r\n\x00\u0085\u2028\u2029")
}

func containsWhitespace(s string) bool {
	return strings.IndexFunc(s, unicode.IsSpace) >= 0
}

func decodeJSONObject(raw string) (map[string]any, error) {
	dec := json.NewDecoder(strings.NewReader(raw))
	dec.UseNumber()
	var root map[string]any
	if err := dec.Decode(&root); err != nil {
		return nil, fmt.Errorf("invalid configuration JSON: %w", err)
	}
	if root == nil {
		return nil, errors.New("configuration JSON must be an object")
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return nil, errors.New("invalid configuration JSON: trailing content")
	}
	return root, nil
}

func encodeJSONCompact(v any) (string, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "", err
	}
	return strings.TrimSuffix(buf.String(), "\n"), nil
}

func objectSlice(raw any) ([]map[string]any, bool) {
	switch items := raw.(type) {
	case []map[string]any:
		return items, true
	case []any:
		out := make([]map[string]any, 0, len(items))
		for _, item := range items {
			m, ok := item.(map[string]any)
			if !ok {
				return nil, false
			}
			out = append(out, m)
		}
		return out, true
	default:
		return nil, false
	}
}

func stringSlice(raw any) ([]string, bool) {
	switch items := raw.(type) {
	case []string:
		return items, true
	case []any:
		out := make([]string, 0, len(items))
		for _, item := range items {
			s, ok := item.(string)
			if !ok {
				return nil, false
			}
			out = append(out, s)
		}
		return out, true
	default:
		return nil, false
	}
}
