//go:build darwin

package main

import (
	"bufio"
	"bytes"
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

	"github.com/pi-dal/sakamoto/internal/config"
	"github.com/pi-dal/sakamoto/internal/rescue"
	"github.com/pi-dal/sakamoto/internal/svc"
)

func TestCLIVersionMatchesSupervisorGeneratorVersion(t *testing.T) {
	if version != svc.GeneratorVersion {
		t.Fatalf("CLI version %q != svc.GeneratorVersion %q", version, svc.GeneratorVersion)
	}
}

func TestRunRepairCLIRefusesStale0228SupervisorAndPreservesTailscaleConfig(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "cli-repair-stale-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	cfgPath := filepath.Join(dir, "sakamoto.yaml")
	cfg := config.Default()
	cfg.TailscaleOptimize = true
	if err := cfg.Save(cfgPath); err != nil {
		t.Fatal(err)
	}
	activePath := filepath.Join(dir, "config.json")
	wantActive := []byte(`{"outbounds":[{"type":"direct","tag":"direct-tailscale","bind_interface":"utun4","domain_resolver":"ts-dns"}]}`)
	if err := os.WriteFile(activePath, wantActive, 0600); err != nil {
		t.Fatal(err)
	}

	sock, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = sock.Close() }()
	go func() {
		for {
			conn, acceptErr := sock.Accept()
			if acceptErr != nil {
				return
			}
			line, _ := bufio.NewReader(conn).ReadString('\n')
			if strings.TrimSpace(line) == "info" {
				raw, _ := json.Marshal(map[string]any{
					"version":  "0.2.28",
					"protocol": 2,
					"capabilities": []string{
						"native-dns-v1",
						"configuration-repair-v1",
						"repair-only-if-running-v1",
						svc.ChainExitCapability,
						svc.RegionalDNSCapability,
					},
				})
				_, _ = fmt.Fprintln(conn, string(raw))
			} else {
				_ = os.WriteFile(activePath, []byte(`{"outbounds":[]}`), 0600)
				_, _ = fmt.Fprintln(conn, `{"state":"repaired","action":"regenerated","verified":true}`)
			}
			_ = conn.Close()
		}
	}()

	origStdout := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	repairErr := runRepair(context.Background(), cfgPath, svc.RepairOptions{Regenerate: true, Restart: true})
	_ = w.Close()
	os.Stdout = origStdout
	var stdout bytes.Buffer
	_, _ = stdout.ReadFrom(r)
	_ = r.Close()

	if repairErr == nil {
		t.Fatalf("expected runRepair to fail against stale 0.2.28 supervisor, got nil; stdout=%s", stdout.String())
	}
	var got svc.RepairResult
	if err := json.Unmarshal(stdout.Bytes(), &got); err != nil {
		t.Fatalf("decode stdout JSON %q: %v", stdout.String(), err)
	}
	if !got.UpgradeRequired || got.Problem != "service_upgrade_required" || got.GeneratorVersion != "0.2.28" {
		t.Fatalf("unexpected CLI repair JSON output: %+v", got)
	}
	afterActive, err := os.ReadFile(activePath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(afterActive, wantActive) {
		t.Fatalf("active config.json modified despite stale supervisor guard: %s", afterActive)
	}
}

func TestServiceUpdateCheckCLIOutputAndLagDetection(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "cli-service-check-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	daemonBin := filepath.Join(dir, "sakamoto")
	if err := os.WriteFile(daemonBin, []byte("binary"), 0755); err != nil {
		t.Fatal(err)
	}
	plistPath := filepath.Join(dir, "daemon.plist")
	plistRaw, err := json.Marshal(map[string]any{
		"Label":            "dev.sakamoto.daemon",
		"ProgramArguments": []string{daemonBin, "daemon"},
		"EnvironmentVariables": map[string]string{
			"SAKAMOTO_DIR":      dir,
			"SAKAMOTO_SING_BOX": daemonBin,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(plistPath, plistRaw, 0644); err != nil {
		t.Fatal(err)
	}

	var liveVersion atomic.Value
	liveVersion.Store("0.2.28")
	sock, err := net.Listen("unix", filepath.Join(dir, svc.SockName))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = sock.Close() }()
	go func() {
		for {
			conn, acceptErr := sock.Accept()
			if acceptErr != nil {
				return
			}
			_, _ = bufio.NewReader(conn).ReadString('\n')
			raw, _ := json.Marshal(map[string]any{
				"version":      liveVersion.Load().(string),
				"protocol":     2,
				"capabilities": []string{"configuration-repair-v1", svc.TailscaleOptimizeCapability},
				"supervisor":   map[string]any{"executable": daemonBin, "pid": 455},
			})
			_, _ = fmt.Fprintln(conn, string(raw))
			_ = conn.Close()
		}
	}()

	sys := rescue.System{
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
			return "", fmt.Errorf("unexpected command: %s %v", command, args)
		},
	}

	paths := rescue.ServiceUpdatePaths{
		Runtime: dir,
		Plist:   plistPath,
		Install: dir,
		Source:  daemonBin,
		Version: version,
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	var out bytes.Buffer
	err = checkServiceUpdateCommand(ctx, paths, sys, &out)
	if err == nil || !strings.Contains(err.Error(), "0.2.28") || !strings.Contains(err.Error(), version) {
		t.Fatalf("expected lagging supervisor 0.2.28 vs %s error, got err=%v out=%q", version, err, out.String())
	}
	if out.Len() != 0 {
		t.Fatalf("lagging check must not print healthy preflight message: %q", out.String())
	}

	liveVersion.Store(version)
	err = checkServiceUpdateCommand(ctx, paths, sys, &out)
	if err != nil {
		t.Fatalf("expected matching supervisor check to pass, got %v", err)
	}
	if !strings.Contains(out.String(), version) {
		t.Fatalf("expected healthy check output to include verified version %s, got %q", version, out.String())
	}
}
