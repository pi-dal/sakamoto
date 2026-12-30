package rescue

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestRepairServiceUpdateCheckFlagsLaggingLiveServices(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "service-check-live-")
	rescueOK(t, err)
	defer func() { _ = os.RemoveAll(dir) }()

	install := filepath.Join(dir, "system")
	rescueOK(t, os.Mkdir(install, 0755))
	retainedDaemon := filepath.Join(install, "sakamoto-daemon")
	installedCLI := filepath.Join(dir, "sakamoto-cli")
	oldDaemonExec := filepath.Join(dir, "old-cellar-sakamoto")
	for _, p := range []string{retainedDaemon, installedCLI, oldDaemonExec} {
		rescueOK(t, os.WriteFile(p, []byte("executable"), 0755))
	}

	plistPath := filepath.Join(dir, "daemon.plist")
	plistRaw, err := json.Marshal(map[string]any{
		"Label":             "dev.sakamoto.daemon",
		"ProgramArguments":  []string{retainedDaemon, "daemon"},
		"EnvironmentVariables": map[string]string{
			"SAKAMOTO_DIR":      dir,
			"SAKAMOTO_SING_BOX": retainedDaemon,
		},
	})
	rescueOK(t, err)
	rescueOK(t, os.WriteFile(plistPath, plistRaw, 0644))

	var infoReply atomic.Value
	socket, err := net.Listen("unix", filepath.Join(dir, "svc.sock"))
	rescueOK(t, err)
	defer func() { _ = socket.Close() }()
	go func() {
		for {
			conn, acceptErr := socket.Accept()
			if acceptErr != nil {
				return
			}
			_, _ = bufio.NewReader(conn).ReadString('\n')
			_, _ = fmt.Fprintln(conn, infoReply.Load().(string))
			_ = conn.Close()
		}
	}()

	sys := System{
		EUID: os.Geteuid(),
		UID:  os.Getuid(),
		Run: func(_ context.Context, command string, args ...string) (string, error) {
			if command == "/usr/bin/plutil" && len(args) >= 3 && args[1] == "json" {
				return string(plistRaw), nil
			}
			if command == "/bin/launchctl" && len(args) >= 2 && args[0] == "print" {
				if strings.Contains(args[1], "dev.pi-dal") {
					return "Could not find service", errors.New("113")
				}
				return "state = running\nSAKAMOTO_DIR => " + dir + "\n", nil
			}
			return "", fmt.Errorf("unexpected OS command: %s %v", command, args)
		},
	}

	paths := ServiceUpdatePaths{
		Runtime: dir,
		Plist:   plistPath,
		Install: install,
		Source:  installedCLI,
		Version: "0.2.38",
	}

	cases := []struct {
		name        string
		reply       string
		watcherVer  string
		wantErrPart string
	}{
		{
			name: "stale_0.2.28_resident_supervisor_flagged",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.28",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			wantErrPart: "0.2.28",
		},
		{
			name: "numeric_semver_0.2.9_resident_supervisor_flagged",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.9",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			wantErrPart: "0.2.9",
		},
		{
			name:        "legacy_supervisor_without_info_flagged",
			reply:       "unknown: info",
			wantErrPart: "legacy",
		},
		{
			name: "same_version_but_stale_executable_path_flagged",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.38",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1", "tailscale-optimize-v1"},
				"supervisor":   map[string]any{"executable": oldDaemonExec, "pid": 455},
			}),
			wantErrPart: "executable",
		},
		{
			name: "same_version_but_missing_tailscale_capability_flagged",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.38",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			wantErrPart: "capabilities",
		},
		{
			name: "matching_supervisor_but_stale_watcher_flagged",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.38",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1", "tailscale-optimize-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			watcherVer:  "0.2.28",
			wantErrPart: "watcher",
		},
		{
			name: "matching_live_supervisor_and_watcher_passes",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.38",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1", "tailscale-optimize-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			watcherVer:  "0.2.38",
			wantErrPart: "",
		},
		{
			name: "matching_live_supervisor_without_watcher_socket_passes",
			reply: mustJSON(t, map[string]any{
				"version":      "0.2.38",
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1", "tailscale-optimize-v1"},
				"supervisor":   map[string]any{"executable": retainedDaemon, "pid": 455},
			}),
			wantErrPart: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			infoReply.Store(tc.reply)

			watchSockPath := filepath.Join(dir, "watch.sock")
			_ = os.Remove(watchSockPath)
			if tc.watcherVer != "" {
				watchSock, e := net.Listen("unix", watchSockPath)
				rescueOK(t, e)
				defer func() {
					_ = watchSock.Close()
					_ = os.Remove(watchSockPath)
				}()
				go func(ver string) {
					for {
						c, acceptErr := watchSock.Accept()
						if acceptErr != nil {
							return
						}
						_, _ = bufio.NewReader(c).ReadString('\n')
						wRaw, _ := json.Marshal(map[string]any{"version": ver, "protocol": 2, "pid": 777})
						_, _ = fmt.Fprintln(c, string(wRaw))
						_ = c.Close()
					}
				}(tc.watcherVer)
			}

			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()

			// Preflight for an actual update must always pass even when the live supervisor is older,
			// so `service-update --reconnect` can upgrade the old daemon.
			rescueOK(t, CheckServiceUpdate(ctx, paths, sys))

			err := CheckServiceCurrent(ctx, paths, sys)
			if tc.wantErrPart == "" {
				if err != nil {
					t.Fatalf("expected CheckServiceCurrent to pass, got %v", err)
				}
			} else {
				if err == nil {
					t.Fatalf("expected CheckServiceCurrent error containing %q, got nil", tc.wantErrPart)
				}
				if !strings.Contains(strings.ToLower(err.Error()), strings.ToLower(tc.wantErrPart)) {
					t.Fatalf("error %q does not contain %q", err.Error(), tc.wantErrPart)
				}
			}
		})
	}

	if out := os.Getenv("SAKAMOTO_RECOVERY_ARTIFACT_DIR"); out != "" {
		rescueOK(t, os.MkdirAll(out, 0700))
		rescueOK(t, os.WriteFile(filepath.Join(out, "service-update-live-check.json"), []byte(`{"scenario":"service-update-live-check","stale_supervisor_detected":true,"stale_watcher_detected":true,"stale_executable_detected":true,"update_preflight_preserved_for_old_daemon":true,"real_unix_socket":true}`), 0600))
	}
}

func mustJSON(t *testing.T, v any) string {
	t.Helper()
	raw, err := json.Marshal(v)
	rescueOK(t, err)
	return string(raw)
}
