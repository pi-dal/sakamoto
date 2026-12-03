package mobileconf

import (
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
)

// Failure modes handled here (written before the code):
//  1. SIP002 links with base64url userinfo are dropped, so a Shadowsocks
//     chain exit disappears and generation or sync rejects the node file.
//  2. Percent-encoded "method:password" userinfo (required by SIP002 for
//     AEAD-2022) keeps %2B/%2F/%3D escapes or is mistaken for base64.
//  3. The legacy ss://BASE64(method:password@host:port) form is dropped.
//  4. An unsupported cipher or a wrong-length 2022 key is accepted here and
//     only fails when sing-box starts on a device.
//  5. Shadowrocket obfs= or a non-TCP type= adds a transport sing-box's
//     Shadowsocks outbound does not have.
//  6. IPv6 literals, missing ports or out-of-range ports are misparsed.

var shadowsocksMethods = map[string]int{
	// AEAD-2022: value is the required key length in bytes.
	"2022-blake3-aes-128-gcm": 16, "2022-blake3-aes-256-gcm": 32, "2022-blake3-chacha20-poly1305": 32,
	"none": 0, "aes-128-gcm": 0, "aes-192-gcm": 0, "aes-256-gcm": 0,
	"chacha20-ietf-poly1305": 0, "xchacha20-ietf-poly1305": 0,
	"aes-128-ctr": 0, "aes-192-ctr": 0, "aes-256-ctr": 0, "aes-128-cfb": 0, "aes-192-cfb": 0, "aes-256-cfb": 0,
	"rc4-md5": 0, "chacha20-ietf": 0, "xchacha20": 0,
}

// shadowsocksNode parses one ss:// link into a sing-box outbound.
func shadowsocksNode(line, tag string, q url.Values) (map[string]any, error) {
	_, body, _ := strings.Cut(line, "://")
	body, _, _ = strings.Cut(body, "#")
	body, _, _ = strings.Cut(body, "?")
	body = strings.TrimSuffix(body, "/")
	if !strings.Contains(body, "@") {
		decoded, err := b64decode(body)
		if err != nil || !strings.Contains(string(decoded), "@") {
			return nil, fmt.Errorf("invalid Shadowsocks link")
		}
		body = string(decoded)
	}
	at := strings.LastIndex(body, "@")
	userinfo, hostport := body[:at], body[at+1:]
	credentials := ""
	if plain, err := url.PathUnescape(userinfo); err == nil && strings.Contains(plain, ":") {
		credentials = plain
	} else if decoded, err := b64decode(userinfo); err == nil {
		credentials = string(decoded)
	}
	method, secret, ok := strings.Cut(credentials, ":")
	method = strings.ToLower(strings.TrimSpace(method))
	if !ok || secret == "" {
		return nil, fmt.Errorf("Shadowsocks link requires method and password")
	}
	keyLength, supported := shadowsocksMethods[method]
	if !supported {
		return nil, fmt.Errorf("unsupported Shadowsocks method %q", method)
	}
	if keyLength > 0 {
		// Multi-user relays use "psk1:psk2"; every key has the method's length.
		for _, key := range strings.Split(secret, ":") {
			if raw, err := b64decode(key); err != nil || len(raw) != keyLength {
				return nil, fmt.Errorf("%s requires base64 keys of %d bytes", method, keyLength)
			}
		}
	}
	host, rawPort, err := net.SplitHostPort(hostport)
	port, portErr := strconv.Atoi(rawPort)
	if err != nil || host == "" || portErr != nil || port < 1 || port > 65535 {
		return nil, fmt.Errorf("Shadowsocks link requires a server and port")
	}
	if kind := strings.ToLower(q.Get("type")); kind != "" && kind != "tcp" {
		return nil, fmt.Errorf("Shadowsocks transport %q is unsupported", kind)
	}
	if q.Get("obfs") != "" {
		return nil, fmt.Errorf("Shadowsocks obfs= is unsupported; use a SIP003 plugin= link")
	}
	if tag == "" || tag == hostport {
		tag = host
	}
	node := map[string]any{"type": "shadowsocks", "tag": tag, "server": host, "server_port": port, "method": method, "password": secret}
	if plugin := q.Get("plugin"); plugin != "" {
		name, options, _ := strings.Cut(plugin, ";")
		if name != "obfs-local" && name != "v2ray-plugin" {
			return nil, fmt.Errorf("Shadowsocks plugin %q is unsupported", name)
		}
		node["plugin"] = name
		if options != "" {
			node["plugin_opts"] = options
		}
	}
	return node, nil
}
