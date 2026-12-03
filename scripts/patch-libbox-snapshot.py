#!/usr/bin/env python3
"""Stop libbox from persisting the runtime configuration.

Upstream writes the configuration passed to StartOrReloadService to
`<base>/configuration.json` (mode 0666) and copies it into crash, OOM and
power report directories. On mobile that content carries the Tailscale auth
key injected from the Keychain/Keystore and every node credential. The
private builds remove the file and its report copies on every start instead,
which also cleans up copies written by older releases.
"""
from pathlib import Path
import sys

ORIGINAL = '''func saveConfigSnapshot(configContent string) {
	snapshotPath := configSnapshotPath()
	os.WriteFile(snapshotPath, []byte(configContent), 0o666)
	chownReport(snapshotPath)
}'''
REPLACEMENT = '''func saveConfigSnapshot(configContent string) {
	// sakamoto: the runtime configuration carries injected credentials.
	// Never persist it; remove copies left by older builds instead.
	_ = configContent
	removeConfigSnapshots()
}

func removeConfigSnapshots() {
	if sBasePath != "" {
		os.Remove(configSnapshotPath())
	}
	if sWorkingPath == "" {
		return
	}
	for _, pattern := range []string{
		"crash_reports/*/configuration.json",
		"oom_draft/configuration.json",
		"oom_reports/*/configuration.json",
		"power_draft/configuration.json",
		"power_reports/*/configuration.json",
	} {
		matches, _ := filepath.Glob(filepath.Join(sWorkingPath, pattern))
		for _, match := range matches {
			os.Remove(match)
		}
	}
}'''


def patch(root: Path) -> None:
    target = root / "experimental/libbox/log.go"
    source = target.read_text()
    if REPLACEMENT in source:
        return
    if source.count(ORIGINAL) != 1 or '"path/filepath"' not in source:
        raise RuntimeError("Upstream config snapshot changed. Review the libbox snapshot patch.")
    target.write_text(source.replace(ORIGINAL, REPLACEMENT))


if __name__ == "__main__":
    patch(Path(sys.argv[1]))
