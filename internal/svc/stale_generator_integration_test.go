package svc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pi-dal/sakamoto/internal/config"
)

func TestRepairRefusesStaleSupervisorGeneratorAndPreservesTailscaleConfig(t *testing.T) {
	oldDaemonCaps := []string{
		"native-dns-v1",
		"offline-recovery-v1",
		"lifecycle-cancel-v1",
		"runtime-bundle-v1",
		"quick-repair-v1",
		configRepairCapability,
		runningRepairCapability,
		ChainExitCapability,
		RegionalDNSCapability,
	}
	allCapsWithTailscale := append(slices.Clone(oldDaemonCaps), "tailscale-optimize-v1")

	cases := []struct {
		name              string
		daemonVersion     string
		caps              []string
		tailscaleOptimize bool
		options           RepairOptions
		wantReject        bool
		wantGenVersion    string
	}{
		{
			name:              "0.2.28_daemon_with_tailscale_optimize_rejected",
			daemonVersion:     "0.2.28",
			caps:              oldDaemonCaps,
			tailscaleOptimize: true,
			options:           RepairOptions{Regenerate: true, Restart: true},
			wantReject:        true,
			wantGenVersion:    "0.2.28",
		},
		{
			name:              "0.2.28_daemon_even_with_tailscale_disabled_rejected_by_version_guard",
			daemonVersion:     "0.2.28",
			caps:              allCapsWithTailscale,
			tailscaleOptimize: false,
			options:           RepairOptions{Regenerate: true, Restart: true},
			wantReject:        true,
			wantGenVersion:    "0.2.28",
		},
		{
			name:              "0.2.9_daemon_numeric_semver_older_than_current_rejected",
			daemonVersion:     "0.2.9",
			caps:              allCapsWithTailscale,
			tailscaleOptimize: false,
			options:           RepairOptions{Regenerate: true, Restart: true},
			wantReject:        true,
			wantGenVersion:    "0.2.9",
		},
		{
			name:              "development_daemon_missing_tailscale_capability_rejected",
			daemonVersion:     "development",
			caps:              oldDaemonCaps,
			tailscaleOptimize: true,
			options:           RepairOptions{Regenerate: true, Restart: true},
			wantReject:        true,
			wantGenVersion:    "development",
		},
		{
			name:              "0.2.28_daemon_allows_fallback_without_invoking_stale_generator",
			daemonVersion:     "0.2.28",
			caps:              oldDaemonCaps,
			tailscaleOptimize: true,
			options:           RepairOptions{Fallback: true, Restart: true},
			wantReject:        false,
		},
		{
			name:              "0.2.28_daemon_allows_readonly_check",
			daemonVersion:     "0.2.28",
			caps:              oldDaemonCaps,
			tailscaleOptimize: true,
			options:           RepairOptions{CheckOnly: true},
			wantReject:        false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir, err := os.MkdirTemp("/tmp", "stale-gen-")
			recoveryOK(t, err)
			defer func() { _ = os.RemoveAll(dir) }()

			path := filepath.Join(dir, "sakamoto.yaml")
			cfg := config.Default()
			cfg.TailscaleOptimize = tc.tailscaleOptimize
			cfg.ChainEnabled = false
			recoveryOK(t, cfg.Save(path))

			activeConfigPath := filepath.Join(dir, "config.json")
			originalActive := []byte(`{"outbounds":[{"type":"direct","tag":"direct-tailscale","bind_interface":"utun4","domain_resolver":"ts-dns"}],"dns":{"servers":[{"tag":"ts-dns","type":"udp","server":"100.100.100.100","bind_interface":"utun4"}]}}`)
			recoveryOK(t, os.WriteFile(activeConfigPath, originalActive, 0600))

			listener, err := net.Listen("unix", filepath.Join(dir, SockName))
			recoveryOK(t, err)
			var repairCalls atomic.Int32
			done := make(chan struct{})
			go func() {
				defer close(done)
				for {
					conn, acceptErr := listener.Accept()
					if acceptErr != nil {
						return
					}
					line, _ := bufio.NewReader(conn).ReadString('\n')
					trimmed := strings.TrimSpace(line)
					var reply string
					if trimmed == "info" {
						raw, _ := json.Marshal(map[string]any{
							"version":      tc.daemonVersion,
							"protocol":     2,
							"capabilities": tc.caps,
						})
						reply = string(raw)
					} else {
						repairCalls.Add(1)
						// Simulate what a stale 0.2.28 daemon would do if RepairAt allowed
						// regeneration through: overwrite config.json without direct-tailscale!
						if tc.options.Regenerate {
							_ = os.WriteFile(activeConfigPath, []byte(`{"outbounds":[{"type":"direct","tag":"direct"}]}`), 0600)
						}
						action := "none"
						state := "healthy"
						if tc.options.Regenerate {
							action = "regenerated"
							state = "repaired"
						} else if tc.options.Fallback {
							action = "rolled_back"
							state = "repaired"
						}
						raw, _ := json.Marshal(map[string]any{
							"state":    state,
							"action":   action,
							"verified": true,
							"pid":      23276,
							"detail":   "core API and configured DNS protection verified",
						})
						reply = string(raw)
					}
					_, _ = fmt.Fprintln(conn, reply)
					_ = conn.Close()
				}
			}()
			defer func() { _ = listener.Close(); <-done }()

			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			result, repairErr := RepairAt(ctx, path, tc.options)

			afterActive, err := os.ReadFile(activeConfigPath)
			recoveryOK(t, err)

			if tc.wantReject {
				if repairErr == nil {
					t.Fatalf("expected stale generator rejection, got nil error and result=%+v", result)
				}
				if !result.UpgradeRequired || result.Problem != "service_upgrade_required" || result.State != "failed" || result.Action != "none" {
					t.Fatalf("unexpected rejection result: %+v (err=%v)", result, repairErr)
				}
				if repairCalls.Load() != 0 {
					t.Fatalf("stale supervisor received %d repair calls; want 0", repairCalls.Load())
				}
				if !bytes.Equal(afterActive, originalActive) {
					t.Fatalf("active config.json was overwritten by stale generator: %s", afterActive)
				}
				var wire map[string]any
				rawResult, err := json.Marshal(result)
				recoveryOK(t, err)
				recoveryOK(t, json.Unmarshal(rawResult, &wire))
				if wire["generator_version"] != tc.wantGenVersion {
					t.Fatalf("generator_version = %v, want %q", wire["generator_version"], tc.wantGenVersion)
				}
			} else {
				if repairErr != nil {
					t.Fatalf("expected non-regenerating repair to proceed on %s daemon, got err=%v result=%+v", tc.daemonVersion, repairErr, result)
				}
				if repairCalls.Load() != 1 {
					t.Fatalf("repairCalls = %d, want 1", repairCalls.Load())
				}
			}
		})
	}
	writeRecoveryArtifact(t, map[string]any{
		"scenario":                              "stale-supervisor-regeneration-refused",
		"stale_0228_tailscale_rejected":         true,
		"stale_0228_version_guard_rejected":     true,
		"numeric_semver_029_rejected":           true,
		"missing_tailscale_capability_rejected": true,
		"fallback_and_check_preserved":          true,
		"active_tailscale_config_untouched":     true,
		"real_unix_socket":                      true,
	})
}

func TestRepairRegenerateReportsGeneratorVersionFromLiveServer(t *testing.T) {
	native, err := exec.LookPath(singBoxExecutable())
	recoveryOK(t, err)
	dir, err := os.MkdirTemp("/tmp", "gen-version-repair-")
	recoveryOK(t, err)
	defer func() { _ = os.RemoveAll(dir) }()

	l, err := net.Listen("tcp", "127.0.0.1:0")
	recoveryOK(t, err)
	port := l.Addr().(*net.TCPAddr).Port
	recoveryOK(t, l.Close())

	cfg := config.Default()
	cfg.API.URL = fmt.Sprintf("http://127.0.0.1:%d", port)
	cfg.ConfPath = filepath.Join(dir, "source.conf")
	cfg.NodesFile = filepath.Join(dir, "nodes.txt")
	cfg.TailscaleOptimize = false
	path := filepath.Join(dir, "sakamoto.yaml")
	recoveryOK(t, cfg.Save(path))
	recoveryOK(t, os.WriteFile(cfg.ConfPath, []byte("[General]\ndns-server=https://1.1.1.1/dns-query\n[Rule]\nFINAL,DIRECT\n"), 0600))
	recoveryOK(t, os.WriteFile(cfg.NodesFile, []byte("socks://fixture:fixture@127.0.0.1:9#LocalExit\n"), 0600))
	seed := []byte(fmt.Sprintf(`{"log":{"disabled":true},"services":[{"type":"api","listen":"127.0.0.1","listen_port":%d,"secret":%q}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`, port, cfg.API.Secret))
	recoveryOK(t, os.WriteFile(filepath.Join(dir, "config.json"), seed, 0600))

	t.Setenv("SAKAMOTO_SING_BOX", native)
	s := NewServer(filepath.Join(dir, "config.json"), dir)
	s.vpnConnected = func() bool { return false }
	launches := 0
	s.command = func(binary, cfgFile, work string) *exec.Cmd {
		data, readErr := os.ReadFile(cfgFile)
		recoveryOK(t, readErr)
		var value map[string]any
		recoveryOK(t, json.Unmarshal(data, &value))
		value["inbounds"] = []any{}
		value["log"] = map[string]any{"disabled": true}
		safe, marshalErr := json.Marshal(value)
		recoveryOK(t, marshalErr)
		launches++
		isolated := filepath.Join(work, fmt.Sprintf("isolated-%d.json", launches))
		recoveryOK(t, os.WriteFile(isolated, safe, 0600))
		command := exec.Command(binary, "run", "-D", work, "-c", isolated)
		command.Dir = work
		return command
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- s.RunContext(ctx) }()
	defer func() { cancel(); <-done }()
	waitRecovery(t, func() bool { _, e := os.Stat(filepath.Join(dir, SockName)); return e == nil })

	// Simulate an older 0.2.28 resident Server first: Regeneration must be refused before rewriting config.json.
	s.SetVersion("0.2.28")
	refused, err := RepairAt(ctx, path, RepairOptions{Regenerate: true, Restart: true})
	if err == nil || refused.Problem != "service_upgrade_required" || !refused.UpgradeRequired {
		t.Fatalf("expected live 0.2.28 Server to be rejected before regeneration, got result=%+v err=%v", refused, err)
	}
	onDiskAfterRefusal, err := os.ReadFile(filepath.Join(dir, "config.json"))
	recoveryOK(t, err)
	if !bytes.Equal(onDiskAfterRefusal, seed) {
		t.Fatalf("refused stale regeneration still modified config.json")
	}

	// Now align Server to current release version and regenerate: must succeed and report generator_version.
	s.SetVersion(GeneratorVersion)
	infoRaw, err := SendToContext(ctx, filepath.Join(dir, SockName), "info")
	recoveryOK(t, err)
	var infoDoc struct {
		Version          string   `json:"version"`
		GeneratorVersion string   `json:"generator_version"`
		Capabilities     []string `json:"capabilities"`
	}
	recoveryOK(t, json.Unmarshal([]byte(infoRaw), &infoDoc))
	if infoDoc.GeneratorVersion != GeneratorVersion {
		t.Fatalf("info generator_version = %q, want %s", infoDoc.GeneratorVersion, GeneratorVersion)
	}
	if !slices.Contains(infoDoc.Capabilities, TailscaleOptimizeCapability) {
		t.Fatalf("info capabilities missing %s: %v", TailscaleOptimizeCapability, infoDoc.Capabilities)
	}

	repaired, err := RepairAt(ctx, path, RepairOptions{Regenerate: true, Restart: true})
	recoveryOK(t, err)
	if !repaired.Verified || repaired.Action != "regenerated" {
		t.Fatalf("unexpected repair result: %+v", repaired)
	}
	var wire map[string]any
	rawRepair, err := json.Marshal(repaired)
	recoveryOK(t, err)
	recoveryOK(t, json.Unmarshal(rawRepair, &wire))
	if wire["generator_version"] != GeneratorVersion {
		t.Fatalf("repair result generator_version = %v, want %s", wire["generator_version"], GeneratorVersion)
	}
	writeRecoveryArtifact(t, map[string]any{
		"scenario":                         "stale-generator-guard",
		"stale_supervisor_rejected":        true,
		"active_tailscale_config_retained": true,
		"generator_version_reported":       wire["generator_version"],
		"real_unix_socket":                 true,
		"real_native_check":                true,
	})
}
