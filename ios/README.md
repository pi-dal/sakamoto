# sakamoto iOS integration

Real integration between an iOS front end and the sakamoto core, on
sing-box **v1.14.2** `experimental/libbox` — with **built-in Tailscale**
(the sing-box Tailscale endpoint embeds the Tailscale client inside the
tunnel process; this is not a CLI probe and not an external-daemon count).

## What exists now

| Piece | Status |
|---|---|
| Combined `Libbox.xcframework` (libbox + mobilecore, iOS + simulator, `with_tailscale` + `with_gvisor`) | builds via `scripts/build-libbox.sh`; one Go runtime per process |
| Xcode app + PacketTunnel extension targets | `project.yml` → `xcodegen generate` (verified) |
| `ExtensionPlatformInterface` (iOS subset, upstream port) | `Extension/ExtensionPlatformInterface.swift` (verified by unsigned build) |
| Provider compiling against real Libbox API | `Extension/SakamotoPacketTunnelProvider.swift` (verified by unsigned build) |
| App-side `CoreCommanding` (mode/selection/URL test/groups) | `App/Sources/LibboxCoreCommanding.swift` |
| Built-in Tailscale adapter (status stream, exit node, logout, ping) | `App/Sources/TailscaleController.swift` + `SakamotoKit/TailscaleVocabulary.swift` |
| Auth-key storage | Keychain (`App/Sources/TailscaleKeychainStore.swift`), injected into the endpoint config at start (`TailscaleConfigInjection`) |
| Config tab: Import / Policy / Nodes & sources / Generate·Apply | `App/Sources/ConfigView.swift` + `ConfigStore.swift`; parsing/validation via `pkg/mobileconf` + `pkg/mobilecore/importer.go` (real, tested) |
| iCloud source sync (Settings → Sync sources to iCloud) | `SakamotoKit/ICloudSyncStore.swift` (actor, conflict-safe baseline pass, unit-tested in memory) + `App/Sources/ICloudSyncModel.swift` + real ubiquity container / `NSFileCoordinator` writes; entitlements are real declarations with a **placeholder container id** |
| Unsigned simulator build | `xcodebuild … CODE_SIGNING_ALLOWED=NO build` (verified) |
| Home Screen widgets (small/medium/large) | `Widgets/SakamotoWidgets.swift`; interactive on iOS 17+, executes VPN actions in the background app |
| Shortcuts / Siri | Connect, Disconnect, Toggle and Get VPN status in `Shared/SystemSurfaceIntents.swift` |
| Control Center control | Native VPN toggle on iOS 18+, directly operates the saved profile without opening the app |
| App Store Connect signing | distribution export verified with Team `6Y2YB464VU`, NetworkExtension, shared App Group and production iCloud entitlements; device VPN behavior still needs runtime verification |

## Learning and source editing

iOS **0.1.25 (34)** exposes Automatic learning directly from Config, with the
current mode, learned route count and recent checks. Select failed domains to
stage exact proxy rules, then Apply to activate. Nodes & sources adds search,
an Add source menu, empty states and common endpoint fields before advanced
protocol settings. Existing source validation and explicit Apply still govern
activation.

## Core stability and repair

iOS **0.1.42 (52)** fixes the blank white conflict sheet left on screen after a
successful **Apply** in **Settings → S3 Sync** and **Settings → iCloud Sync**
(`S3SettingsView`, `SettingsView`, `S3SyncModel`, `ICloudSyncModel`,
`SyncConflictSheetPresentation`). Both sync views previously drove
`.sheet(isPresented:)` with a separate boolean `@State` while conditionally
unwrapping `if let snapshot = model.conflictSnapshot` inside the sheet body;
clearing `conflictSnapshot = nil` on successful adoption replaced the presented
view with `EmptyView()` before `SyncConflictResolverView` could call
`dismiss()`. Both conflict sheets now bind `.sheet(item:)` directly to
model-owned `activeConflictSheet` state—preserving sheet identity across
mid-review conflict refreshes while atomically dismissing the sheet with intact
content when conflict resolution completes. Recovery policy, VPN behavior and
native sing-box versions are unchanged.

iOS **0.1.41 (51)** fixes `sync conflict: remote bundle changed during sync`
(`HTTP 412 Precondition Failed`) when applying conflict resolutions against
Cloudflare R2 and other S3-compatible stores behind dynamic compression
(`pkg/sourcesync`, rebuilt `Libbox.xcframework`, `S3SyncModel`). Go's default
HTTP transport previously sent `Accept-Encoding: gzip` on `GET
.../sources-v1.json`, causing Cloudflare R2 to dynamically compress
`application/json` responses and return weak validators (`ETag: W/"..."`) that
never match RFC 9110 strong `If-Match` preconditions on `PutObject`. `sourcesync`
now sends `Accept-Encoding: identity` with compression disabled on its default
transport, normalizes weak `W/` / `w/` ETag prefixes across `GET`,
`reviewedETag`, and `If-Match` writes, and automatically re-fetches and returns
a refreshed `*ConflictError` snapshot if a genuine mid-flight `409`/`412` write
race occurs between `GET` and `PUT` so the conflict sheet updates its ETag in
place instead of stalling. Recovery policy, VPN behavior and native sing-box
versions are unchanged.

iOS **0.1.40 (50)** eliminates pre-edit UI stalls on large `.conf` conflict sets,
fixes the 3-item individual-selection **Apply** deadlock, and distills the
**Conflicts** overview and structured editors (`SyncConflictResolverView`,
`ConfStructuredEditorView`, `SyncSourceCombiner`, `SyncConflictEditing`,
`S3SyncModel`). Opening **Resolve conflicting files…** no longer eagerly
instantiates editor destinations or parses full documents during `body`
renders: summaries now use zero-allocation UTF-8 byte scanners (`< 2 ms` across
12,000+ `.conf` lines), and structured editors load lazily via value-based
`NavigationStack` navigation only when **Edit** is tapped. Each visible conflict
row maps 1:1 to a `SyncConflictUnit` with an explicit choice bar that
deterministically reconciles `selectedMainConf` (including valid empty `""`
when accepting remote removal of an active local `.conf`) and clears stale
candidate `mainConf` checks during `S3SyncModel.validateResolutionPlan`. The
overview is distilled to a single-row **All files** batch bar plus a unified
**Conflicting files** card that fits all four source categories on one screen
without scrolling. Recovery policy, VPN behavior and native sing-box versions
are unchanged.

iOS **0.1.39 (49)** upgrades sync conflict resolution in **Settings → S3 Sync**
and **Settings → iCloud Sync** with direct per-source file selection (**Use**),
`O(N)` semantic **Combine**, and structured item-level editors
(`SyncSourceCombiner`, `ConfStructuredEditorView`, `SyncConflictResolverView`),
and brings anytime `.conf` editing to **Config → Routing rules → Source rules**
(`ConfigStore.updateConfSource`). Differently-named `.conf` conflicts (for
example `conf/imported.conf` on iPhone vs `conf/macOS.conf` on S3) now group
into one section where users can pick a specific file from a specific source in
one tap or semantically **Combine** both rule sets—deduplicating identical
rules, surfacing differing `[General]` / `FINAL` / rule targets as inline
pickers, and keeping `FINAL` strictly at the end of `[Rule]`. Single-line
canonical JSON sources (`policy.json`, `subscriptions.json`, `groups.json`) and
`nodes.txt` likewise support one-tap **Combine** and searchable structured
toggle/action editors (with pretty-printed raw text/JSON fallback). Recovery
policy, VPN behavior and native sing-box versions are unchanged.

iOS **0.1.38 (48)** replaces the all-or-nothing conflict confirmation sheet in
both **Settings → S3 Sync** and **Settings → iCloud Sync** with a unified
in-app conflict workbench (`SyncConflictResolverView`, `SyncConflictEditing`).
When divergent edits occur, Go (`sourcesync`, `mobilecore`) and `ICloudSyncStore`
expose both device and cloud file contents (plus `main_conf` conflicts for S3),
letting **Resolve conflicting files…** prefill batch choices or resolve each
conflicting file independently: users can compare differing blocks with
collapsed unchanged context (**Compare Blocks** — picking `iPhone`, `S3`/`iCloud`,
or `Both` per hunk) or edit the full monospaced source text (**Edit Text** across
`conf/*.conf`, `nodes.txt`, `policy.json`, `subscriptions.json` and
`groups.json`) with inline parser and relative-include validation before
committing conditionally under `If-Match` / digest guards. Non-conflicting
updates on either side remain preserved, and transient errors retain draft edits
in the sheet without overwriting. Recovery policy, VPN behavior and native
sing-box versions are unchanged.

iOS **0.1.37 (47)** resolves S3 `.conf` synchronization conflicts and adds
device-local rule controls and in-app conflict recovery under **Settings → S3
Sync**. `S3SyncModel` now normalizes `.conf` bundle paths per entry instead of
re-prefixing already-prefixed `conf/...` keys when mixed local and imported
`.conf` files coexist in `sourceBundle`, and `ConfigStore.commitNodesSources`
no longer writes an unrequested empty `subscriptions.json` on manual-node edits.
`S3SettingsView` adds **Share rule conf via S3** (`s3.include_conf`) for keeping
platform-specific `.conf` files device-local, and HTTPS URL-imported `.conf`
graphs persist their masked remote provenance across cold relaunch so URL
rules remain owned by the URL importer rather than uploading to or colliding
with S3. When divergent edits occur, `sourcesync` and `mobilecore` expose the
reviewed remote ETag and full conflict list, allowing **Resolve conflicting
files…** to adopt either device or S3 copies for conflicting items while
preserving non-conflicting updates and rejecting stale local or remote ETag
changes without overwriting. Recovery policy, VPN behavior and native sing-box
versions are unchanged.

iOS **0.1.36 (46)** is an energy-efficiency release across the private `Libbox`
build, PacketTunnel extension, WidgetKit extension, and foreground SwiftUI app.
The private `libbox` patch removes the 60-second device-sleep auto-unpause timer
in `CommandServer.Pause()` so `sing-box` stays paused throughout iOS sleep until
an explicit `wake()` arrives, and wires `oomkiller.Service` to `pause.Manager`
to freeze 1–10 s memory sampling and 60 s `oom_draft/timeline.jsonl` writes
while paused. `ProviderExperimentRunner` adds a strict `isSleeping` fence that
detaches `Connections`/`Log` evidence streams during sleep, blocks background
`urlTest` probes, and preserves remaining backoff deadlines across brief dark
wakes; `ProviderLocationRuntime` pauses moving-route timers while sleeping; and
`SakamotoPacketTunnelProvider` avoids `UserDefaults` writes and redundant
network-reset triggers on routine `sleep()`/`wake()` transitions (relying on
`NWPathMonitor` for actual path changes). `SakamotoWidgets` switches from
60-second polling to exact 121-second freshness-expiry timelines (`.never` when
disconnected, 15-minute safety reload while running), deduplicates App Group
`UserDefaults` writes, and bounds `urltest` `idle_timeout` to 10 minutes in
generated profiles. Foreground status polling in `SakamotoApp`,
`ExperimentView`, and `LocationSetupGuide` runs only while `scenePhase == .active`
with `stat`-gated runtime file reads. Routing behavior, recovery policy, and
native sing-box versions are unchanged.

iOS **0.1.35 (45)** fixes spurious `missing or invalid local conf include`
failures during **Config → Apply changes**. On-device `mobilegen` source
validation now walks only the `.conf` include graph reachable from the selected
`main_conf` instead of every staged `.conf` entry in `sourceBundle`, so
unselected draft or leftover `.conf` files preserved for iCloud/S3 baselines no
longer block generation while missing or cyclic includes on the active rule
graph still fail closed. `ConfigModel.importFromURL` recursively fetches and
validates relative `.conf` includes against the source HTTPS URL before staging,
`ConfigStore.commitImport` validates the assembled `.conf` graph prior to
persisting so an incomplete local include fails at import time rather than on
Apply or cold launch, and `[General]` `include` parsing accepts case-insensitive
`http(s)://` schemes across Swift and Go. This build also incorporates the
0.2.36 generator fix keeping macOS host Tailscale interface bindings out of
mobile generation. Recovery policy, VPN behavior and native sing-box versions
are unchanged.

iOS **0.1.34 (44)** is a second-pass performance and shared-core unification
release. Live PacketTunnel reloads skip redundant in-extension `LibboxCheckConfig`
passes when the incoming payload matches the main app's SHA-256 preflight
receipt, lowering peak NetworkExtension reload memory under the 50 MB ceiling.
`HomeModel` subscribes only to Home-relevant store projections, `DataView`
coalesces high-frequency connection bursts over 100 ms windows and reuses a
static log timestamp formatter, `@MainActor` `UserDefaults.synchronize()` flushes
are removed, and extension experiment handlers gate idle connection events before
bridging and skip duplicate status writes. Proxy-chain graph rewriting, node-link
endpoint editing and selector group-default persistence now delegate to the
shared Go `mobilecore` implementation, and the generator mutates in-memory maps
without intermediate disk/JSON round-trips. Behavior, recovery policy, VPN policy
and native sing-box versions are unchanged.

iOS **0.1.33 (43)** is a performance release. UI lists parse outbound JSON once
per render instead of quadratically; URL-test and Tailscale ping waits are
event-driven rather than fixed sleeps or polling. The provider pauses experiment
probes while the tunnel sleeps, caches formatter/regex/UserDefaults lookups,
and experiment and virtual-location polling stops offscreen. Widget latency
refreshes are throttled with trailing updates. The shared core also skips
stopped-state conflict polling, caches watcher/proxy configuration by file
identity, and parallelizes subscription/GeoIP/Tailscale generation work.
Behavioral settings, recovery policy, VPN policy and native versions are
unchanged.

iOS **0.1.28 (37)** fixes a native crash while generating a memory report. The
iOS Libbox build uses Go’s public profiling API to write all six profiles and
keeps the existing memory protection. A simulator integration test triggers
the report and checks that the same core remains running. This version also
clarifies iCloud transfer status and requires selection of the shared iCloud
Drive folder. See [iCloud sync setup](../docs/icloud.md).

iOS **0.1.27 (36)** fixes automatic relaunch admission after an unclean provider
exit: the same launch waits for the bounded 2/4/8-second backoff. OS network,
sleep and update stops no longer consume the core-crash budget. DNS restoration
rejects obsolete callbacks, and automatic fallback stops selecting further
groups after cancellation or a mode change. Recent stop reasons, memory/reset
and lifecycle events remain available in Data when the core log stream is
unavailable. Simulator integration verifies these recovery boundaries; physical
NetworkExtension relaunch and the original device incident remain unverified.

iOS **0.1.24 (33)** adds Home → **Check and repair VPN**, **Check core only** in
Connection details, and a confirmed reconnect action for an unresponsive core.
Healthy native instances are retained. NetworkExtension disconnect remains
independent of provider IPC and cancels pending repair/start work. The shared
Go bridge persists crash admission, bounded backoff and a manual-stop hold;
a five-minute native-instance check can promote a private retained profile
with immutable rule/TLS assets. Recovered profiles pause learning and are
revalidated by the installed signed core. Core verification does not imply
DNS/HTTPS reachability. See [mobile recovery scope and verification](../docs/mobile-stability-recovery.md).
These capabilities require app/provider version 0.1.24 or later; they are not
retroactive capabilities of an older installed release.

## Tailscale network recovery

The iOS interface adapter supplies native IPv4/IPv6 prefixes, flags and MTU
alongside NWPath interface identity. Every path callback refreshes these details,
including IP changes whose NWPath description remains unchanged. The checked
`scripts/patch-libbox-network.py` patch is applied to private libbox build copies
on iOS and Android; unchanged interface snapshots remain deduplicated, while
address/flag/MTU changes reach the existing network and Tailscale monitors.
Explicit iOS wake immediately resumes the core, while `CommandServer.Pause()`
remains paused across device sleep without a 60-second auto-unpause timer.

Tailscale status subscriptions retry independently of the shared command channel
and reject stale callbacks after cancellation. `NoState` is rendered as
Initializing (not an unknown state); it is not a usable tailnet session. A
nonempty HTTP/HTTPS authentication URL remains available regardless of the
concurrent state notification. The checked libbox patch logs deduplicated
Tailscale health changes at info/warn and backend errors at error, so Data →
Logs can explain control/login failures without trace logging. Low-severity
startup notices stay at info. The endpoint defaults to direct control/DERP
transport unless its dialer `detour` is configured; selecting an app proxy or
forcing DERP does not itself change the control connection. Persistent NoState
can also reflect state-store health problems; inspect the actual health message
before attributing it to networking.

The regression scenario uses an existing disposable identity and a local Noise
control server: fail `/key`, observe NoState plus a visible health error, restore
control, and receive NeedsLogin plus an auth URL without replacing the core.
Run `SAKAMOTO_TEST_ARTIFACT_DIR=ios/build/tailscale-artifacts python3 scripts/test-libbox-network.py`
for `tailscale-control-recovery.json`. `NativeTailscaleIntegrationTests` exercises
the actual iOS libbox status stream and controller cancellation/reattachment;
its JSON attachment is kept in the Xcode test result. The framework must be
rebuilt with `ios/scripts/build-libbox.sh` to ship the backend logging patch.

Peer Ping displays direct,
DERP region, peer relay, or an unspecified relay. These changes target network
recovery, but sustained SSH sessions across switching networks and background
intervals still require physical-device verification. An explicit configuration
reload or tunnel process termination still rebuilds the shared Tailscale core.

## Tailscale TCP forwarding

At app/provider preparation, `mobilecore.PrepareTailscaleConnectivityJSON`
adds narrowly matched TCP routes before the leading generic `sniff` action.
Known tailnet destinations can use the core's IP packet forwarding interface,
avoiding a second TCP connection and the 300 ms client-payload wait for
server-first protocols such as VNC. TCP destination port 53 and all UDP traffic
retain the existing sniff/DNS path. Configured or conditional sniff actions
retain their behavior. Dynamic endpoint ownership is tried before the literal
IPv4/IPv6 fallback, which is added only for a single Tailscale endpoint.

Old/imported configurations are repaired at the same boundary. Repeated
preparation is idempotent, and disabling the endpoint removes the complete
generated route shapes, including shortcuts in a previously prepared profile.
Customized rules with extra conditions are retained. No MTU, DERP policy or
TCP buffer tuning is applied.

The native core regression command above also produces
`tailscale-packet-routes.json` and `tailscale-rfb-startup.json`.
`NativeTailscaleIntegrationTests` validates preparation, reapplication, endpoint
removal and re-enabling through the built Go bridge and real core validator.
Rebuild `Libbox.xcframework` to include the Go preparation change. These checks
establish routing and local server-first startup behavior; sustained physical
VNC throughput still requires testing on the same phone/network/Mac.
See [verification scope](../docs/tailscale-packet-forwarding.md).

## Peer connectivity diagnostics

The current source adds Settings → Tailscale → a peer's Check menu → Peer
diagnostics. Select the peer's IPv4/IPv6 address and a TCP port (default 22).
Tailnet Ping measures the endpoint's direct/relay path separately from the
app's OS-routed TCP socket. The optional SSH greeting check waits for an actual
service response without sending credentials; a TCP handshake alone can be
acknowledged by a user-space VPN stack and is not SSH service confirmation.

Each check has an eight-second total deadline and closes its socket. Cancel,
leaving the diagnostics page, changing the target/options or replacing the
command-channel attachment cancels the probe and discards obsolete results.
Share diagnostic report includes app/OS version, endpoint/peer identity,
target address, timestamp, elapsed time, observed interface types, native
error and the independently measured recent ping when available. It includes
peer addresses/names, but no configuration or auth keys. Interface types are
OS observations, not proof of which core outbound or another app's route was
used. These source changes require a new release to appear in TestFlight.

## SimAgentationPlus simulator debugging

With a simulator already booted, run from the repository root:

```sh
mise run ios:inspect
# Select a specific already-booted simulator:
IOS_SIMULATOR_UDID=<simulator-UDID> mise run ios:inspect
```

This builds `project.sim-agentation.yml` as the separate
`SakamotoInspector.xcodeproj`, using SimAgentationPlus **0.2.2** and iOS 17.
Only the App target links the SDK; PacketTunnel and Widget targets do not.
The inspector starts on the window root in Debug simulators. Home, Config,
Data and Settings carry source tags, with finer tags for connection, routing,
configuration selection/import/apply and Experiment. The normal `project.yml`
continues to target iOS 16 with **no SDK dependency**; use it for every release.

Open the existing SimAgentation host at `http://127.0.0.1:38470` to annotate.
Verify the running SDK with `curl http://127.0.0.1:38471/snapshot`; it reports
`com.pidal.sakamoto` and visible tags with Swift file/line locations. Snapshot
content can include private UI data; keep it local and do not publish it.

## Widgets, Shortcuts and Control Center

Connect once in the app to create and authorize its VPN profile. System actions
load only the sakamoto provider's saved profile and request start/stop in the
containing app's background process. iOS 26 intents declare
`.foreground(.dynamic)`; app-only `ForegroundContinuableIntent` conformances
provide equivalent routing on iOS 16.4–25. No action requests foreground
continuation. Declaring `openAppWhenRun = false` and adding VPN entitlements to
the widget alone do not select the execution process. Both targets retain their
existing entitlements; signed-device operation still needs verification.
Starting and Stopping are requests, not connection confirmation. A manual
system On now prepares and validates the current generated configuration through
the app's existing ConfigStore, including rule files, proxy-chain and Tailscale
settings, before saving the matching VPN profile and submitting explicit start
options. A pending Apply alone does not prohibit that prepared manual Start;
ungenerated sources and invalid configurations still do. Selection/configuration
changes during preparation are checked again before submission. Off and an
already-active Connect do not prepare a configuration.
Manual disconnect pauses on-demand connection to prevent immediate restart. On iOS 16 the widget opens Home; interactive widget buttons require
iOS 17, and the Control Center toggle requires iOS 18. Actions refresh the saved
manager on the main actor and submit start/stop requests; starts briefly allow
system status to catch up before refreshing controls. The system/provider confirms
the eventual state. Repeated Connect while Starting
and Disconnect while Stopping are idempotent; Toggle while Starting can cancel
connection. The Control Center switch sets an explicit state: On connects, Off
disconnects, and repeated On never reverses the request. On during Stopping waits
up to two seconds for teardown before submitting one start; a newer Off in the
same intent host supersedes that wait. This does not wait for VPN establishment.
A cold Start briefly waits, at most one second, for NE to publish Connecting or
Connected before refreshing system controls. Expiry remains an unconfirmed
Starting request and never causes an automatic restart. If NE rejects Start with
configuration-stale, reload the saved profile and retry once; other errors and
accepted starts are not retried. A following Off in the same intent host can
cancel an accepted Start even before NE publishes Connecting. After an accepted
Start, a separate Control Center value read can also wait within that request's
two-second window if NE still reports Disconnected. It returns the observed
native On/Off state; an expired request never makes the control appear connected.
The request timestamp is separate from network-probe freshness. Off, a provider
terminal snapshot or an observed terminal state removes it. Rejected system
requests retain their latest sanitized error/domain/code in Config → Advanced →
Diagnostics even after a later successful start.
A newer request supersedes older preference preparation. Controls
refresh on errors, and all provider startup failures publish a failed snapshot
and request a system-surface refresh. Widget buttons do not become disabled by stale timeline
states. Native status takes precedence whenever a matching manager is visible.
An empty profile read is recorded as unknown visibility rather than proof of
Off; the widget/control then uses the last app/provider display observation.
Cached Running does not expire with network-probe freshness; cached Starting
expires after 30 seconds, and an accepted request awaiting its first state
observation holds the display for at most two seconds. A terminal observation
clears the request. A provider crash that cannot publish its terminal snapshot
can leave the cached display stale until a native read or app refresh succeeds.
Diagnostic action and profile-read slots retain the host bundle ID, PID, time,
profile count and native status, without profile contents or credentials.
The provider also stores a digest receipt only after applying a configuration.
Native Running plus a receipt matching the current profile/configuration/settings
can clear pending Apply after a background intent or app relaunch; Starting,
stale receipts and changed sources cannot. Selecting the already-selected profile
does not mark it pending again. Receipts contain no configuration or credentials.

Opening Home reads system VPN status without provider IPC or reloading the VPN.
Subscriptions are installed once. An established command channel survives a
Starting/reasserting observation and closes on actual stop. Until the first system
read completes, Home displays a status check rather than a misleading Off switch.

The app and provider write a display-only App Group snapshot. Widgets show the
system VPN state, node label, mode and measured latency; no config, credentials or
logs are copied into widget storage. Latency and network-check results expire
after 120 seconds. Widget timelines are scheduled for refresh, with their actual
execution cadence controlled by iOS.

Provision the same App Group for the app, tunnel and WidgetKit extension. The
WidgetKit extension is registered in Simulator, but desktop rendering, Shortcuts
execution and VPN actions need runtime verification with a working WidgetKit host
and a signed NetworkExtension profile. Compile success alone does not validate
those operations.

## Automatic connection

Settings → Automatic connection installs system VPN On Demand rules for any
network, Wi-Fi, cellular, or selected destination domains. Connect and apply the
configuration once before enabling. The saved system profile persists across
restarts; startup depends on network availability and access to protected data.
This is not an iOS boot receiver or an MDM Always On VPN.

Domain conditions accept domains or HTTP/HTTPS URLs, normalize them to hosts
and match subdomains. iOS connects if DNS resolution fails or an optional check
URL does not return HTTP 200; it does not promise to start for every request to
a directly reachable host. The condition starts the VPN, while the generated
configuration controls proxy routing. Selecting Domains with an empty list imports
host-based PROXY rules from the selected `.conf` and its local includes. The
“Use PROXY domains from .conf” button merges those hosts into the editable list;
current generated local rule snapshots also supply downloaded rule-set domains.
Changed sources must be generated before their remote rules are available. IP
ranges and keyword predicates cannot be converted to iOS on-demand domains.
Review the list and save to install the system conditions. Trigger lists are
limited to 128 distinct hosts and 32 KiB of input; these are application budgets,
not Apple-documented limits. Conf imports and expanded binary rule snapshots
are limited to 2 MiB and return a clear error rather than truncating a larger
list. Complete proxy rules remain available after the VPN connects. Import runs
off the UI thread and cannot overwrite domains or a profile changed meanwhile.
The same screen can stage PROXY policy rules; apply them in Config before enabling on-demand.

Manual disconnect in Home, Shortcuts, the widget or Control Center disables
on-demand until the user enables it again in Settings. Unapplied profile edits
block unprepared automatic cold starts; manual On prepares a validated generated
selection as described above. Per-app VPN on iOS requires managed apps and device
management. Settings → Automatic connection → Connect when an app opens
provides a native Shortcuts link and setup instructions. The same entry is in
Widgets & Shortcuts. App launch refreshes the four preconfigured App Shortcuts;
no download is required.

In Shortcuts, create Automation → App → choose apps → Is Opened → Run
Immediately → New Blank Automation → sakamoto → Connect VPN. On older iOS,
disable Ask Before Running. Optionally create a separate Is Closed automation
with Disconnect VPN. Use explicit Connect/Disconnect rather than Toggle so
reopening an app cannot reverse the VPN state. Is Closed also fires when
switching away; it stops the device VPN and pauses on-demand, potentially
interrupting other apps or background transfers. These automations switch the
whole VPN and do not provide per-app traffic isolation. The user must choose
apps and save automations in Shortcuts; there is no public API to create those
personal triggers inside sakamoto.

## App icon

`App/Assets.xcassets/AppIcon.appiconset` contains opaque icons derived from owner-provided artwork for
all supported iPhone/iPad sizes. Xcode applies the native corner mask.
Regenerate both mobile platforms with `mise run icons` from the
repository root. Attribution and licensing are in `docs/portrait-license.md`
and the app's About page.

## Architecture

```
┌─ iOS App (com.pidal.sakamoto) ─────────────────────────────────────────┐
│ SwiftUI (Home / Config / Data / Settings / About; Tailscale under      │
│   Settings)                                                            │
│   phase = MobilecoreSessionPhase(service, probe, conflict)  (Go bridge)│
│   ├─ NETunnelController (SakamotoNE)                                   │
│   │    NEVPNManager Connect/Disconnect, provider IPC (ping/reload)     │
│   ├─ LibboxCoreCommanding (CoreCommanding)                             │
│   │    CommandClient → command.sock; lifecycle follows the tunnel      │
│   │    (start on Running, stop otherwise, retry until the server       │
│   │    answers); serves mode/groups/URL-test + Data-page streams       │
│   │    (status/connections/logs)                                       │
│   └─ TailscaleController (built-in Tailscale, shares the channel)      │
│        subscribeTailscaleStatus / setTailscaleExitNode /               │
│        tailscaleLogout / startTailscalePing                            │
└──────────────┬─────────────────────────────────────────────────────────┘
               │ app-group container: command.sock (gRPC), start options
┌─ PacketTunnel (com.pidal.sakamoto.PacketTunnel) ───────────────────────┐
│ SakamotoPacketTunnelProvider (upstream lifecycle port)                 │
│   LibboxSetup → LibboxNewCommandServer(platformInterface, …)           │
│   ExtensionPlatformInterface: OpenTun over packetFlow, NWPathMonitor,  │
│   WIFI state, notifications, TailscaleHostname (device identifier)     │
│   sing-box instance: endpooints[type=tailscale] = embedded tsnet       │
└────────────────────────────────────────────────────────────────────────┘
```

## Experiment

Settings → Experiment exposes the TUI traffic policy controls: unmatched
`off` / `on` / `auto`, direct failure threshold (1–20) and CF region auto-proxy.
It also provides automatic fallback, recovery-round threshold, editable ordered
selector priorities, manual recovery tests and review/removal of learned routes.
Settings belong to the selected profile and activate with Apply or Connect.
Complete `.sakamoto` exports carry host Experiment settings and fallback chains.

The PacketTunnel process owns monitoring, so UI backgrounding does not stop it.
It subscribes to real Libbox connection events, error logs, groups and Clash mode.
Automatic learning uses the shared Go `mobileexperiment` evidence tracker:
correlated unmatched TCP failures, spaced attempts and recent health of the
selected proxy are required. Explicit DIRECT/REJECT rules retain priority.
CF learning needs an explicit core regional-block signal; generic 403s and
challenge pages do not count. HTTPS response content is not intercepted, so the
feature cannot observe every regional-block page seen by a browser.

Fallback rounds use only fresh URL-test results, preserve manual selections and
require consecutive healthy rounds before recovery to a higher priority. Pending
profile edits pause automatic changes. Rule insertion is checked with Libbox;
a rejected reload restores the old runtime. Only committed learned domains are
restored on a cold start. Runtime domains/status remain private App Group files
per profile, outside source sync. Real-device VPN and background behavior require
hardware verification; simulator integration tests do not establish connectivity.

## Virtual location

Settings → Virtual location uses native **MapKit** for place/address search, map selection, numbered route stops and live-position previews. Coordinates remain available under Advanced editing. It supports fixed WGS84 coordinates and multi-point moving routes, accuracy, favorites, explicit enable/disable, certificate installation/trust checking and separate proxy/Core Location diagnostics. Routes run in the PacketTunnel, use monotonic timing and support pause/resume and endpoint hold; reconnects restore a fixed point rather than replaying a route. On iOS through version 26, recognized network-location responses are processed inside the existing PacketTunnel and shared Go runtime; GPS or caches can take precedence. The device CA stays in the App Group's device-only Keychain. See [setup and restoration](../docs/virtual-location-setup.md) and [source-backed feasibility](../docs/virtual-location-feasibility.md).

## Built-in Tailscale: real capabilities

sing-box v1.14.2's Apple builder compiles `protocol/tailscale` (embedded
Tailscale client, gVisor userspace networking) by default — build tags
`with_tailscale with_gvisor ts_omit_logtail ts_omit_ssh ts_omit_taildrop …`.
The endpoint is configured as `{"type": "tailscale", …}` in `endpoints[]`.

**Supported and wired** (each maps to a Libbox v1.14.2 API, verified in the
generated bindings):

| Capability | API |
|---|---|
| Live tailnet status (state, tailnet name, self, peers, exit node) | `CommandClient.SubscribeTailscaleStatus` |
| Pick / clear exit node | `CommandClient.SetTailscaleExitNode` |
| Log out of the tailnet | `CommandClient.TailscaleLogout` |
| Per-peer latency probe (direct vs DERP relay) | `CommandClient.StartTailscalePing` |
| Login | status-driven auth-URL flow (`BackendState == NeedsLogin` + `authURL` → open in browser); optional auth key via Keychain → `TailscaleConfigInjection` at start |
| As routing source | the tailscale endpoint is an outbound/endpoint in the running core; its reachability shows in the peers' online/active facts |

Settings → Tailscale → **Force DERP relay** saves a per-profile transport policy;
use Apply & reconnect after switching it. Old profiles default to normal direct
peer connectivity. The policy travels in `TunnelStartOptions`, outside sing-box
JSON, and survives regeneration. The provider closes the previous service before
changing the shared atomic policy, including when rolling back a failed reload.
The build patches only `debugAlwaysDERP` in a disposable copy of the pinned iOS
Tailscale dependency. Its existing DERP-only bind path substitutes blocking UDP
sockets; other debug knobs remain disabled and the Go module cache is untouched.
Direct-versus-relay peer probes on a signed device remain the runtime check.

**Explicitly unsupported on iOS** (rendered verbatim in the Tailscale tab;
pinned by `TailscaleVocabularyTests`):

- Taildrop (`ts_omit_taildrop` in Apple builds)
- Tailscale SSH (`ts_omit_ssh`)
- serve/funnel (no libbox API)
- login-by-auth-key as a client RPC (it is config input, not an action)
- any external-CLI/system-daemon probing (no such thing on iOS; faking it
  would be fake support)

`TailscaleBackendState` maps the wire strings `NoState / InUseOtherUser /
Stopped / Starting / NeedsLogin / NeedsMachineAuth / Running` and carries
unknown values verbatim (`unrecognized`) instead of guessing.

## State vocabulary: one source of truth

The iOS side consumes the exact words of the macOS TUI
(`Disconnected / Starting / TUNRunning / Reachable / Unverified / Conflict /
Unavailable / Stopping`, probe states, node statuses, `Rule → Global →
Direct`, config states, notice kinds):

```
internal/core (Go constants)
  → pkg/mobilecore (bound alongside libbox in Libbox.xcframework)
  → ios/contract/vocabulary.json (golden, pinned by go test + swift test)
  → SakamotoKit enums (pinned by ContractAlignmentTests)
```

State *logic* (phase folding, mode cycling, probe classification, config
state machine) stays in Go (`internal/core`), is exported through
`pkg/mobilecore` (struct returns flattened into bindable functions:
`MobilecoreProbeStateOf/PathOf/ErrorOf` — gomobile skips struct-returning
funcs), and Swift renders values only. Home honors: TUN running ≠ network
reachable; one failed probe stays Unverified; selected ≠ reachable; mode
changes are the Rule → Global → Direct cycle; unavailable modes surface
"regenerate the config and reconnect" instead of silently no-oping.

## Config sources, generation and Apply

`pkg/mobileconf` is the platform-independent parser (stdlib only, no
sing-box imports). The app and extension link one combined dynamic
`Libbox.xcframework`; the app embeds it in `Frameworks`, and the extension
loads that copy through its `../../Frameworks` runpath. The framework builder
converts the upstream archive into a dylib while preserving the combined
public bindings. Its umbrella header exports both Libbox and Mobilecore APIs
through `import Libbox`. Each process initializes one Go runtime; binding the
packages separately can initialize two runtimes and crash at startup.
Release Swift targets use `-Osize`. The Apple builder applies the ordered
`scripts/go-size-profile.json` compiler policy to Go archive builds through a
private wrapper; installed gomobile/gobind and the module cache stay unchanged.
The policy disables inlining outside its explicit optimized-package list while
preserving standard-library, routing, protocol, crypto and packet-stack settings.
All upstream feature tags and public bindings remain enabled. Changes to this
policy invalidate the native framework CI cache. Run
`python3 scripts/test-mobile-go.py` to check command isolation and override
ordering. Installed-size comparisons must use final signed device bundles;
unsigned and signed binaries have different signature overhead.
`internal/gen` delegates to it, so the iOS importer validates with the exact
host semantics. On device:

- **Import config**: `.conf` URL fetch (URLSession) or Files App document,
  parsed in-process via `MobilecoreParseConfContentJSON` — rule counts,
  pending include/RULE-SET references (masked) and unsupported-section
  notes ([URL Rewrite]/[MITM]/[Script]). A failed fetch/parse keeps the
  last-known-good import (`ConfigStore.commitImport` is the only writer).
- **Policy**: match/action validated by `MobilecoreNormalizePolicyRule`,
  staged on device and compiled during Generate.
- **Nodes & sources**: share links validated by `MobilecoreParseShareLink`
  (credential-free summary, leak-tested), stored nodes.txt-compatible;
  subscription metadata is staged and fetched/decoded during Generate.
  Raw links and URLs render masked until revealed and never enter action
  strings or logs.
- **Generate**: `pkg/mobilegen` reuses `internal/gen` to fetch subscriptions
  and remote rule lists, merge `.conf` includes, nodes and policy, and compile
  binary rule sets in-process. It is bound into the same Libbox archive;
  `mobilecore` remains a pure validation/vocabulary package. Candidates use
  immutable App Group rule snapshot directories and pass Libbox semantic
  validation before replacing the previous saved runtime. Failed generation
  keeps the old runtime. Node-only profiles can generate without a `.conf`.
- **Apply**: the main Config page has one Apply changes action that generates
  changed sources, validates and activates the candidate. Single profiles do
  not need a picker. Rule-source choice, generation without connecting, JSON
  edits and import diagnostics are available under Advanced. File imports
  detect `.sakamoto`, JSON, `.conf` and `nodes.txt` rather than offering a
  separate menu entry for every format.
- **Remote generation**: iOS supplies a URLSession fetcher to Mobilegen so
  importing and generation use Apple's system networking/proxy configuration.
  Each request is bounded, transient failures retry once, and permanent HTTP
  failures keep their stage, host and status in sanitized diagnostics. HTML
  login/challenge pages are rejected as source data. Missing rules never get
  silently omitted from a generated candidate.
- **Activation**: merges Keychain Tailscale authentication at start and activates
  the selected snapshot. It starts a stopped tunnel or reloads a running one;
  queued startup is not marked applied until the provider confirms Running.
  Source sync never auto-connects or publishes generated configs/credentials.
  iCloud discovery preserves runtime-relative names and local dependencies;
  multiple root confs require explicit selection in Config.

Reports cross the gomobile boundary as one JSON string (`[]string` struct
fields and returns are silently skipped by gomobile bind — a silent drop
would fake completeness, so the contract is explicit JSON pinned by Go
tests and mirrored by the Swift `Codable` side).

## iCloud sync: what is real, what is placeholder

`SakamotoKit/ICloudSyncStore.swift` is a faithful port of
`internal/icloud/sync.go` + `sources.go` semantics onto the app's staged
state (docs/icloud.md is the authority):

- **Scope (allowlist + denylist double guard).** Only what the app stages:
  `nodes.txt` (manual share links), `policy.json`, `subscriptions.json`
  (feed metadata — URLs can carry access tokens, which the enable dialog
  names), and `conf/<file>.conf` (the locally imported Shadowrocket conf,
  gated by the include-conf consent). NEVER synced — rejected by name at any
  depth (`ICloudSyncPaths.isValidSourceName`, the `ValidSourceName` port):
  generated config.json, `.srs`, `*.db`, sockets/locks, logs, key material
  (`.key/.pem`), `auth.json`/`secrets.zsh`, API-rotation state, the sync's
  own `icloud-state.json`, hidden/traversal components, the `logs/` top
  dir. Generated sing-box content and the Keychain auth key never enter the
  payload at all.
- **Conflict rules.** sha256 baseline in the app-support
  `icloud-state.json`; one-sided first use copies; identical sides refresh
  the baseline; both sides changed without a shared baseline → the pass
  STOPS with a `.conflict` status naming the files — nothing is ever
  overwritten; deletions are not propagated and a cloud-side deletion stops
  the pass instead of being silently restored; the whole graph is
  preflighted before any copy; a mid-pass failure keeps completed baselines.
- **Real iCloud, no fakery.** `FileManager.url(forUbiquityContainerIdentifier:)`
  resolves the container; cloud writes/reads go through `NSFileCoordinator`
  with atomic (temp+rename) writes, mode 0600 / dirs 0700; symlinks refused.
  No account/entitlement → status `unavailable`, local features untouched.
  No UserDefaults is pretending to be a cloud.
- **Unit-tested in memory.** 19 tests (`ICloudSyncTests`) cover the denylist,
  include parsing, baseline, conflict, deletion, mid-pass failure, symlink
  refusal, size caps and a two-device convergence scenario — filesystem and
  clock are injected protocols, so no test touches iCloud.

**Placeholder until a real Team signs the app:** the ubiquity container id
`iCloud.com.pidal.sakamoto` (three places, replaced together:
`App/Sakamoto.entitlements`, the `NSUbiquitousContainers` entry in
`project.yml`, `UbiquityICloudContainer.placeholderContainerID`). The
`com.apple.developer.icloud-*` entitlements are real declarations; Apple
grants the iCloud capability only to a provisioned Team — until then sync
reports `unavailable` instead of pretending. The PacketTunnel target
deliberately has NO iCloud entitlements: sync is an app-process feature.

## Directory map

| Path | What |
|---|---|
| `project.yml` | XcodeGen source of truth (targets, entitlements wiring, frameworks). The `.xcodeproj` is generated, git-ignored. |
| `App/Sources/` | App-target sources (compiled by Xcode only): entry, Home/Config/Data/Settings/About, Tailscale tool page, `ConfigStore` (saved config + state machine), LibboxCoreCommanding, TailscaleController, Keychain store, app-process `LibboxSetup` |
| `Extension/` | Tunnel-target sources: `SakamotoPacketTunnelProvider`, `ExtensionPlatformInterface`, `ExtensionSupport` (all carry upstream GPLv3 headers) |
| `Sources/SakamotoKit/` | SwiftPM vocabulary (`Vocabulary`, `TailscaleVocabulary`, `DataVocabulary`, `SettingsSemantics`, `TailscaleEndpointProvisioning`), IPC codec, `TunnelStartOptions`, `CoreCommanding` protocol, iCloud sync core (`ICloudSyncVocabulary/Filesystem/Store`) |
| `Sources/SakamotoNE/` | `NETunnelController` (NEVPNManager / provider messages) |
| `Tests/SakamotoKitTests/` | monitoring demand, recovery result windows and probe backoff policy |
| `contract/vocabulary.json` | golden generated from Go |
| `scripts/build-libbox.sh` | reproducible Libbox.xcframework build (see notes below) |
| `scripts/build-mobilecore.sh` | compatibility alias for the combined bind |
| `scripts/flatten-gomobile-framework.sh` | gomobile deep→shallow bundle fix (required for Xcode 26 embedding) |
| `Frameworks/` | built xcframeworks — **git-ignored, never committed** |

## Build from clean (verified sequence)

```sh
# From the repository root (Xcode must already be installed).
mise trust
mise install
mise run ios:build

# Fast verification when frameworks already exist:
mise run ios:verify

# Regenerate both platforms' icons:
mise run icons
```

## CI

`.github/workflows/ios.yml` runs on iOS-related pushes and pull requests, and
supports `workflow_dispatch`. It uses a macOS runner with Apple-provided
Xcode; mise owns Go, Python, pinned gomobile, and task-scoped XcodeGen.
CI caches Go modules and generated native frameworks (keyed by Xcode build
and project inputs), then runs the same `mise run ios:verify` task as local
development. There is no separate Homebrew XcodeGen installation.

The workflow verifies Swift policy tests, framework bundle layout, and an
unsigned simulator build. It does not claim a signed device build: that still
requires a real Apple Team, provisioning, NetworkExtension capability, and
iCloud entitlements.

## Packaging through mise

After `mise run ios:build`, package the simulator app:

```bash
mise run ios:package
```

Output: `ios/build/Sakamoto-simulator.zip` plus SHA-256. CI uploads both as
`sakamoto-ios-simulator-<commit>`. Unzip and install the `.app` into a booted
iOS simulator with `xcrun simctl install booted Sakamoto.app`. This bundle
cannot be installed on an iPhone and cannot run a real VPN tunnel.

Device packaging uses a real signing Team and provisioned App IDs, app
group, NetworkExtension and app-only iCloud capabilities:

```bash
IOS_DEVELOPMENT_TEAM=YOUR_TEAM_ID mise run ios:archive
IOS_EXPORT_OPTIONS_PLIST=/absolute/path/ExportOptions.plist mise run ios:ipa
```

Outputs: `ios/build/Sakamoto.xcarchive` and `ios/build/ipa/*.ipa`.
Use an export-options plist matching your distribution method and profiles
(App Store Connect, development, or ad hoc). By default certificates and profiles
must already be installed. Set `IOS_ALLOW_PROVISIONING_UPDATES=1` to let Xcode
use your signed-in Apple account for automatic provisioning.

For an App Store Connect Team without registered devices, prepare the archive
without a development profile, then export with distribution signing:

```bash
mise run ios:store-archive
IOS_ALLOW_PROVISIONING_UPDATES=1 \
IOS_EXPORT_OPTIONS_PLIST=/absolute/path/ExportOptions.plist mise run ios:ipa
```

The store archive has an ad-hoc signature preserving each target's declared
entitlements; it is not installable or distributable until export succeeds.
Export options use `method: app-store-connect`, `teamID`, automatic signing and
`destination: export` (IPA) or `destination: upload` (App Store Connect upload).
Set `testFlightInternalTestingOnly: true` for an internal-only TestFlight build.
Always verify the exported app and extensions retain NetworkExtension, App Group
and app-only production iCloud entitlements. The registered Widgets bundle ID is
`com.pidal.sakamoto.WidgetExtension`; the previous `.Widgets` identifier was
unavailable during registration. The provisioned Team is `6Y2YB464VU`. Build output and the
optional `ios/ExportOptions.local.plist` are ignored by git. No signed IPA
is uploaded by CI until signing credentials are configured separately.

## Signing: what is placeholder, what is real

- Bundle IDs `com.pidal.sakamoto` / `com.pidal.sakamoto.PacketTunnel` and app
  group `group.com.pidal.sakamoto` are **development placeholders** (set in
  `project.yml`, the entitlements files, and mirrored into each target's
  Info.plist via `SakamotoAppGroupIdentifier` / `SakamotoProviderBundleIdentifier`).
  Replace all four places together.
- `DEVELOPMENT_TEAM` is empty in `project.yml`; set it (or an xcconfig) for
  device builds.
- The entitlements are **real declarations**: `packet-tunnel-provider` under
  `com.apple.developer.networking.networkextension`, plus `application-groups`.
  There is no stub path: Apple grants the NetworkExtension entitlement only
  through a provisioned profile for a real Team. Until then:
  - unsigned simulator build: works (`CODE_SIGNING_ALLOWED=NO`), the VPN
    UI/NE APIs are compile-time real but cannot start a tunnel;
  - device build: blocked on Team + capabilities — a documented blocker, not
    a pass.

## Device verification steps

The paid Team `6Y2YB464VU` now owns the App, PacketTunnel and WidgetExtension
identifiers, the shared App Group and the app-only iCloud container. Distribution
export has verified these grants. The empty default development Team keeps
simulator builds independent of a local Apple account.

1. Set `IOS_DEVELOPMENT_TEAM=6Y2YB464VU` for a development archive, with a
   registered test device and matching development profiles; refresh provisioning
   with `IOS_ALLOW_PROVISIONING_UPDATES=1` if necessary.
2. Install the TestFlight build or the development build. App and tunnel require
   NetworkExtension and the shared App Group; iCloud Documents belongs only to
   the app, while Widgets uses the App Group.
3. Run on device; paste a generated sing-box config (or one produced by
   `sakamoto` on the host) in Config → Save → Regenerate + Reconnect.
4. Optional: store a Tailscale auth key (Tailscale tab) — or leave it empty
   and use the auth-URL login flow on first status.
5. Config generation on-device (internal/gen via mobilecore) remains the
   known follow-up; the Config screen states this boundary in-product.
