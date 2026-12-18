// Package regionaldns builds exact-name DoH exceptions for queries captured by the core.
package regionaldns

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strings"
)

// Profile stays with the device configuration, outside portable rule sources.
// Empty domains disable the profile and allow endpoints to be staged first.
type Profile struct {
	Domains          string `json:"domains" yaml:"domains,omitempty"`
	ResolverIP       string `json:"resolver_ip" yaml:"resolver_ip,omitempty"`
	TLSName          string `json:"tls_name" yaml:"tls_name,omitempty"`
	Relay            string `json:"relay" yaml:"relay,omitempty"`
	RelayFingerprint string `json:"relay_fingerprint,omitempty" yaml:"relay_fingerprint,omitempty"`
}

// ResolverTag identifies the generated exact-domain evaluation rule in the running core.
const ResolverTag = "regional-protected-doh"

var hostLabel = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)

func hostname(s string) bool {
	labels := strings.Split(s, ".")
	if len(labels) < 2 || len(s) > 253 {
		return false
	}
	for _, label := range labels {
		if !hostLabel.MatchString(label) {
			return false
		}
	}
	return true
}

// These endpoint classes belong to other routing or test mechanisms.
var overlayRange = netip.MustParsePrefix("100.64.0.0/10")
var syntheticRange = netip.MustParsePrefix("198.18.0.0/15")

func publicLiteral(s string) bool {
	a, e := netip.ParseAddr(s)
	if e != nil {
		return false
	}
	a = a.Unmap()
	return a.IsGlobalUnicast() && !a.IsPrivate() && !overlayRange.Contains(a) && !syntheticRange.Contains(a)
}
func within(name, suffix string) bool {
	suffix = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(suffix)), ".")
	return name == suffix || strings.HasSuffix(name, "."+suffix)
}
func (p Profile) names(private []string) ([]string, error) {
	if !publicLiteral(p.ResolverIP) || !hostname(strings.ToLower(p.TLSName)) || p.Relay == "" {
		return nil, errors.New("regional DNS needs a literal public resolver address, TLS hostname and fixed relay")
	}
	reserved := append([]string{"ts.net", "local", "lan", "localhost", "localdomain", "internal", "home.arpa", "arpa", "onion"}, private...)
	var names []string
	seen := map[string]bool{}
	for _, item := range strings.Split(p.Domains, ",") {
		name := strings.ToLower(strings.TrimSpace(item))
		_, ipErr := netip.ParseAddr(name)
		if !hostname(name) || ipErr == nil {
			return nil, errors.New("use exact DNS hostnames separated by commas")
		}
		for _, s := range reserved {
			if within(name, s) {
				return nil, errors.New("private DNS names cannot use a regional resolver")
			}
		}
		if !seen[name] {
			names = append(names, name)
			seen[name] = true
		}
	}
	return names, nil
}
func (p Profile) Validate(private []string) error {
	if p.Domains == "" {
		return nil
	}
	_, e := p.names(private)
	return e
}

// ValidateOutbounds checks every dial target and binds the selected relay to its approval.
func (p Profile) ValidateOutbounds(outboundsJSON []byte) error {
	var outbounds []map[string]any
	dec := json.NewDecoder(bytes.NewReader(outboundsJSON))
	dec.UseNumber()
	if err := dec.Decode(&outbounds); err != nil {
		return errors.New("missing outbounds")
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return errors.New("missing outbounds")
	}
	return p.ValidateOutboundsMap(outbounds)
}

// ValidateOutboundsMap checks every in-memory outbound dial target and binds the
// selected relay to its approval without marshaling the full outbound list.
func (p Profile) ValidateOutboundsMap(outbounds []map[string]any) error {
	if err := p.ValidateLatencyURL(""); err != nil {
		return err
	}
	var relayNode map[string]any
	matched := 0
	for _, o := range outbounds {
		if err := p.validateOutboundEntry(o); err != nil {
			return err
		}
		tag, _ := o["tag"].(string)
		if tag != p.Relay {
			continue
		}
		matched++
		relayNode = o
		if err := validateRelayCandidate(o); err != nil {
			return err
		}
	}
	if matched != 1 {
		return errors.New("approved regional DNS relay is unavailable")
	}
	fingerprint, err := hashCanonicalOutbound(relayNode)
	if err != nil || fingerprint != p.RelayFingerprint {
		return errors.New("approve the current regional DNS relay endpoint before applying")
	}
	return nil
}

func (p Profile) validateOutboundEntry(o map[string]any) error {
	server, _ := o["server"].(string)
	if err := p.ValidateProxyHost(server); err != nil {
		return err
	}
	typ, _ := o["type"].(string)
	if typ == "hysteria2" {
		if realm, ok := o["realm"].(map[string]any); ok {
			if serverURL, _ := realm["server_url"].(string); serverURL != "" {
				servers, err := parseSTUNServers(realm["stun_servers"])
				if err != nil {
					return err
				}
				if err := p.ValidateRealm(serverURL, servers); err != nil {
					return err
				}
			}
		}
	}
	if typ == "urltest" {
		u, _ := o["url"].(string)
		if err := p.ValidateLatencyURL(u); err != nil {
			return err
		}
	}
	return nil
}

func parseSTUNServers(raw any) ([]string, error) {
	if raw == nil {
		return nil, nil
	}
	switch v := raw.(type) {
	case string:
		return []string{v}, nil
	case []string:
		return v, nil
	case []any:
		servers := make([]string, len(v))
		for i, item := range v {
			s, ok := item.(string)
			if !ok {
				return nil, errors.New("invalid Realm STUN server list")
			}
			servers[i] = s
		}
		return servers, nil
	default:
		return nil, errors.New("invalid Realm STUN server list")
	}
}

func validateRelayCandidate(o map[string]any) error {
	typ, _ := o["type"].(string)
	switch typ {
	case "trojan", "vless", "vmess", "hysteria2", "tuic":
	default:
		return errors.New("choose a fixed encrypted relay node")
	}
	server, _ := o["server"].(string)
	detour, _ := o["detour"].(string)
	tlsMap, _ := o["tls"].(map[string]any)
	enabled, _ := tlsMap["enabled"].(bool)
	insecure, _ := tlsMap["insecure"].(bool)
	if !publicLiteral(server) || !enabled || insecure || detour != "" {
		return errors.New("relay needs a literal public endpoint, verified TLS and no chained selector")
	}
	return nil
}

// ProtectsHost includes the absolute spelling of an exact DNS name.
func (p Profile) ProtectsHost(host string) bool {
	if p.Domains == "" {
		return false
	}
	host = strings.TrimSuffix(host, ".")
	for _, name := range strings.Split(p.Domains, ",") {
		if strings.EqualFold(strings.TrimSpace(name), host) {
			return true
		}
	}
	return false
}

// ValidateProxyHost checks the server name used to bootstrap an outbound.
func (p Profile) ValidateProxyHost(host string) error {
	if p.ProtectsHost(host) {
		return errors.New("a proxy endpoint overlaps a protected regional DNS name; use a literal endpoint")
	}
	return nil
}

// ValidateRealm checks the HTTPS rendezvous host and UDP discovery hosts.
func (p Profile) ValidateRealm(link string, servers []string) error {
	u, err := url.Parse(link)
	if err != nil || u.Hostname() == "" {
		return errors.New("invalid Realm server URL")
	}
	if err := p.ValidateProxyHost(u.Hostname()); err != nil {
		return err
	}
	for _, address := range servers {
		host, _, err := net.SplitHostPort(address)
		if err != nil {
			host = address
		}
		if err := p.ValidateProxyHost(host); err != nil {
			return err
		}
	}
	return nil
}

func (p Profile) validateEndpointsAny(raw any) error {
	if raw == nil {
		return nil
	}
	endpoints, ok := toMapSlice(raw)
	if !ok {
		return errors.New("invalid endpoints")
	}
	for _, endpoint := range endpoints {
		if endpoint["type"] != "wireguard" {
			continue
		}
		peers, ok := toMapSlice(endpoint["peers"])
		if !ok {
			return errors.New("invalid endpoints")
		}
		for _, peer := range peers {
			addr, _ := peer["address"].(string)
			if err := p.ValidateProxyHost(addr); err != nil {
				return err
			}
		}
	}
	return nil
}

// DefaultLatencyURL is also used by the pinned core for single-node and selector tests,
// even when every urltest group has its own URL.
const DefaultLatencyURL = "https://www.gstatic.com/generate_204"

func (p Profile) ValidateLatencyURL(link string) error {
	if link == "" {
		link = DefaultLatencyURL
	}
	u, err := url.Parse(link)
	if err != nil || u.Hostname() == "" || (u.Scheme != "https" && u.Scheme != "http") {
		return errors.New("latency test requires an HTTP or HTTPS URL with a hostname")
	}
	if p.ProtectsHost(u.Hostname()) {
		return errors.New("latency test target overlaps a protected regional DNS name")
	}
	return nil
}

// ValidateResolverHost checks the dial address. A TLS certificate name on a
// literal address does not require bootstrap resolution.
func (p Profile) ValidateResolverHost(server string) error {
	if host, _, err := net.SplitHostPort(server); err == nil {
		server = host
	}
	if p.ProtectsHost(server) {
		return errors.New("a DNS server address overlaps a protected regional DNS name; use a literal address")
	}
	return nil
}

func (p Profile) ValidateResolverServers(servers []map[string]any) error {
	for _, s := range servers {
		host, _ := s["server"].(string)
		if err := p.ValidateResolverHost(host); err != nil {
			return err
		}
	}
	return nil
}

// Apply operates on a candidate in memory. Only DNS changes. Unknown DNS rule
// shapes are rejected rather than accidentally overriding private split DNS.
func Apply(raw []byte, p Profile, private []string) ([]byte, error) {
	if p.Domains == "" {
		return raw, nil
	}
	var root map[string]any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&root); err != nil || root == nil {
		return nil, errors.New("invalid core configuration")
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return nil, errors.New("invalid core configuration")
	}
	if err := ApplyMap(root, p, private); err != nil {
		return nil, err
	}
	return json.MarshalIndent(root, "", "  ")
}

// ApplyMap validates and injects exact-name regional DoH rules and domain-dial
// resolution guards directly into an in-memory sing-box configuration map.
func ApplyMap(root map[string]any, p Profile, private []string) error {
	if p.Domains == "" {
		return nil
	}
	names, err := p.names(private)
	if err != nil {
		return err
	}
	if err := p.validateCoreTargets(root); err != nil {
		return err
	}
	dns, servers, rules, err := p.extractAndValidateDNS(root)
	if err != nil {
		return err
	}
	preferred, ordinary, err := partitionAndValidateDNSRules(rules, names)
	if err != nil {
		return err
	}
	route, routeRules, at, err := prepareScopeDomainDialsMap(root)
	if err != nil {
		return err
	}
	applyRegionalDNSMutations(dns, servers, preferred, ordinary, route, routeRules, at, p, names)
	return nil
}

func (p Profile) validateCoreTargets(root map[string]any) error {
	if err := p.validateEndpointsAny(root["endpoints"]); err != nil {
		return err
	}
	rawOutbounds, hasOutbounds := root["outbounds"]
	if !hasOutbounds {
		return errors.New("missing outbounds")
	}
	outbounds, ok := toMapSlice(rawOutbounds)
	if !ok {
		return errors.New("missing outbounds")
	}
	return p.ValidateOutboundsMap(outbounds)
}

func (p Profile) extractAndValidateDNS(root map[string]any) (dns map[string]any, servers, rules []map[string]any, err error) {
	dns, ok := root["dns"].(map[string]any)
	if !ok || dns == nil {
		return nil, nil, nil, errors.New("missing DNS configuration")
	}
	rawServers, hasServers := dns["servers"]
	if !hasServers {
		return nil, nil, nil, errors.New("missing DNS servers")
	}
	servers, ok = toMapSlice(rawServers)
	if !ok {
		return nil, nil, nil, errors.New("missing DNS servers")
	}
	rules, ok = toMapSlice(dns["rules"])
	if !ok {
		return nil, nil, nil, errors.New("invalid DNS rules")
	}
	if err := p.ValidateResolverServers(servers); err != nil {
		return nil, nil, nil, err
	}
	for _, s := range servers {
		if s["tag"] == ResolverTag {
			return nil, nil, nil, errors.New("regional resolver already configured")
		}
	}
	return dns, servers, rules, nil
}

func applyRegionalDNSMutations(dns map[string]any, servers, preferred, ordinary []map[string]any, route map[string]any, routeRules []any, at int, p Profile, names []string) {
	servers = append(servers, map[string]any{
		"type":   "https",
		"tag":    ResolverTag,
		"server": p.ResolverIP,
		"detour": p.Relay,
		"tls":    map[string]any{"enabled": true, "server_name": p.TLSName},
	})
	scoped := []map[string]any{
		{"domain": names, "action": "evaluate", "tag": ResolverTag, "server": ResolverTag, "remove_client_subnet": true, "disable_cache": true},
		{"match_response": ResolverTag, "ip_is_private": true, "action": "reject"},
		{"match_response": ResolverTag, "action": "respond"},
		// Evaluation failure cannot reach a generic resolver.
		{"domain": names, "action": "predefined", "rcode": "SERVFAIL"},
	}
	dns["servers"] = servers
	dns["rules"] = append(append(preferred, scoped...), ordinary...)
	dialNames := slices.Clone(names)
	for _, name := range names {
		dialNames = append(dialNames, name+".")
	}
	guard := map[string]any{"domain": dialNames, "action": "resolve", "disable_cache": true}
	route["rules"] = slices.Insert(routeRules, at, any(guard))
}

// partitionAndValidateDNSRules keeps dynamic MagicDNS ownership ahead of
// public DNS exceptions and rejects ambiguous or overlapping DNS rule shapes.
func partitionAndValidateDNSRules(rules []map[string]any, names []string) (preferred, ordinary []map[string]any, err error) {
	for _, r := range rules {
		if r["preferred_by"] != nil && r["action"] == "route" && len(r) == 3 {
			preferred = append(preferred, r)
			continue
		}
		ordinary = append(ordinary, r)
		if err := validateOrdinaryDNSRule(r, names); err != nil {
			return nil, nil, err
		}
	}
	return preferred, ordinary, nil
}

func validateOrdinaryDNSRule(r map[string]any, names []string) error {
	for k := range r {
		switch k {
		case "rcode":
			if len(r) != 3 || r["action"] != "predefined" || r["rcode"] != "SERVFAIL" || r["domain_suffix"] == nil {
				return errors.New("unsupported predefined DNS rule")
			}
		case "action", "domain", "domain_suffix", "server", "clash_mode", "rule_set", "ip_is_private", "match_response":
		default:
			return errors.New("regional DNS conflicts with custom DNS rules")
		}
	}
	for _, k := range []string{"domain", "domain_suffix"} {
		if v, ok := r[k]; ok {
			values, err := extractDomainMatchValues(v)
			if err != nil {
				return err
			}
			for _, s := range values {
				for _, name := range names {
					if strings.EqualFold(name, s) || (k == "domain_suffix" && within(name, s)) {
						return errors.New("regional domain overlaps an existing DNS route")
					}
				}
			}
		}
	}
	if r["action"] == "reject" && (r["match_response"] != true || r["ip_is_private"] != true) {
		return errors.New("regional DNS conflicts with DNS rejection policy")
	}
	if r["rule_set"] != nil {
		sets, ok := toStringSlice(r["rule_set"])
		if !ok || len(sets) != 1 || (sets[0] != "rs-direct" && sets[0] != "rs-direct-domains") || r["clash_mode"] != "Rule" {
			return errors.New("regional DNS conflicts with an imported DNS rule set")
		}
	}
	return nil
}

func extractDomainMatchValues(v any) ([]string, error) {
	if s, ok := v.(string); ok {
		return []string{s}, nil
	}
	values, ok := toStringSlice(v)
	if !ok {
		return nil, errors.New("invalid DNS match")
	}
	return values, nil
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
			if item == nil {
				continue
			}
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

func toStringSlice(v any) ([]string, bool) {
	switch s := v.(type) {
	case []string:
		return s, true
	case []any:
		out := make([]string, len(s))
		for i, entry := range s {
			str, ok := entry.(string)
			if !ok {
				return nil, false
			}
			out[i] = str
		}
		return out, true
	default:
		return nil, false
	}
}
