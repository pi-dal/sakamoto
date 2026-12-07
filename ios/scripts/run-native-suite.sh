#!/usr/bin/env bash
# Run the native iOS integration suites against the real Libbox framework.
#
#   ios/scripts/run-native-suite.sh [result-dir]
#
# Stage 1 runs every self-contained SakamotoNativeTests class (power, memory
# pressure, recovery, network recovery, Tailscale). Stage 2 generates the
# disposable host exports and runs the profile-isolation orchestrators, which
# install fixtures into the test host's Documents and relaunch between phases.
# NativeProfileIsolationTests never runs without them: those cases fail rather
# than skip when fixtures are missing.
#
# SAKAMOTO_TEST_SIMULATOR selects a simulator; otherwise a disposable one is
# created and deleted on exit. SAKAMOTO_NATIVE_STAGES=1 runs stage 1 only.
# Requires ios/Frameworks (mise run ios:libbox), sing-box, tmux and uv.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RESULT_DIR="$(mkdir -p "${1:-${REPO_ROOT}/ios/build/native-suite}" && cd "${1:-${REPO_ROOT}/ios/build/native-suite}" && pwd)"
STAGES="${SAKAMOTO_NATIVE_STAGES:-2}"
cd "${REPO_ROOT}"

[ -d ios/Frameworks/Libbox.xcframework ] || { echo "Libbox.xcframework missing; run mise run ios:libbox" >&2; exit 1; }

created=""
cleanup() { [ -z "${created}" ] || xcrun simctl delete "${created}" >/dev/null 2>&1 || true; }
trap cleanup EXIT
if [ -z "${SAKAMOTO_TEST_SIMULATOR:-}" ]; then
    runtime="$(xcrun simctl list runtimes available -j | python3 -c 'import json,sys; r=[x for x in json.load(sys.stdin)["runtimes"] if x["platform"]=="iOS"]; print(r[-1]["identifier"])')"
    # maxRuntimeVersion encodes major.minor.patch at 16/8/8 bits. Legacy
    # device types sort last in simctl output yet cannot run current iOS
    # runtimes, so filter compatibility before choosing the identifier.
    device="$(xcrun simctl list devicetypes -j | python3 -c 'import json,sys
rt=json.load(sys.stdin)["devicetypes"]
# iOS 27.0 encodes as (27 << 16); only use unlimited/max-covered device types.
d=[x for x in rt if x["name"].startswith("iPhone") and x["maxRuntimeVersion"] >= (27 << 16)]
d.sort(key=lambda x: x["identifier"])
print(d[-1]["identifier"])')"
    created="$(xcrun simctl create sakamoto-native-suite "${device}" "${runtime}")"
    SAKAMOTO_TEST_SIMULATOR="${created}"
fi
export SAKAMOTO_TEST_SIMULATOR
xcrun simctl boot "${SAKAMOTO_TEST_SIMULATOR}" 2>/dev/null || true
xcrun simctl bootstatus "${SAKAMOTO_TEST_SIMULATOR}" -b >/dev/null

mise exec xcodegen@2.46.0 -- xcodegen generate --quiet --spec ios/project-native-tests.yml
rm -rf "${RESULT_DIR}/native.xcresult"
xcodebuild -project ios/SakamotoNativeTests.xcodeproj -scheme SakamotoNativeTests \
    -destination "platform=iOS Simulator,id=${SAKAMOTO_TEST_SIMULATOR}" -parallel-testing-enabled NO \
    -derivedDataPath "${RESULT_DIR}/DerivedData" -resultBundlePath "${RESULT_DIR}/native.xcresult" \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    -skip-testing:SakamotoNativeTests/NativeProfileIsolationTests test
[ "${STAGES}" = 1 ] && { echo "Stage 1 passed: ${RESULT_DIR}/native.xcresult"; exit 0; }

FIXTURE_DIR="${RESULT_DIR}/fixtures"
rm -rf "${FIXTURE_DIR}"
uv run --with pyyaml python scripts/check-mobile-profile-lifecycle.py "${FIXTURE_DIR}"
python3 scripts/check-ios-profile-vpn.py "${FIXTURE_DIR}"
python3 scripts/check-ios-s3-profile.py "${FIXTURE_DIR}"
python3 scripts/check-ios-stale-draft.py "${RESULT_DIR}/stale-draft.json"
echo "Native suite passed: ${RESULT_DIR}"
