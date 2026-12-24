#!/usr/bin/env python3
"""Exercise the private libbox patches that have no dedicated test.

Works on disposable copies of the pinned sing-box and Tailscale modules:
- snapshot: drift rejection, idempotence, and a Go test proving the runtime
  configuration (with an injected auth key) never reaches disk and old copies
  are removed;
- builder: drift, cross-target and idempotence checks, Apple tag trimming,
  and that the patched builder compiles for both targets;
- location: the full iOS patch stack compiles the patched packages;
- DERP: drift rejection, no double application, and an iOS compile.
Set SAKAMOTO_TEST_ARTIFACT_DIR to keep libbox-patches.json.
"""
from pathlib import Path
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile

REPO = Path(__file__).resolve().parent.parent
SECRET = "tskey-auth-sakamoto-snapshot-fixture"


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def module_dir(module: str, override: str) -> Path:
    if os.environ.get(override):
        return Path(os.environ[override])
    return Path(subprocess.check_output(["go", "list", "-m", "-f", "{{.Dir}}", module], cwd=REPO, text=True).strip())


def copy(source: Path, target: Path) -> Path:
    shutil.copytree(source, target)
    for p in target.rglob("*"):
        p.chmod(p.stat().st_mode | 0o200)
    return target


def rejects(action, message: str) -> None:
    try:
        action()
    except (RuntimeError, AssertionError, ValueError):
        return
    raise AssertionError(message)


def run(args, cwd: Path, env=None) -> None:
    subprocess.run(args, cwd=cwd, check=True, env={**os.environ, **(env or {})})


SNAPSHOT_TEST = '''package libbox

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSakamotoConfigSnapshotIsNeverPersisted(t *testing.T) {
	base, working := t.TempDir(), t.TempDir()
	sBasePath, sWorkingPath = base, working
	leaked := []string{
		filepath.Join(base, "configuration.json"),
		filepath.Join(working, "crash_reports", "r1", "configuration.json"),
		filepath.Join(working, "oom_draft", "configuration.json"),
		filepath.Join(working, "oom_reports", "r2", "configuration.json"),
		filepath.Join(working, "power_draft", "configuration.json"),
		filepath.Join(working, "power_reports", "r3", "configuration.json"),
	}
	unrelated := filepath.Join(working, "oom_reports", "r2", "metadata.json")
	for _, path := range append(leaked, unrelated) {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("old "+os.Getenv("SAKAMOTO_SECRET")), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	saveConfigSnapshot(`{"endpoints":[{"type":"tailscale","auth_key":"` + os.Getenv("SAKAMOTO_SECRET") + `"}]}`)
	copyConfigSnapshot(filepath.Join(working, "oom_draft"))
	for _, path := range leaked {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("snapshot copy remains: %s", path)
		}
	}
	if _, err := os.Stat(unrelated); err != nil {
		t.Fatalf("unrelated report file removed: %v", err)
	}
	for _, root := range []string{base, working} {
		filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
			if err == nil && !entry.IsDir() && path != unrelated {
				data, _ := os.ReadFile(path)
				if strings.Contains(string(data), os.Getenv("SAKAMOTO_SECRET")) {
					t.Fatalf("secret persisted in %s", path)
				}
			}
			return nil
		})
	}
}
'''

report = {}
with tempfile.TemporaryDirectory(prefix="sakamoto-libbox-patches-") as temporary:
    work = Path(temporary)
    upstream = module_dir("github.com/sagernet/sing-box", "SING_BOX_SOURCE")
    snapshot = load("snapshot_patch", REPO / "scripts/patch-libbox-snapshot.py")
    builder = load("builder_patch", REPO / "scripts/patch-libbox-builder.py")
    network = load("network_patch", REPO / "scripts/patch-libbox-network.py")
    profile = load("profile_patch", REPO / "ios/scripts/patch-libbox-profile.py")
    derp = load("derp_patch", REPO / "ios/scripts/patch-tailscale-derp.py")

    # Snapshot patch.
    root = copy(upstream, work / "snapshot")
    log = root / "experimental/libbox/log.go"
    original = log.read_text()
    log.write_text(original.replace("os.WriteFile(snapshotPath, []byte(configContent), 0o666)", "os.WriteFile(snapshotPath, []byte(configContent), 0o600)"))
    rejects(lambda: snapshot.patch(root), "snapshot drift was accepted")
    log.write_text(original)
    snapshot.patch(root)
    run(["gofmt", "-w", str(log)], root)
    first = log.read_bytes()
    snapshot.patch(root)
    assert log.read_bytes() == first, "snapshot patch is not idempotent"
    (root / "experimental/libbox/sakamoto_snapshot_test.go").write_text(SNAPSHOT_TEST)
    run(["go", "test", "-count=1", "-run", "TestSakamotoConfigSnapshotIsNeverPersisted", "./experimental/libbox"], root, {"SAKAMOTO_SECRET": SECRET})
    report["snapshot"] = {"drift_rejected": True, "idempotent": True, "secret_persisted": False, "old_copies_removed": 6}

    # Builder patch, both targets.
    for target in ("apple", "android"):
        root = copy(upstream, work / f"builder-{target}")
        main = root / "cmd/internal/build_libbox/main.go"
        original = main.read_text()
        main.write_text(original.replace('_ "github.com/sagernet/gomobile"', '_ "github.com/sagernet/gomobile/v2"'))
        rejects(lambda: builder.patch(root, target, "1.14.2-sakamoto"), f"{target} builder drift was accepted")
        main.write_text(original)
        builder.patch(root, target, "1.14.2-sakamoto")
        patched = main.read_text()
        builder.patch(root, target, "1.14.2-sakamoto")
        assert main.read_text() == patched, f"{target} builder patch is not idempotent"
        other = "android" if target == "apple" else "apple"
        rejects(lambda: builder.patch(root, other, "1.14.2-sakamoto"), "cross-target patch was accepted")
        tag_line = next(line for line in patched.splitlines() if "sharedTags = append(sharedTags, \"with_gvisor\"" in line)
        removed = [tag for tag in builder.APPLE_UNUSED_TAGS if tag not in tag_line]
        assert removed == (builder.APPLE_UNUSED_TAGS if target == "apple" else []), (target, tag_line)
        for kept in ("with_quic", "with_utls", "with_wireguard", "with_naive_outbound", "with_openvpn", "with_openconnect"):
            assert f'"{kept}"' in tag_line, (target, kept)
        run(["gofmt", "-w", str(main)], root)
        run(["go", "mod", "edit", "-require=github.com/pi-dal/sakamoto@v0.0.0", f"-replace=github.com/pi-dal/sakamoto={REPO}"], root)
        run(["go", "build", "-mod=mod", "-o", os.devnull, "./cmd/internal/build_libbox"], root)
        report[f"builder_{target}"] = {"drift_rejected": True, "idempotent": True, "cross_target_rejected": True,
                                       "removed_tags": removed, "compiles": True}

    # Full iOS patch stack compiles, including the generated location files.
    root = copy(upstream, work / "stack")
    network.patch(root)
    snapshot.patch(root)
    run(["python3", str(REPO / "scripts/patch-libbox-location.py"), str(root)], root)
    profile.patch(root)
    run(["gofmt", "-w", "experimental/libbox", "daemon", "protocol/tailscale", "route/rule", "service/oomkiller"], root)
    run(["go", "mod", "edit", "-require=github.com/pi-dal/sakamoto@v0.0.0", f"-replace=github.com/pi-dal/sakamoto={REPO}"], root)
    # Compile, not vet: upstream files carry vet findings the patches do not touch.
    run(["go", "build", "-mod=mod", "-tags", "with_gvisor,with_quic,with_utls,with_clash_api,with_tailscale", "./daemon", "./experimental/libbox"], root)
    report["ios_stack"] = {"patches": ["network", "snapshot", "location", "profile"], "compiles": True}

    # DERP adapter on the pinned Tailscale copy.
    tailscale_source = Path(subprocess.check_output(["go", "list", "-m", "-f", "{{.Dir}}", "github.com/sagernet/tailscale"], cwd=root, text=True).strip())
    ts = copy(tailscale_source, work / "tailscale")
    stubs = ts / "wgengine/magicsock/debugknobs_stubs.go"
    original = stubs.read_text()
    stubs.write_text(original.replace("func debugAlwaysDERP() bool            { return false }", "func debugAlwaysDERP() bool { return false }"))
    rejects(lambda: derp.patch(ts), "DERP drift was accepted")
    stubs.write_text(original)
    derp.patch(ts)
    rejects(lambda: derp.patch(ts), "DERP patch applied twice")
    assert "mobilerelay.ForceDERP()" in stubs.read_text()
    run(["gofmt", "-w", str(stubs)], ts)
    run(["go", "mod", "edit", "-require=github.com/pi-dal/sakamoto@v0.0.0", f"-replace=github.com/pi-dal/sakamoto={REPO}"], ts)
    run(["go", "build", "-mod=mod", "-tags", "ts_omit_logtail", "./wgengine/magicsock"], ts, {"GOOS": "ios", "GOARCH": "arm64", "CGO_ENABLED": "0"})
    report["derp"] = {"drift_rejected": True, "double_apply_rejected": True, "ios_compiles": True}

artifact_dir = os.environ.get("SAKAMOTO_TEST_ARTIFACT_DIR")
if artifact_dir:
    Path(artifact_dir).mkdir(parents=True, exist_ok=True)
    Path(artifact_dir, "libbox-patches.json").write_text(json.dumps({"passed": True, **report}, indent=2, sort_keys=True) + "\n")
print("libbox patches: snapshot, builder, iOS stack and DERP checks passed")
