package gen

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/pkg/mobileconf"
)

// TestNativeShadowsocksExitFromNodesFile reproduces a Mac whose chain exit is
// a Shadowsocks-2022 share link in nodes.txt (SIP002, base64url userinfo,
// type=tcp), behind an entry node. Real sing-box processes carry the request:
// client -> SOCKS entry -> SS-2022 exit -> origin.
//
// Failure modes guarded:
//  1. The ss:// line is dropped, so generation fails with "choose an existing
//     proxy node for chain_exit" (the regression this test was written for).
//  2. The three ss:// spellings (SIP002 base64url, SIP002 percent-encoded,
//     legacy all-base64) yield different outbounds.
//  3. The generated outbound is rejected by sing-box or cannot carry traffic.
//  4. Traffic bypasses the exit when the exit fails.
//  5. Bad ciphers, key lengths, transports or plugins are accepted silently.
func TestNativeShadowsocksExitFromNodesFile(t *testing.T) {
	engine, err := exec.LookPath("sing-box")
	if err != nil {
		t.Skip("sing-box is required for the native Shadowsocks workflow")
	}
	dir := t.TempDir()
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "SS-ORIGIN") }))
	defer origin.Close()
	entryPort, exitPort, mixedPort := freeModeTestPort(t), freeModeTestPort(t), freeModeTestPort(t)
	key := base64.StdEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef"))
	const method = "2022-blake3-aes-256-gcm"
	start := func(name string, content map[string]any, port int) (*exec.Cmd, string) {
		t.Helper()
		path := filepath.Join(dir, name+".json")
		data, _ := json.Marshal(content)
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
		logPath := filepath.Join(dir, name+".log")
		log, err := os.Create(logPath)
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(engine, "run", "-D", dir, "-c", path)
		cmd.Stdout, cmd.Stderr = log, log
		if err := cmd.Start(); err != nil {
			_ = log.Close()
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait(); _ = log.Close() })
		for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(25 * time.Millisecond) {
			if conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 100*time.Millisecond); err == nil {
				_ = conn.Close()
				return cmd, logPath
			}
		}
		output, _ := os.ReadFile(logPath)
		t.Fatalf("%s did not start: %s", name, output)
		return nil, ""
	}
	server := func(inbound map[string]any) map[string]any {
		return map[string]any{"log": map[string]any{"level": "info"}, "inbounds": []any{inbound}, "outbounds": []any{map[string]any{"type": "direct", "tag": "direct"}}, "route": map[string]any{"final": "direct"}}
	}
	_, entryLog := start("entry", server(map[string]any{"type": "socks", "tag": "in", "listen": "127.0.0.1", "listen_port": entryPort}), entryPort)
	exit, exitLog := start("exit", server(map[string]any{"type": "shadowsocks", "tag": "in", "listen": "127.0.0.1", "listen_port": exitPort, "method": method, "password": key}), exitPort)

	// 2. Every spelling produces the same outbound.
	hostport := fmt.Sprintf("127.0.0.1:%d", exitPort)
	sip002 := "ss://" + base64.RawURLEncoding.EncodeToString([]byte(method+":"+key)) + "@" + hostport + "?type=tcp#SS-Exit"
	spellings := []string{
		sip002,
		"ss://" + method + ":" + url.QueryEscape(key) + "@" + hostport + "/#SS-Exit",
		"ss://" + base64.StdEncoding.EncodeToString([]byte(method+":"+key+"@"+hostport)) + "#SS-Exit",
	}
	var first string
	for i, link := range spellings {
		nodes, _, err := mobileconf.ParseShareLinesChecked([]string{link})
		if err != nil || len(nodes) != 1 {
			t.Fatalf("failure mode 2: spelling %d not parsed: %v", i, err)
		}
		raw, _ := json.Marshal(nodes[0])
		if i == 0 {
			first = string(raw)
		} else if string(raw) != first {
			t.Fatalf("failure mode 2: spelling %d differs:\n%s\n%s", i, raw, first)
		}
	}
	// 5. Invalid links fail loudly instead of disappearing.
	short := base64.StdEncoding.EncodeToString([]byte("short"))
	for name, link := range map[string]string{
		"cipher":    "ss://" + base64.RawURLEncoding.EncodeToString([]byte("bf-cfb:x")) + "@" + hostport + "#X",
		"key":       "ss://" + base64.RawURLEncoding.EncodeToString([]byte(method+":"+short)) + "@" + hostport + "#X",
		"transport": strings.Replace(sip002, "type=tcp", "type=ws", 1),
		"obfs":      strings.Replace(sip002, "?type=tcp", "?obfs=websocket", 1),
		"plugin":    strings.Replace(sip002, "?type=tcp", "?plugin=kcptun", 1),
		"port":      "ss://" + base64.RawURLEncoding.EncodeToString([]byte(method+":"+key)) + "@127.0.0.1#X",
	} {
		if _, _, err := mobileconf.ParseShareLinesChecked([]string{link}); err == nil {
			t.Fatalf("failure mode 5: invalid %s accepted", name)
		}
	}
	if info, err := mobileconf.ParseShareLinkInfo(sip002); err != nil || info.Type != "shadowsocks" || !info.HasCredential || int(info.Port) != exitPort {
		t.Fatalf("node summary for the app editors: %+v %v", info, err)
	}

	// 1/3. Generate from nodes.txt with the ss line as chain exit.
	entry := fmt.Sprintf("socks://127.0.0.1:%d#Entry", entryPort)
	nodesFile := filepath.Join(dir, "nodes.txt")
	if err := os.WriteFile(nodesFile, []byte(entry+"\n"+sip002+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	conf := filepath.Join(dir, "test.conf")
	if err := os.WriteFile(conf, []byte("[General]\ndns-server=https://dns.example/dns-query\n[Rule]\nDOMAIN,direct.example,DIRECT\nFINAL,PROXY\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg := config.Default()
	cfg.TailscaleOptimize = false
	cfg.NodesFile = nodesFile
	cfg.ChainEnabled, cfg.ChainExit = true, "SS-Exit"
	cfg.Experiment.Mode = "on"
	cfg.URLTest.URL, cfg.URLTest.Interval = origin.URL, "10m"
	if err := Run(Options{ConfPath: conf, NodesFile: nodesFile, Cfg: cfg, OutDir: dir, Quiet: true, OmitLearningProbe: true}); err != nil {
		t.Fatalf("failure mode 1: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	var root map[string]any
	if err := json.Unmarshal(raw, &root); err != nil {
		t.Fatal(err)
	}
	if output, err := exec.Command(engine, "check", "-D", dir, "-c", filepath.Join(dir, "config.json")).CombinedOutput(); err != nil {
		t.Fatalf("failure mode 3: generated config rejected: %s", output)
	}
	// Loopback-only harness: keep outbounds, groups and detours; replace
	// TUN, API, public DNS and the private-address bypass.
	root["inbounds"] = []any{map[string]any{"type": "mixed", "listen": "127.0.0.1", "listen_port": mixedPort}}
	delete(root, "services")
	root["dns"] = map[string]any{"servers": []any{map[string]any{"type": "hosts", "tag": "test-hosts"}}, "final": "test-hosts"}
	route := root["route"].(map[string]any)
	route["default_domain_resolver"] = "test-hosts"
	var rules []any
	for _, value := range route["rules"].([]any) {
		if value.(map[string]any)["ip_is_private"] != true {
			rules = append(rules, value)
		}
	}
	route["rules"] = rules
	start("client", root, mixedPort)
	proxy, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", mixedPort))
	transport := &http.Transport{Proxy: http.ProxyURL(proxy), DisableKeepAlives: true}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 3 * time.Second}
	get := func() (string, error) {
		response, err := client.Get(origin.URL)
		if err != nil {
			return "", err
		}
		defer func() { _ = response.Body.Close() }()
		body, err := io.ReadAll(response.Body)
		if response.StatusCode != 200 {
			clientLog, _ := os.ReadFile(filepath.Join(dir, "client.log"))
			return string(body), fmt.Errorf("HTTP %d: %s", response.StatusCode, clientLog)
		}
		return string(body), err
	}
	if body, err := get(); err != nil || body != "SS-ORIGIN" {
		t.Fatalf("failure mode 3: request through SOCKS entry -> SS-2022: %q %v", body, err)
	}
	entryEvidence, _ := os.ReadFile(entryLog)
	exitEvidence, _ := os.ReadFile(exitLog)
	if !strings.Contains(string(entryEvidence), hostport) || !strings.Contains(string(exitEvidence), strings.TrimPrefix(origin.URL, "http://")) {
		t.Fatalf("failure mode 3: logs did not show both hops\nentry: %s\nexit: %s", entryEvidence, exitEvidence)
	}
	// 4. No bypass when the exit dies.
	_ = exit.Process.Kill()
	_, _ = exit.Process.Wait()
	if body, err := get(); err == nil && body == "SS-ORIGIN" {
		t.Fatal("failure mode 4: failed exit silently bypassed")
	}
	if artifact := os.Getenv("SAKAMOTO_TEST_ARTIFACT_DIR"); artifact != "" {
		receipt, _ := json.MarshalIndent(map[string]any{"passed": true, "method": method, "spellings_equivalent": len(spellings), "invalid_links_rejected": 6, "singbox_check": true, "entry_to_ss2022_hops_observed": true, "no_bypass_when_exit_fails": true}, "", "  ")
		if err := os.MkdirAll(artifact, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(artifact, "native-ss2022-exit.json"), receipt, 0600); err != nil {
			t.Fatal(err)
		}
	}
}
