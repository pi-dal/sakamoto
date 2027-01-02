# Changelog

All notable changes across **sakamoto** — the macOS CLI / TUI (`v*`), cross-platform Desktop tray client (`desktop-v*`), native iOS client (`ios-v*`), and native Android client (`android-v*`) — are documented here.

- Detailed macOS/Windows/Linux Desktop release notes also live in [`desktop/RELEASE_NOTES.md`](desktop/RELEASE_NOTES.md).
- Binary and signed mobile artifacts are published on [GitHub Releases](https://github.com/pi-dal/sakamoto/releases).

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

---

## CLI, TUI & Desktop Releases (`v*` / `desktop-v*`)

### [0.2.39] — 2026-12-30 (`v0.2.39`, `desktop-v0.2.39`)
#### Added
- Exposed `generator_version` in supervisor `info` and regeneration repair results, routing lagging resident services to **Update service and apply…** in the desktop client.
- Extended `sakamoto service-update --check` to verify live running supervisor and watcher versions, capabilities, and `launchd` paths over their control sockets.
#### Fixed
- Guarded `sakamoto repair --regenerate` against stale resident supervisors (`service_upgrade_required` when lacking `tailscale-optimize-v1`), preventing legacy services from dropping `direct-tailscale` and `ts-dns` bindings.

### [0.2.38] — 2026-12-30 (`v0.2.38`, `desktop-v0.2.38`)
#### Added
- Added opt-in `s3_auto_apply: true` in `sakamoto.yaml` on macOS to regenerate and apply newly downloaded S3 configuration sources on a running tunnel while respecting disconnects and revoked consent.
#### Fixed
- Handled weak ETags from Cloudflare R2 during S3 sync so local edits upload without false HTTP `412` conflicts while genuine concurrent remote edits still block overwrites.

### [0.2.37] — 2026-12-24 (`v0.2.37`, `desktop-v0.2.37`)
#### Performance
- Eliminated idle polling and redundant wakeups across Desktop, TUI, supervisor, watcher, and config generator: parked VPN conflict timers while disconnected, gated `scutil --nc list` probes behind `utun*` changes, progressively backed off healthy watcher probes (`30s → 300s`), emitted 10-minute `idle_timeout` on `urltest` groups, and scoped TUI `Connections`/`Log` streams to the active `Data` page.

### [0.2.36] — 2026-12-20 (`v0.2.36`, `desktop-v0.2.36`)
#### Fixed
- Skipped macOS host Tailscale interface detection during `MobileProvider` export generation so host `utun` bindings never leak into iOS or Android configurations using embedded Tailscale endpoints.

### [0.2.35] — 2026-12-20 (`v0.2.35`, `desktop-v0.2.35`)
#### Fixed
- Restored Tailscale peer connectivity and MagicDNS (`*.ts.net`) alongside Sakamoto's TUN, local mixed proxy, and protected DNS on macOS via dynamic Tailscale tunnel detection, dedicated `direct-tailscale` outbound, high-priority `100.64.0.0/10` / `fd7a:115c:a1e0::/48` / `.ts.net` split rules, and direct `ts-dns` (`100.100.100.100`) interface binding.

### [0.2.34] — 2026-12-17 (`v0.2.34`, `desktop-v0.2.34`)
#### Performance
- Cached configuration, regional-DNS, and VPN-conflict checks by file/lifecycle identity; reused active gRPC stream clients for mode switches, selections, and URL tests; removed global generator lock serialization across network fetches; aligned Go 1.27.3 compiler size policy across all packaged binaries.

### [0.2.33] — 2026-12-06 (`v0.2.33`, `desktop-v0.2.33`)
#### Performance
- Removed per-frame disk reads in menu bar and TUI views, replaced quadratic rendering/scanning loops with single-pass shallow copies, parallelized subscription/GeoIP/Tailscale generation, and moved URL testing off the selection event loop with bounded concurrency.

### [0.2.32] — 2026-12-03 (`v0.2.32`, `desktop-v0.2.32`)
#### Added
- Added Shadowsocks chain exits, cross-device settings sync, and active memory-pressure response across shared core components.

### [0.2.30 – 0.2.31] — 2026-11-17 to 2026-11-20 (`v0.2.30`–`v0.2.31`, `desktop-v0.2.30`–`desktop-v0.2.31`)
#### Security & Fixed
- Protected regional DNS during bootstrap, route learning, and recovery, and preserved routing and privacy settings across profile updates.

### [0.2.27 – 0.2.29] — 2026-11-12 to 2026-11-17 (`v0.2.28`, `desktop-v0.2.27`–`desktop-v0.2.29`)
#### Added
- Opened macOS Desktop **Settings** in a dedicated window (`⌘,` or tray menu), added searchable automatic-group (`RealityAuto` / `OthersAuto`) node exclusion switches in Desktop Settings, and enabled editing manual node remark/address/port in TUI without replacing share links.

### [0.2.25 – 0.2.26] — 2026-11-06 to 2026-11-11 (`v0.2.26`, `desktop-v0.2.25`–`desktop-v0.2.26`)
#### Added
- Supported generic leaf proxy chain exits (VLESS, VMess, Trojan alongside SOCKS/HTTP) with loop/missing-exit fail-closed checks and explicit Desktop policy apply/service-upgrade workflows.

### [0.2.22 – 0.2.24] — 2026-10-23 to 2026-11-06 (`desktop-v0.2.22`–`desktop-v0.2.24`)
#### Added
- Added live searchable **Connections** inspection (`0.2.22`), validated persistent configuration editing in Desktop Settings (`0.2.23`), and learning-history review plus node/subscription/routing-policy management in the Desktop panel (`0.2.24`).

### [0.2.17 – 0.2.21] — 2026-10-22 to 2026-10-23 (`v0.2.17`–`v0.2.21`, `desktop-v0.2.18`–`desktop-v0.2.21`)
#### Added
- Introduced the signed/notarized cross-platform Desktop client (`desktop-v0.2.18`+), Radix color and concise-copy UI refinement, verified configuration recovery and controlled `service-update`, bounded core repair/offline rescue, and live route learning without restarting TUN.

### [0.1.0 – 0.2.16] — 2026-09-29 to 2026-10-21 (`v0.1.0`–`v0.2.16`)
#### Added
- Initial macOS `sing-box` CLI, supervisor daemon, watcher, and SGR-mouse terminal UI (`v0.1.0`), Shadowrocket `.conf` and relative-include import, protected opt-in system DNS takeover/restore, automatic URL-test fallback, S3 and iCloud source sync, and smaller native macOS packages.

---

## Native iOS Releases (`ios-v*`)

### [ios-v0.1.37 – ios-v0.1.42] — 2026-12-28 to 2026-12-30 (Builds 47–52)
#### Added & Fixed
- Added S3 and iCloud conflict resolution with diff-block, semantic-combine, specific-source, and structured text editors (`0.1.37`–`0.1.39`), normalized weak Cloudflare R2 ETags and HTTP `412` conflict refreshes (`0.1.41`), kept URL-imported configs local, eliminated conflict-sheet lag (`0.1.40`), and drove conflict sheets via `.sheet(item:)` for clean auto-dismiss on Apply (`0.1.42`).

### [ios-v0.1.33 – ios-v0.1.36] — 2026-12-06 to 2026-12-24 (Builds 43–46)
#### Performance & Fixed
- Validated reachable `.conf` include graphs and resolved remote relative includes (`0.1.35`), reduced idle/sleep/background energy usage (`0.1.36`), wired the shared Go bridge while skipping redundant Network Extension config checks and coalescing state streams (`0.1.34`), and eliminated SwiftUI quadratic JSON parsing and background wakeups (`0.1.33`).

### [ios-v0.1.27 – ios-v0.1.32] — 2026-11-16 to 2026-12-03
#### Added & Fixed
- Added Shadowsocks chain exits, settings sync, and Packet Tunnel memory-pressure response (`0.1.32`), preserved routing/privacy across profile updates and protected regional DNS (`0.1.29`–`0.1.30`), fixed Go 1.27 `Libbox` memory-profiler crashes and shared iCloud Drive transfer status (`0.1.28`), and added disconnect recovery with preserved incident diagnostics (`0.1.27`).

### [ios-v0.1.2 – ios-v0.1.26] — 2026-10-09 to 2026-11-11
#### Added
- Native iOS/iPadOS client and Network Extension with Shadowrocket import, embedded Tailscale endpoint diagnostics (`0.1.23`), live route learning without tunnel restarts (`0.1.22`), native node/group/policy editors and in-app TestFlight/App Store update checks (`0.1.17`+), paged virtual-location and timed map-route simulation (`0.1.7`–`0.1.16`), and generic proxy chain exits (`0.1.26`).

---

## Native Android Releases (`android-v*`)

### [android-v0.1.24 – android-v0.1.26] — 2026-12-06 to 2026-12-24
#### Performance & Fixed
- Reduced idle/sleep/background battery usage across mobile tunnels (`0.1.26` / `0.2.37` train), wired the shared Go bridge while eliminating rule-set copies and `DataFragment` polling (`0.1.25`), and cached staged configurations to cut widget/reload overhead and lifecycle leaks (`0.1.24`).

### [android-v0.1.19 – android-v0.1.23] — 2026-11-06 to 2026-12-03
#### Added & Security
- Added Shadowsocks chain exits, settings sync, and memory-pressure handling (`0.1.23`), regional DNS bootstrap/recovery protection and profile-update privacy preservation (`0.1.21`–`0.1.22`), generic proxy chain exits (`0.1.20`), and native learning/source management (`0.1.19`).

### [android-v0.1.0 – android-v0.1.18] — 2026-10-06 to 2026-10-22
#### Added
- Initial native Android client and S3 source sync (`0.1.0`), embedded Tailscale transport and virtual-location / timed map-route wizard (`0.1.5`–`0.1.12`), native node/group/policy editors and signature-verified GitHub APK self-updater (`0.1.13`+), automatic-group exclusion persistence (`0.1.14`), on-demand state observation (`0.1.16`), live route learning (`0.1.17`), and bounded core recovery/offline repair (`0.1.18`).
