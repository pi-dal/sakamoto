#!/usr/bin/env python3
"""Adjust OOM report profiling in the private iOS libbox build.

1. Use the supported Go profiling API (Go 1.27 changed the private heap
   profile record layout that upstream's oomprofile reads).
2. Do not serialize the six Go profiles for automatic critical-pressure
   snapshots. The NetworkExtension is then close to its jetsam ceiling and
   profile encoding allocates. Runtime statistics, configuration and the
   connection summary are still written; manual and post-reset snapshots keep
   all six profiles.
"""
from pathlib import Path
import sys


PROFILE_ORIGINAL = '''func writeOOMProfile(filePath string, name string) {
	err := oomprofile.WriteFile(filePath, name)
	if err != nil {
		return
	}
	chownReport(filePath)
}'''
PROFILE_REPLACEMENT = '''func writeOOMProfile(filePath string, name string) {
	// Go 1.27 changed the layout of its private heap profile records.
	// The public pprof API uses the layout of the runtime we build with.
	profile := pprof.Lookup(name)
	if profile == nil {
		return
	}
	file, err := os.OpenFile(filePath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	writeErr := profile.WriteTo(file, 0)
	closeErr := file.Close()
	if writeErr != nil || closeErr != nil {
		_ = os.Remove(filePath)
		return
	}
	chownReport(filePath)
}'''
SNAPSHOT_ORIGINAL = '''		SnapshotCallback: func(directory string, prefix string) {
			for _, name := range oomReportProfiles {
				writeOOMProfile(filepath.Join(directory, prefix+"."+name+".pb"), name)
			}
'''
SNAPSHOT_REPLACEMENT = '''		SnapshotCallback: func(directory string, prefix string) {
			// sakamoto: profile encoding allocates while the extension is at
			// critical pressure. Keep the cheaper evidence below instead.
			if !strings.HasSuffix(prefix, "-"+oomkiller.SnapshotReasonPressure) {
				for _, name := range oomReportProfiles {
					writeOOMProfile(filepath.Join(directory, prefix+"."+name+".pb"), name)
				}
			}
'''
PRIVATE_IMPORT = '\t"github.com/sagernet/sing-box/experimental/libbox/internal/oomprofile"\n'
FILEPATH_IMPORT = '\t"path/filepath"\n'
SORT_IMPORT = '\t"sort"\n'


def patch(root: Path) -> None:
    report = root / "experimental/libbox/oom_report.go"
    source = report.read_text()
    patched = (PROFILE_REPLACEMENT in source, SNAPSHOT_REPLACEMENT in source)
    if all(patched):
        return
    if any(patched):
        raise RuntimeError("Partially patched OOM report. Start from a fresh libbox copy.")
    anchors = (PROFILE_ORIGINAL, SNAPSHOT_ORIGINAL, PRIVATE_IMPORT, FILEPATH_IMPORT, SORT_IMPORT)
    if any(source.count(anchor) != 1 for anchor in anchors) or '\t"strings"\n' in source:
        raise RuntimeError("Upstream OOM profiler changed. Review the iOS profiling patch.")
    source = source.replace(PRIVATE_IMPORT, "")
    source = source.replace(FILEPATH_IMPORT, '\t"os"\n' + FILEPATH_IMPORT + '\t"runtime/pprof"\n')
    source = source.replace(SORT_IMPORT, SORT_IMPORT + '\t"strings"\n')
    source = source.replace(PROFILE_ORIGINAL, PROFILE_REPLACEMENT).replace(SNAPSHOT_ORIGINAL, SNAPSHOT_REPLACEMENT)
    report.write_text(source)


if __name__ == "__main__":
    patch(Path(sys.argv[1]))
