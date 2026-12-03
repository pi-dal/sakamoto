#!/usr/bin/env bash
#
# Verification entry point for the sakamoto iOS integration.
#
# Verify the Swift package, combined Libbox framework and unsigned simulator app.
#
# Exit codes: 0 = everything verified; 1 = at least one check failed.
#
# Device/signed builds are NOT attempted here and are NOT reported as a pass:
# they require a real signing Team with the NetworkExtension capability
# (see ios/README.md "Signing").

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FAILED=0

section() { echo; echo "=== $* ==="; }

section "1/3 iOS package: observation and recovery policy"

if ! (cd "${REPO_ROOT}/ios" && swift test); then
    FAILED=1
fi

section "2/3 Frameworks (built artifacts, git-ignored)"

NAME=Libbox
{
    FRAMEWORK="${REPO_ROOT}/ios/Frameworks/${NAME}.xcframework"
    if [ -d "${FRAMEWORK}" ]; then
        PLIST_OK=1
        if ! find "${FRAMEWORK}" -name Mobilegen.objc.h -print -quit | grep -q .; then
            echo "Combined Mobilegen header missing — rebuild with ios/scripts/build-libbox.sh"
            FAILED=1
        fi
        if ! find "${FRAMEWORK}" -name Mobileexperiment.objc.h -print -quit | grep -q .; then
            echo "Combined Mobileexperiment header missing — rebuild with ios/scripts/build-libbox.sh"
            FAILED=1
        fi
        if ! find "${FRAMEWORK}" -name Mobilecore.objc.h -print -quit | grep -q .; then
            echo "Combined Mobilecore header missing — rebuild with ios/scripts/build-libbox.sh"
            FAILED=1
        fi
        for fw in "${FRAMEWORK}"/ios-*/*.framework; do
            [ -f "${fw}/Info.plist" ] || PLIST_OK=0
        done
        if [ "${PLIST_OK}" -eq 1 ]; then
            echo "${NAME}.xcframework: PRESENT (shallow bundles stamped)"
        else
            echo "${NAME}.xcframework: PRESENT but bundles need flattening — re-run scripts/build-${NAME#,}.sh or flatten-gomobile-framework.sh"
            FAILED=1
        fi
    else
        echo "${NAME}.xcframework: MISSING"
        cat >&2 <<EOF

NOT VERIFIED (explicit boundary, not a silent pass):
  ios/Frameworks/${NAME}.xcframework is missing.
  Build it: ios/scripts/build-$(echo "${NAME}" | tr '[:upper:]' '[:lower:]').sh
  (requires gomobile + gobind in \$(go env GOPATH)/bin — see ios/README.md)
EOF
        FAILED=1
    fi
}

section "3/3 package: unsigned simulator app"

if ! bash "${REPO_ROOT}/ios/scripts/package.sh" simulator; then
    FAILED=1
fi

section "result"

if [ "${FAILED}" -ne 0 ]; then
    echo "VERIFY: FAIL (see sections above)"
    exit 1
fi
echo "VERIFY: PASS"
