#!/usr/bin/env python3
"""Exercise the iOS OOM-report patch on a private pinned libbox copy.

Checks drift rejection, partial-patch rejection and idempotence, then runs the
real patched SnapshotCallback for pressure, reset and manual snapshots. Set
SAKAMOTO_TEST_ARTIFACT_DIR to keep ios-oom-snapshot-profiles.json.
"""
from pathlib import Path
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("profile_patch", REPO / "ios/scripts/patch-libbox-profile.py")
patcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patcher)
source = Path(os.environ.get("SING_BOX_SOURCE", subprocess.check_output(
    ["go", "list", "-m", "-f", "{{.Dir}}", "github.com/sagernet/sing-box"], cwd=REPO, text=True).strip()))
if not source.is_dir():
    raise SystemExit("Pinned libbox source missing; run mise run mobile:tools")

GO_TEST = '''package libbox

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/daemon"
)

func TestSakamotoPressureSnapshotSkipsProfiles(t *testing.T) {
	directory := t.TempDir()
	callback := OOMRecorderOptions(&daemon.StartedService{}).SnapshotCallback
	result := map[string]map[string]int{}
	for _, prefix := range []string{"snapshot-1-pressure", "snapshot-2-reset", "snapshot-3-manual"} {
		callback(directory, prefix)
		counts := map[string]int{}
		entries, err := os.ReadDir(directory)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			name := entry.Name()
			if !strings.HasPrefix(name, prefix+".") {
				continue
			}
			counts[strings.TrimPrefix(filepath.Ext(name), ".")]++
		}
		result[prefix] = counts
	}
	if result["snapshot-1-pressure"]["pb"] != 0 || result["snapshot-1-pressure"]["json"] != 1 {
		t.Fatalf("pressure snapshot: %v", result["snapshot-1-pressure"])
	}
	for _, prefix := range []string{"snapshot-2-reset", "snapshot-3-manual"} {
		if result[prefix]["pb"] != len(oomReportProfiles) || result[prefix]["json"] != 1 {
			t.Fatalf("%s snapshot: %v", prefix, result[prefix])
		}
	}
	if output := os.Getenv("SAKAMOTO_PROFILE_RESULT"); output != "" {
		raw, _ := json.Marshal(result)
		if err := os.WriteFile(output, raw, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}
'''

with tempfile.TemporaryDirectory(prefix="sakamoto-profile-test-") as temporary:
    root = Path(temporary) / "core"
    shutil.copytree(source, root)
    for p in root.rglob("*"):
        p.chmod(p.stat().st_mode | 0o200)
    report = root / "experimental/libbox/oom_report.go"
    upstream = report.read_text()

    report.write_text(upstream.replace("for _, name := range oomReportProfiles {", "for _, profileName := range oomReportProfiles {", 1))
    try:
        patcher.patch(root)
        raise AssertionError("upstream drift was accepted")
    except RuntimeError:
        pass
    report.write_text(upstream.replace(patcher.PROFILE_ORIGINAL, patcher.PROFILE_REPLACEMENT))
    try:
        patcher.patch(root)
        raise AssertionError("partial patch was accepted")
    except RuntimeError:
        pass

    report.write_text(upstream)
    patcher.patch(root)
    subprocess.run(["gofmt", "-w", str(report)], check=True)
    first = report.read_bytes()
    patcher.patch(root)
    assert report.read_bytes() == first, "patch is not idempotent"

    (root / "experimental/libbox/sakamoto_profile_test.go").write_text(GO_TEST)
    result_file = Path(temporary) / "result.json"
    subprocess.run(["go", "test", "-count=1", "-run", "TestSakamotoPressureSnapshotSkipsProfiles", "./experimental/libbox"],
                   cwd=root, check=True, env={**os.environ, "SAKAMOTO_PROFILE_RESULT": str(result_file)})
    snapshots = json.loads(result_file.read_text())

artifact_dir = os.environ.get("SAKAMOTO_TEST_ARTIFACT_DIR")
if artifact_dir:
    Path(artifact_dir).mkdir(parents=True, exist_ok=True)
    Path(artifact_dir, "ios-oom-snapshot-profiles.json").write_text(json.dumps({
        "passed": True, "drift_rejected": True, "partial_rejected": True, "idempotent": True,
        "files_by_snapshot": snapshots}, indent=2, sort_keys=True) + "\n")
print("libbox profile patch: drift/partial rejection, idempotence and pressure snapshot policy passed")
