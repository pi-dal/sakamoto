# Mobile stability and repair contract

This document extends `stability-recovery.md` to iOS and Android. Working-source implementation and published app capabilities are separate facts.

## Failure scenarios (recorded before implementation)

The integration lane must exercise these failures before accepting recovery behavior:

1. A process dies after persisting Starting or Running; the next process must consume the same durable consecutive-failure budget. Reopening the app must not erase it.
2. Three retry attempts exhaust the automatic budget. Backoff is 2, 4, 8 seconds; failed starts count. Only an explicit user start/repair or five minutes of the same verified core clears the episode.
3. Stop arrives during native startup or configuration reload. It invalidates work immediately; late native results cannot publish Running, reopen TUN, reset a stop hold, or restart the service.
4. A stale stable-timer, repair response or operation ticket belongs to a predecessor. It cannot alter the current journal or promote its configuration.
5. A healthy core is checked/repaired. Its running instance and existing traffic remain intact. An unreachable website alone does not restart it.
6. A core is alive but its control path is unavailable. Default repair reports degraded; reconnection requires the explicit Reconnect action and confirmed teardown before starting another instance.
7. Journal corruption or inability to persist recovery state prevents automatic startup. Error messages must not contain configuration, credentials or source URLs.
8. Local files referenced by a retained profile are removed or changed. A stable configuration snapshot retains its own assets, validates all hashes, and is revalidated by the installed native core before reuse.
9. The app was updated. Installed app, shared recovery protocol, native core version and running instance are reported separately; mobile configuration recovery never claims to restore an old engine binary.
10. A repair is queued, not completed. Starting is not repaired; a confirmed core instance is distinct from a DNS/HTTPS reachability check.
11. Explicit disconnect cancels recovery, including app-side pending work. iOS disconnect disables on-demand. Android retains START_NOT_STICKY and respects system VPN revocation; Always-on/lockdown remain system policy.
12. Neither platform introduces high-frequency background probing. Stable promotion uses a single delayed check, canceled on stop/replacement.
13. iOS receives only one automatic relaunch after an unclean exit. That invocation must honor the persisted 2/4/8-second backoff and then admit one start, without depending on a second OS launch. Blocked, held, corrupt or unreadable journals must fail immediately; no retry may reset the episode.
14. Stop or task cancellation arrives during admission backoff. The pending admission must exit promptly without opening the core, consuming another attempt or clearing the manual stop hold. A malformed or implausible deadline must not keep the extension starting indefinitely.
15. A provider stop or system disconnect error is followed by a successful startup. The current error may clear, but bounded, sanitized incident history must remain available. A late system-error response must not publish an obsolete disconnected state over a running connection.
16. Repeated OS-owned network loss, handoff, sleep, idle timeout, VPN supersession, user-session changes and app updates must not consume the core-crash budget. Suspending preserves prior real failures and invalidates old tickets; it cannot reset an exhausted budget or a manual stop hold.
17. A DNS refresh overlaps a stop or replacement. Refresh revalidates the captured settings after every callback and leaves the tunnel active if reapplying them fails.
18. Memory pressure, sleep/wake, reload and automatic fallback events must leave bounded evidence without adding periodic background probes. An unclean journal marker may establish an unexpected exit, but must never be labeled as jetsam without OS evidence.
19. An iOS memory warning arrives while the extension is near its 50 MiB ceiling. The provider returns freed Go heap to the OS off the main actor, at most once per 30 seconds, without closing connections or replacing the native core. Critical pressure is left to the native protection, which already releases memory. Repeated warnings must not cause release storms.
20. Under warning or critical pressure, in-extension learning evidence (Connections and Log subscriptions) pauses while the Group/ClashMode fallback channel stays attached. Return to normal resumes evidence. Callbacks from a replaced attachment must not mark the new one disconnected. Out-of-order pressure transitions must not leave evidence paused after normal or resume it during pressure. A runner created during pressure starts paused. Stop wins over any pending pressure change. A recovery round interrupted by the swap reports interruption, not failure.
21. A critical-pressure snapshot must not serialize Go profiles inside the extension. Runtime statistics and connection summaries remain. Manual and post-reset reports still include all six profiles. Upstream drift in the patched report code fails the build instead of silently dropping the guard.

## Common semantics

The shared Go recovery policy owns the durable episode, backoff, stable interval, generation fencing, private configuration snapshots and repair decisions. Swift and Kotlin perform platform VPN operations and render its results. The status/result vocabulary matches desktop repair: healthy, repaired, degraded, stopped, starting, blocked, failed; action and verified are independent fields.

A native running instance confirms core service liveness. DNS/TLS/HTTPS checks remain separate observations and are never inferred from VPN status. Retained mobile profiles use the currently installed signed core, undergo native preflight again, and pause learning while recovering an immutable configuration. Android native fatal signals can kill the app process; recovery resumes when Android or the user next launches it. iOS extension relaunch is owned by NetworkExtension. This is bounded admission and repair, not a promise that an app can schedule itself after every OS termination.

## Independent escape

An app-side Reconnect uses system VPN stop before starting again and waits for confirmed teardown. iOS Settings > VPN and Android Settings > Network > VPN remain available independently of the in-app native bridge. On iOS, disabling the profile's on-demand connection prevents immediate reactivation. Android Always-on and Block connections without VPN must be changed in Android settings when ordinary networking is desired.

Private journals and retained profiles stay in the app container/app group, are excluded from cloud/source sync and Android backup, and are never included in public diagnostics. iOS marks the recovery directory excluded from system backup.

## Implemented entry points

Home exposes **Check and repair VPN** on both platforms. Connection details exposes **Check core only** and the native core identity/recovery protocol. A healthy native instance is retained. A degraded result offers a confirmed **Reconnect VPN** action, which waits up to ten seconds for teardown before starting another service. A queued start remains unverified; repair waits for a fresh running native instance and reports incomplete verification separately. DNS/TLS/HTTPS remains **Check connection**.

Starting/Stopping states do not permit another repair. Disconnect remains usable while native startup or repair is pending. Pending app repair requests and platform startup callbacks carry generations; manual stop supersedes them before native lifecycle waits. Android closes the published TUN fd immediately, rejects late fd publication, and keeps native create/reload/close on one lifecycle worker. Native reload ACK is returned only after completion; preflight failure retains the old native instance, and failed replacement restores the previous captured profile with learning paused. iOS provider IPC has a three-second ping deadline and guards against late/double replies; app-side system disconnect does not require a provider response.

The Go journal lives at `recovery/mobile/mobile-runtime.json`, and immutable configuration/assets at `recovery/mobile-profiles/`. Admission is saved before entering the native core. An unclean Starting/Running marker consumes the persisted episode on the next automatic launch. Platform relaunch scheduling is owned by iOS/Android; the apps do not promise to launch themselves after every fatal signal. Explicit repair may archive a corrupt private regular journal and reset it; automatic launches never do so. Unsafe/unreadable files remain an error.

The packet tunnel injects the device Tailscale auth key immediately before native startup. On iOS, system VPN preferences hold the profile ID and digest of a protected app-group payload. Open the updated app to migrate legacy VPN preferences, then apply the profile. The updated native recovery bridge removes credential-bearing legacy snapshot payloads on startup. Previously exported copies require separate cleanup or key revocation.

Automatic fallback compares the requested and retained routes, DNS settings, inbounds, outbounds, endpoints and the contents of local rule/TLS inputs. A policy mismatch or an unverifiable input blocks fallback. iOS also checks the profile ID and DERP setting. Regenerate pending sources before repair.

Snapshots stream local rule/TLS inputs into private retained assets, rewrite their paths, and start the native core from those captured bytes. A prepared replacement cannot delete the active core's assets or receive a stable receipt before native application. Stable promotion requires five minutes of the same confirmed instance, unchanged captured inputs, and verified snapshot hashes. Retention preserves current dependencies and a predecessor. Learning pauses during fallback so newly staged rules cannot overwrite the recovered runtime. Staged UI configuration is not reported as applied when a different retained profile is running.

Recovery protocol **1**, native core version, and running instance are independent facts. Both native builders validate the pinned upstream source and embed **`1.14.2-sakamoto`** through the upstream linker flags, rather than relying on a missing Git tag in a temporary module copy; native integration tests assert that the loaded library reports it. iOS app/extension and Android JNI bind `pkg/mobilecore` alongside libbox in one Go runtime per process. Platform recovery never installs or executes an unsigned/previous engine. Android's current native service shares the app process: an irrecoverably hung native call may require Android App info > Force stop, then reopening the app; system VPN settings remain available to release routing. Do not start a second core while shutdown is unconfirmed.

## iOS automatic relaunch and disconnect evidence

An unclean provider exit leaves a Starting/Running marker. Previously the first OS relaunch called `Begin(false)`, which persisted a failure and a future retry deadline, then immediately rejected the launch. There was no caller waiting for that deadline, so recovery depended on another launch by NetworkExtension. The native integration scenario reproduced this rejection before the fix.

The provider now waits within that same launch for the journal's bounded 2/4/8-second backoff, then requests admission once more. The shared Go journal still owns the budget. Stop and task cancellation abort the wait; blocked, held, corrupt or implausibly distant deadlines do not retry. This does not enable on-demand, schedule a new extension process, reset the episode or guarantee a relaunch after jetsam.

Provider stop reasons (including the numeric system reason and core identity), startup, running, network changes and errors retain a private bounded history. Clearing the current error after a successful start does not erase that history. App and provider use separate history slots. Data shows retained events when the native log stream is unavailable. Stopped-state observations and foreground refresh also fetch the system disconnect error with a three-second deadline, and reject obsolete callbacks after a status transition. Histories retain at most 24 visible entries, with URLs redacted; they do not capture configurations or credentials.

### System stops, DNS restoration and automatic selection

OS lifecycle stops are distinct from core failures. No-network, unrecoverable network change, idle timeout, supersession by another VPN, user-session changes, system sleep and app update use the shared journal's `Suspend` operation. It records a stopped owner and invalidates old tickets without consuming or clearing the existing crash budget. User/provider/configuration disable and configuration removal retain the explicit stop hold. Provider/configuration/connection/internal failures and unknown reasons retain bounded crash recovery. Suspension cannot convert an already-failed core into a clean stop or clear failed-fallback blocking. The former failure-only stop path and a recovery round continuing after a mode change were both reproduced by regression scenarios before correction.

The iOS DNS refresh reapplies the installed network settings in place. It checks ownership after each system callback and retries once while the captured settings remain current. Two failures leave the existing tunnel in place and record a refresh failure. The system controls when cached DNS answers expire. The native test exercises callback failures and replacement during refresh.

Fallback rounds recheck cancellation, Rule mode, connectivity and pending edits before each selection after an awaited native operation. This prevents a later group from being changed after the user switches to Direct/Global or stops the round. Applied automatic changes retain an event explaining that existing connections may restart. This does not promise to cancel an RPC already accepted by the native core.

Memory footprint is sampled at startup/running/stop, sleep/wake, reload and OS memory-pressure events, without a new periodic probe. An unclean previous journal marker records an unexpected exit with cause unknown. On lifecycle and foreground provider-ping demand, a bounded 64 KiB tail read extracts only numeric native memory-reset events from `Working/oom_draft/events.jsonl`; malformed/partial lines, report-only events and symlink files are ignored. Config, logs and heap snapshots in the OOM report remain private and are not read into the history. Native resets can therefore be distinguished from OS termination even while VPN status remains connected. Absence of a recorded pressure/reset event does not exclude jetsam.

An OS memory warning makes the provider return freed Go heap (`mobilecore.ReleaseMemory`) on the pressure queue at most once per 30 seconds and record the footprint before and after. Warning or critical pressure pauses in-extension learning evidence by reattaching the provider's command client with Group/ClashMode only; normal pressure restores Connections/Log. Fallback, the running core, its connections and learned rules are unchanged. The private iOS libbox build skips the six Go profiles for automatic critical-pressure snapshots (`ios/scripts/patch-libbox-profile.py`); manual and post-reset reports keep them. This reduces allocation at the edge; it does not lower the idle baseline.

Other possible transport failures still require incident evidence: node/server downtime or credentials, NAT/UDP idle expiry, DERP/peer reachability, captive portals and DNS interception, and MTU/IPv6 path differences. A live core with failed traffic is distinct from a provider process exit. This change does not raise memory limits, disable OOM protection or change default node/MTU/on-demand policy without evidence.

Run the isolated simulator scenarios using the project's XcodeGen version and an explicitly selected test simulator:

```sh
mise exec xcodegen@2.46.0 -- xcodegen generate --spec ios/project-native-tests.yml
xcodebuild -project ios/SakamotoNativeTests.xcodeproj -scheme SakamotoNativeTests \
  -destination "platform=iOS Simulator,id=$SAKAMOTO_TEST_SIMULATOR" \
  -resultBundlePath /tmp/sakamoto-disconnect.xcresult \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
  -only-testing:SakamotoNativeTests/NativeRecoveryIntegrationTests \
  -only-testing:SakamotoNativeTests/NativeNetworkRecoveryIntegrationTests \
  -only-testing:SakamotoNativeTests/NativeLearningIntegrationTests \
  -only-testing:SakamotoNativeTests/NativePowerIntegrationTests test
```

The result bundle retains `ios-automatic-relaunch`, `ios-admission-boundaries`, `ios-disconnect-history`, `ios-system-stop-policy`, `ios-dns-restore-transactions`, `ios-fallback-mode-change`, `ios-runtime-memory-evidence`, `ios-native-memory-reset-evidence`, `ios-memory-pressure-response`, `mobile-learning-transactions`, `mobile-core-recovery` and `power-observation` attachments. These exercise the actual native bridge/private journal, bounded admission, cancellation, corruption, retained diagnostics and live core/command transport. They do not establish the cause of a particular phone's disconnect or test physical NetworkExtension memory pressure: OS pressure needs root to simulate, so `ios-memory-pressure-response` feeds the provider's responder the dispatch-source transitions directly. `SAKAMOTO_TEST_ARTIFACT_DIR=<dir> python3 ios/scripts/test-libbox-profile.py` checks the profile patch for drift, idempotence and pressure/reset/manual snapshot contents, producing `ios-oom-snapshot-profiles.json`. Capture device jetsam/crash and retained events to distinguish process termination from libbox memory-protection resets or ordinary network handoff.

## Repeatable verification

Run the Go process/filesystem fault lane with a persistent artifact directory:

```sh
SAKAMOTO_RECOVERY_ARTIFACT_DIR=/tmp/sakamoto-mobile-recovery/e2e \
  go test -race ./internal/recovery ./internal/restorepoint ./internal/svc \
  -run 'TestMobileRecovery|TestRecovery|TestRepair' -count=1 -timeout=90s
```

The iOS `project-native-tests.yml` scheme includes `NativeRecoveryIntegrationTests`: real libbox service/command transport plus shared admission, stable-interval rejection, stop holds, generation rejection and failed-fallback blocking. Its `mobile-core-recovery` JSON attachment records native identity and outcomes. This simulator lane does not claim to exercise a real NetworkExtension TUN or OS jetsam relaunch. `SakamotoEditorUITests/RecoveryUITests` separately checks the actual Home entry and read-only check interaction, including an explicit unavailable result when simulator NetworkExtension IPC cannot be used; screenshot attachments record both states.

Android `NativeBindingSmokeTest -e recovery true` exercises the real JNI core and shared recovery contract. The separate **isolated, consented emulator only** lane uses `-e recoveryVpn true`; it starts a real foreground VpnService/TUN, stops during native startup at several timings, clicks the Home repair entry, verifies retained healthy identity, rejects missing staged files without replacing the live core, forces a native bind failure and verifies configuration rollback, then explicitly reconnects. Receipts are `cache/mobile-core-recovery.json` and `cache/mobile-vpn-recovery.json`, plus `cache/mobile-recovery-home.png`. It preserves and restores fixture configuration/recovery files and refuses a preexisting VPN owner.

```sh
adb -s <isolated-emulator> shell appops set com.pidal.sakamoto ACTIVATE_VPN allow
adb -s <isolated-emulator> shell am instrument -w -e recovery true -e recoveryVpn true \
  com.pidal.sakamoto.test/com.pidal.sakamoto.NativeBindingSmokeTest
```

The source verification entry points enumerate `cmd`, `internal`, `pkg` and `tools` explicitly. Generated investigative Go files under ignored `ios/build` directories are not application source and must not alter module dependencies or verification results.

## Private libbox patches and native suites

`mise run mobile:patches` applies each private patch to a disposable copy of the pinned sing-box and Tailscale modules. It runs `scripts/test-libbox-patches.py` (configuration snapshot, builder, iOS patch stack, DERP), `scripts/test-libbox-network.py` and `ios/scripts/test-libbox-profile.py`. The iOS workflow runs it on every change, including framework cache hits. The snapshot patch stops libbox from writing the runtime configuration, which contains the injected Tailscale auth key and node credentials, to `configuration.json` and its crash, OOM and power report copies. It deletes copies left by older builds on each start. Both build scripts refuse a Go release other than the one in `mise.toml` unless `LIBBOX_ALLOW_GO_VERSION=1`. The Apple builder drops only `with_usbip`, because sing-box subscriptions can carry naive, OpenVPN and OpenConnect outbounds.

`ios/scripts/run-native-suite.sh [result-dir]` runs every self-contained `SakamotoNativeTests` class. It then generates the host exports and runs the profile-isolation orchestrators (`check-ios-profile-vpn.py`, `check-ios-s3-profile.py`, `check-ios-stale-draft.py`), which install their own fixtures. Set `SAKAMOTO_TEST_SIMULATOR` to reuse a simulator, and `SAKAMOTO_NATIVE_STAGES=1` to skip the fixture stage.

On-device generation keeps GeoIP rule sets in the app's Application Support `GeoIP` directory, excluded from backups. A cached file younger than seven days is used without network access. An older one is refreshed and kept if the refresh fails. Every download must parse as a binary rule set before it is used or cached. Desktop replaces an invalid `geoip-*.srs` left by older builds. `go test ./pkg/mobilegen -run GeoIP` with `SAKAMOTO_TEST_ARTIFACT_DIR` writes `mobile-geoip-cache.json`.
