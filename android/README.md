# sakamoto Android

A native Material 3 VPN client for sing-box **v1.14.2**, Android **7.0 / API 24+**.
The Kotlin app binds libbox, mobilecore and mobileexperiment in one AAR and one
JNI runtime. Native frameworks and private configuration are never committed.

## Install the official release

Download `sakamoto-android-v0.1.19-arm64-v8a.apk` and `SHA256SUMS` from the
[Android v0.1.19 release](https://github.com/pi-dal/sakamoto/releases/tag/android-v0.1.19).
Most current phones use arm64-v8a. Use `sakamoto-android-v0.1.19.apk` as the
universal fallback when the architecture is unknown.
Verify the checksum before installation. The APK is a non-debuggable release
signed with the project's dedicated Android certificate:

```text
SHA-256: a6fb9d4b3070023b52c0efcf254b2cad251fa3fa79cab6eeec2c378f6daa66bc
```

The package is `com.pidal.sakamoto`, versionName `0.1.19`, versionCode `21`.
Future official versions retain the signing certificate for upgrades.
A development APK uses a different debug certificate and cannot be replaced
in place by the official APK. Preserve/export configuration and credentials
before a manual transition; uninstalling deletes app-private data and Keystore
credentials. Release tooling never uninstalls or clears a connected phone.

## Learning shortcuts

Android **0.1.19 (21)** links Experiments directly from Config and lets you
select recent failed domains to add proxy rules as one validated save. Apply
the saved configuration through the existing workflow to change the tunnel.

## First connection and configuration

The app does not contain servers, credentials or a sample live connection.
Import a validated tunnel package through **Config → Import tunnel package**:

```sh
# On your computer, from the source checkout:
mise -E android exec -- python3 android/scripts/sync-host.py --export /private/path/android-tunnel.zip
```

Transfer this private ZIP to your phone, disconnect the VPN and select it in
Config. The ZIP contains your server credentials; never attach it to a public
release. Import validates the complete generated configuration and rule files
before replacing app-private state, rewrites rule paths for this phone and
preserves the previous configuration on failure. Source conf, includes, nodes
and compiled rule sets are separate from the generated tunnel JSON. Plain
source URL import stages a conf; it does not generate a runnable tunnel.

- **Home:** a connection switch, network-check summary, routing mode and group
  entries. Tap the status row for VPN diagnostics and Check.
- **Config:** nodes/groups, route rules, exit proxy, source management and
  explicit Apply. Tap a node to select, use the trailing edit icon to change
  its server settings. Editors protect unsaved changes. Rules support ordering
  and deletion with Undo.
- **Data:** actual traffic and connection streams, connection details and
  confirmed close actions.
- **Settings:** tunnel settings, Tailscale, S3 sync, experiments, widgets,
  notifications, App updates and About. App updates checks official GitHub
  releases and verifies the downloaded APK before opening Android's installer.

Version 0.1.13 adds direct remark/IP/port editing, native proxy group controls
and an explicit domain-and-all-subdomains policy choice. See
[mobile editing](../docs/mobile-node-editing.md),
[policy matching](../docs/mobile-policy-matching.md) and
[app updates](../docs/mobile-updates.md).

Generated-config edits (rule/action/final, selector default, server/detour,
log level/TUN settings) are validated before saving and take effect on a
successful native reload or next connection. Source conf, node share links
and subscription declarations still require host generation. The app blocks
Apply of an unchanged generated snapshot after source edits rather than
claiming those edits are running. Local source-editor size limits keep large
rule sources on the computer.

Android VPN consent and, on Android 13+, notification permission are requested
through system dialogs. Denying notifications does not prevent the VPN, but
removes status/control visibility from the notification shade. Diagnostics
separate authorization, system TUN, physical internet, command channel and a
real DNS/TLS/HTTPS 204 check. Node latency is not an end-to-end VPN health claim.

## Virtual location

Settings → Virtual location uses **MapLibre Native** with OpenFreeMap maps and Photon place search for map selection and numbered route editing, without a map API key or Google Play dependency. Coordinates remain available under Advanced editing. It supports fixed WGS84 coordinates and multi-point moving routes, accuracy, favorites, pause/resume, endpoint hold, start/stop and diagnostic export. A separate location foreground service installs GPS/network mock providers and optionally Google fused mock mode. Select Sakamoto as the mock-location app in Developer options and grant location permission. The service does not resume automatically at boot; unconfirmed cleanup requires Stop simulation recovery. See [setup and restoration](../docs/virtual-location-setup.md).

## Peer connectivity diagnostics

The current source adds Settings → Tailscale → Peer diagnostics. Choose a
peer's IPv4/IPv6 address and a TCP port (default 22). The TCP socket explicitly
binds to Sakamoto's VPN network. The optional SSH greeting check waits for an
actual service response without sending credentials; turn it off for other
protocols. A TCP handshake alone is not SSH service confirmation because a
user-space VPN stack can acknowledge it before the remote service responds.
Endpoint pings are separate measurements with a target and timestamp.

Each check has an eight-second total deadline and closes its socket. Leaving
the page, changing options/target, VPN/channel shutdown or explicit Cancel
cancels the check and prevents obsolete results from replacing current state.
A VPN network replacement during the check asks for a retry. Ping sessions
also close after five seconds or cancellation. Share diagnostic report
includes app/OS version, endpoint/peer, target IP, timestamp, duration and
native error; it contains no configuration or auth keys. Peer addresses and
names are included, so review the report before sharing. A socket bound from
Sakamoto does not prove another app is included in the VPN app allowlist.
These source changes require a new official release to reach installed clients.

## Automatic connection

Settings → Automatic connection provides Connect after restart, a link to the
Android Always-on VPN settings, proxy outbound selection, domain/URL rules,
and an installed-app picker. Boot startup runs after the first unlock, requires
prior VPN consent and a generated configuration, and also resumes after an app
update. Android owns continuous reconnection through its Always-on setting.

Selected domains and apps route through the chosen proxy while the VPN runs.
URLs match hosts and subdomains, not paths. Android cannot inspect another
app's destination and start a stopped VPN from that request; enable Always-on
for continuous conditional routing. Only selected apps use VPN optionally
restricts the system TUN allowlist; other apps bypass this VPN. With that option
off, existing TUN include/exclude settings and routing rules are preserved.

Conditions remain local across source regeneration and are applied to a runtime
copy on start/reload. Save validates the proxy target and Libbox configuration;
missing selected packages fail rather than silently expanding the VPN to all
apps. Apply in Config or reconnect after changing conditions. Real-device boot,
Always-on and package routing require runtime verification.

## Widgets and notification

Settings can pin Toggle 1×1, Compact 2×1 or Status 3×2 widgets. Cell sizes depend
on the launcher's grid. Android 12+ receives layouts for the launcher's actual
SizeF options; older releases receive separate orientation layouts.

Small/compact widgets toggle directly after prior VPN consent. If consent is
missing, the app opens the authorization flow. All sizes preserve 48dp touch
controls; busy states disable repeated actions. Compact layouts center their
fixed status/latency slots, show node/protocol/mode/group only with sufficient
height, and keep on/off geometry stable. Measured latency, stale results and
untested state are distinct. The service refreshes widget/notification data
while running; a terminated process cannot promise continuous launcher updates.

The foreground notification displays mode/node/check/experiments and offers
Disconnect, Check and Recover. Credentials and source URLs are never placed
in widget or notification payloads.

## Experiments

Unmatched policy supports off (direct), on (proxy exit) and auto. The shared Go
Tracker learns only correlated unmatched-direct TCP dial timeouts spaced at
least ten seconds apart within thirty minutes, with a freshly healthy proxy
URL test. Threshold is 1–20. Candidate route updates validate before reload;
a private recovery journal restores an incomplete update at next connection.
Explicit direct/reject rules remain authoritative. Learned domains stay local.

Cloudflare learning requires an explicit regional restriction in core logs.
It does not inspect encrypted browser error pages or infer meaning from
ordinary HTTP 403s. Fallback uses fresh group tests and preserves manual
selection outside the priority chain; manual recovery has a cooldown.
A broken fixed exit cannot be repaired by changing entry nodes. Automatic
learning may interrupt active connections while the TUN reloads. These are
experimental features; evidence/parser tests and device smoke do not prove
all destination behavior or long-duration roaming reliability.

## Sync

S3 source sync uses the same Go engine as the CLI. Credentials are encrypted
with Android Keystore and never included in source bundles. Conflicts stop
without silently replacing simultaneous edits. See [S3 sync](../docs/s3-sync.md).

For a USB-connected **debug** install, the maintainer helper can transfer a
snapshot from `~/.config/sakamoto` directly into private app storage:

```sh
mise -E android exec -- python3 android/scripts/sync-host.py DEVICE_SERIAL
```

The helper validates the adapted configuration and transfers a ZIP into the debug app’s private cache. The app verifies its SHA-256, checks that the current manifest still matches the one read at the start of sync, then uses the normal package importer to install the new revision. Disconnect the VPN before syncing. A partial transfer leaves the previous revision active. The helper uses PyYAML, the project Go toolchain and `sing-box`. Both export formats and USB sync compile a private copy of the selected sources. Generation can fetch configured subscriptions and remote rule sets. Keep routing edits in the source configuration so future exports include them.
USB `run-as` does not apply to a non-debuggable release. Its `--export` mode
creates the private ZIP for the official client's system file picker; neither
path provides automatic cloud sync of generated tunnel state. No host API secret is copied.

## Build and release

```sh
mise trust
mise -E android install
mise -E android run android:build
mise -E android run android:checksum

# AAR already built:
mise -E android run android:verify

# Official signature required; release lint + signed universal/ABI APK verification:
mise -E android run android:release
```

Gradle 8.9, AGP 8.7.3, Kotlin 2.0.21, JDK 17, Android API 35, Build Tools 35.0.0
and NDK 28.2.13676358 are pinned. The upstream builder produces API-24 and
legacy AARs; this app ships the main API-24 variant only. The combined AAR
binds `experimental/libbox`, `pkg/mobilecore` and `pkg/mobileexperiment` so
there is one `go.Seq` and one native library. Do not mix independent AARs.
Native archive/shared builds use the ordered `scripts/go-size-profile.json`
compiler policy; standard-library networking/crypto, routing, protocols and
packet stacks keep their default optimization. The policy is shared with iOS
and the macOS CLI/TUI, and invalidates the native CI cache when it changes.

Release builds enable R8 and resource shrinking. Keep rules retain all generated
JNI classes in `io.nekohasekai.libbox`, `io.nekohasekai.mobilecore`,
`io.nekohasekai.mobileexperiment` and `go`. `release.py` requests ABI splits and
verifies five APKs: the existing universal filename and installers ending in
`-arm64-v8a`, `-armeabi-v7a`, `-x86_64` and `-x86`. Most current Android phones use
arm64-v8a; choose the universal APK if the architecture is unknown. All variants
have the same application ID, version and release certificate. Splitting reduces
download size; installed native-library comparisons must use the same ABI.
Direct Gradle/debug builds retain their existing universal output paths.

For isolated release JNI/UI smoke tests, pass `--instrumentation` to
`release.py` and install its release test APK alongside a matching signed
application APK. This selects the Java `ReleaseBindingSmokeTest` runner, which
uses platform APIs and the kept JNI interfaces; production R8 can remove Kotlin
helpers and app methods referenced only by tests. It covers all three JNI modules,
widget layouts/provider registrations and page navigation without starting a VPN.
The ordinary debug runner retains its additional layout and opt-in VPN checks.

`release.py` requires `SAKAMOTO_ANDROID_KEYSTORE`, `SAKAMOTO_ANDROID_STORE_PASSWORD`,
`SAKAMOTO_ANDROID_KEY_ALIAS` and `SAKAMOTO_ANDROID_KEY_PASSWORD`, or the owner's
private signing directory outside the repository. Public APKs never use a
debug certificate. Preserve a secure backup of the release key: losing it
prevents future package upgrades.

CI builds debug artifacts on relevant commits. `android-v*` tags build officially
signed release APKs, verify the tag/version, and attach APK, SHA256SUMS and
commit metadata to a prepared GitHub release. Private signing material exists
only in repository secrets and a temporary runner file.

## Core stability and repair

Android **0.1.18 (20)** adds Home → **Check and repair VPN**, **Check core only** in
VPN status, and confirmed reconnect after degraded core verification. It
retains healthy native instances and reports a queued start as unverified.
The same Go recovery bridge used by iOS owns the private persistent crash
budget, stop hold, backoff and stable profile retention. Native configuration
reload acknowledges completion; rejected preflight retains the current core,
and a failed replacement can restore its captured profile and assets.

Stop invalidates pending repair/start generations and removes the TUN fd before
waiting for the native lifecycle worker. Late TUN publication is rejected.
`START_NOT_STICKY` remains in effect; automatic process relaunch is Android's
responsibility. An irrecoverably hung in-process core may require Android App
info → Force stop, then reopening the app. Android VPN settings independently
control routing and Always-on/lockdown. See [mobile recovery and repeatable emulator drills](../docs/mobile-stability-recovery.md).
App version 0.1.18 or later is required; installed older releases do not gain
this behavior from documentation or a desktop CLI upgrade.

## Verification and upstream

Pixel 8 Pro smoke tests exercised native binding, VPN system registration,
DNS/TLS/HTTPS 204 through the exact application Check path, native reload,
notification Check/Disconnect and widget direct connect/disconnect/reconnect.
Native RemoteViews tests cover compact sizing, large font, fixed on/off
geometry and provider registration. JVM tests cover pure edit/routing/fallback/
widget projections and secret masking. Tests that use a real VPN require
explicit arguments and existing consent/config, and disconnect at completion.

Built-in Tailscale supports status, auth-URL login, exit-node choice, ping and
logout through libbox. Auth keys are encrypted at rest and injected at start.
Taildrop/SSH/serve are not shipped surfaces. No root, system tailscaled or
macOS DNS takeover is emulated on Android.

Reference implementations: [sing-box](https://github.com/SagerNet/sing-box),
[sing-box-for-android](https://github.com/SagerNet/sing-box-for-android),
[NekoBox](https://github.com/MatsuriDayo/NekoBoxForAndroid) and
[Telegram Android](https://github.com/DrKLO/Telegram). Interaction patterns were
studied; no association or endorsement is implied. Source code is GPL-3.0-or-later;
separate artwork attribution remains in [NOTICE](../NOTICE.md).
