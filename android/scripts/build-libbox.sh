#!/usr/bin/env bash
# Build one Android AAR containing both libbox and our mobilecore bridge.
# Both packages must share gomobile's JNI runtime: independently generated
# AARs each provide go.Seq but can initialize only their own native library.
# Use the pinned upstream builder unchanged except for adding our bind target.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION=v1.14.2
SOURCE="${SING_BOX_SOURCE:-$(go env GOMODCACHE)/github.com/sagernet/sing-box@${VERSION}}"
: "${ANDROID_HOME:?Run mise -E android run android:sdk first}"
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to NDK 28.2.13676358}"
# The private patches and badlinkname dependencies are verified against the
# Go release pinned in mise.toml (the iOS OOM-profiler crash came from a Go
# runtime change). Another toolchain must pass the native suite first.
PINNED_GO="$(sed -n 's/^go = "\(.*\)"$/\1/p' "${REPO_ROOT}/mise.toml" | head -1)"
ACTUAL_GO="$(go env GOVERSION)"
[ "${ACTUAL_GO}" = "go${PINNED_GO}" ] || [ "${LIBBOX_ALLOW_GO_VERSION:-0}" = 1 ] || {
    echo "Expected Go ${PINNED_GO} from mise.toml, found ${ACTUAL_GO}. Run the native mobile suite before setting LIBBOX_ALLOW_GO_VERSION=1." >&2; exit 1;
}
[ -d "${SOURCE}" ] || { echo "Missing pinned sing-box source: run mise run mobile:tools" >&2; exit 1; }
if [ -d "${SOURCE}/.git" ]; then
    DETECTED_VERSION="$(git -C "${SOURCE}" describe --tags --abbrev=0 2>/dev/null || true)"
else
    case "$(basename "${SOURCE}")" in
        *"@${VERSION}"*) DETECTED_VERSION="${VERSION}" ;;
        *) DETECTED_VERSION=unknown ;;
    esac
fi
[ "${DETECTED_VERSION}" = "${VERSION}" ] || [ "${LIBBOX_ALLOW_OTHER_VERSION:-0}" = 1 ] || {
    echo "Expected sing-box ${VERSION}, found ${DETECTED_VERSION}" >&2; exit 1;
}
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sakamoto-android-bind.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
# Apply the same compiler policy as iOS without changing installed Go tools.
SAKAMOTO_MOBILE_REAL_GO="$(go env GOROOT)/bin/go"
export SAKAMOTO_MOBILE_REAL_GO
export SAKAMOTO_MOBILE_SIZE_PROFILE="${REPO_ROOT}/scripts/go-size-profile.json"
export SAKAMOTO_MOBILE_GO_BIN="${WORK}/compiler-bin"
mkdir -p "${SAKAMOTO_MOBILE_GO_BIN}"
cp "${REPO_ROOT}/scripts/mobile-go.py" "${SAKAMOTO_MOBILE_GO_BIN}/go"
chmod +x "${SAKAMOTO_MOBILE_GO_BIN}/go"
cp -R "${SOURCE}" "${WORK}/sing-box"
chmod -R u+w "${WORK}/sing-box"
python3 "${REPO_ROOT}/scripts/patch-libbox-network.py" "${WORK}/sing-box"
python3 "${REPO_ROOT}/scripts/patch-libbox-snapshot.py" "${WORK}/sing-box"
gofmt -w "${WORK}/sing-box/experimental/libbox/log.go"
gofmt -w "${WORK}/sing-box/experimental/libbox/command_server.go" "${WORK}/sing-box/experimental/libbox/monitor.go" \
    "${WORK}/sing-box/protocol/tailscale/endpoint.go" "${WORK}/sing-box/protocol/tailscale/sakamoto_transport.go" \
    "${WORK}/sing-box/daemon/sakamoto_service.go" "${WORK}/sing-box/route/rule/sakamoto_domains.go" \
    "${WORK}/sing-box/service/oomkiller/service.go"

# The Android bind keeps the official tags, linker flags, API levels and
# io.nekohasekai package prefix. Its additional package is local project code.
python3 "${REPO_ROOT}/scripts/patch-libbox-builder.py" "${WORK}/sing-box" android "${DETECTED_VERSION#v}-sakamoto"
gofmt -w "${WORK}/sing-box/cmd/internal/build_libbox/main.go"
cd "${WORK}/sing-box"
go mod edit -require=github.com/pi-dal/sakamoto@v0.0.0 "-replace=github.com/pi-dal/sakamoto=${REPO_ROOT}"
GOFLAGS=-mod=mod go run ./cmd/internal/build_libbox -target android
mkdir -p "${REPO_ROOT}/android/app/libs"
cp libbox.aar "${REPO_ROOT}/android/app/libs/libbox.aar"
# Remove obsolete independently-bound artifacts; Gradle links only libbox.aar.
rm -f "${REPO_ROOT}/android/app/libs/mobilecore.aar"
echo "Built combined libbox + mobilecore: android/app/libs/libbox.aar"
