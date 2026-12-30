# Desktop 0.2.39

Configuration regeneration on macOS now checks the running background supervisor before rewriting `config.json`:

- Rejects `sakamoto repair --regenerate` with `service_upgrade_required` when the resident supervisor's generator version lags the installed binary or lacks `tailscale-optimize-v1`, preserving active `direct-tailscale` and `ts-dns` interface bindings instead of silently applying a legacy config.
- Reports `generator_version` in supervisor `info` and regeneration repair results, and routes lagging resident supervisors to **Update service and apply…** in the desktop client.
- Updates `sakamoto service-update --check` to verify the live running supervisor (and watcher when present) over their control sockets against the installed binary version, capability set, and launchd executable path.

After upgrading the CLI or desktop app, run `sakamoto service-update --reconnect --regenerate` in a terminal to align the resident background service before regenerating configurations.

# Desktop 0.2.38

S3 sync now handles weak ETags from Cloudflare R2. Local edits can upload without a false HTTP 412 conflict, while a concurrent remote change still blocks the upload.

On macOS, set the top-level option `s3_auto_apply: true` in `sakamoto.yaml` to apply newly downloaded sources to a running tunnel. This is off by default. Manual sync, uploads and unchanged passes leave the tunnel alone. A stopped or disconnecting tunnel stays disconnected.

Update the installed watcher and background service to use automatic apply. Older services leave the downloads staged for manual regeneration. Failed verification and rollback are reported as errors.

# Desktop 0.2.37

This energy-efficiency release eliminates idle polling, subprocess forks,
unscoped telemetry streams, and redundant UI wakeups across the desktop tray
client, bundled macOS TUI, supervisor daemon, watcher, and configuration
generator:

- Parks the root supervisor's VPN conflict monitor with zero timers while disconnected, and gates active `/usr/sbin/scutil --nc list` probes behind `utun*` interface signature changes (with a 5-minute safety refresh) instead of forking every 3 seconds.
- Backs off healthy watcher probe intervals progressively (`30s → 60s → 120s → 300s`, capped at `60s` while automatic learning is active), suspends background probes in `Direct`/`Global` modes or manual-only selections, parks reconnect loops while the daemon reports disconnected, and replaces 30-second unconditional `networksetup` proxy polling with 5-minute steady verification.
- Emits an explicit 10-minute `idle_timeout` on generated `RealityAuto` and `OthersAuto` `urltest` groups so `sing-box` stops post-traffic group probing three times sooner.
- Deduplicates unchanged desktop controller snapshots across status, traffic, group, and probe streams while reusing the active live gRPC client for connection tracking; scopes TUI `Connections` and `Log` streams strictly to the `Data` page and filters intra-region mouse hover motion events.

Routing behavior, recovery policy, and configuration formats are unchanged.

# Desktop 0.2.36

This maintenance release keeps macOS host Tailscale interface binding out of
mobile export packages:

- Skips macOS host Tailscale detection (`direct-tailscale`, `ts-dns`, `bind_interface`, and desktop TUN exclusions) whenever `MobileProvider` generation runs (including `tools/main.go -mobile-export` / `sync-host.py`), preventing host `utun` bindings from leaking into iOS/Android configurations that run an embedded `endpoints[].type == "tailscale"` client.

Desktop and macOS CLI Tailscale routing behavior from 0.2.35 is unchanged.

# Desktop 0.2.35

This release fixes Tailscale peer connectivity and MagicDNS resolution on macOS
when running alongside Sakamoto's TUN, local mixed proxy, and protected DNS:

- Detects the active Tailscale tunnel interface dynamically from `tailscale status --json` and live system interfaces instead of relying on generic `direct` routing under `auto_detect_interface: true`.
- Adds a dedicated `direct-tailscale` outbound bound to the Tailscale interface with `domain_resolver: "ts-dns"`, preventing `*.ts.net` lookups over the mixed proxy from bypassing `dns.rules` through the default resolver.
- Routes `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and `.ts.net` via high-priority split route rules ahead of `ip_is_private` and `clash_mode` (`Global`/`Direct`), while keeping `route.auto_detect_interface: true`.
- Binds `ts-dns` (`100.100.100.100`) directly to the Tailscale interface without a UDP detour, preserving `DNSGuard` and supervisor startup validation.

Existing configurations require regeneration and one reconnect after upgrading so the updated `direct-tailscale` outbound and `ts-dns` binding take effect.

# Desktop 0.2.34

This release reduces runtime I/O, IPC overhead and binary size across the
shared desktop client, bundled CLI and core supervisor:

- Visible menu bar refreshes reuse file-identity-cached configuration and regional-DNS checks instead of re-reading YAML/JSON multiple times per tick, and cache macOS VPN conflict probes with lifecycle invalidation.
- Mode switches, group selections and URL tests reuse the active live gRPC stream client and cached group snapshots instead of dialing ephemeral connections or opening extra group streams.
- The configuration generator removes global lock serialization across network fetches, collapses multi-pass full-JSON re-marshaling into in-memory map mutations, and decomposes `gen.Run` into small stage functions.
- The watcher caches maintenance-hold state off per-batch event loops, the supervisor line-buffers child stdout/stderr streams independently, and all packaged macOS/Windows/Linux desktop, CLI and rescue binaries apply the shared Go compiler size profile.

Behavior, recovery policy and configuration formats are unchanged.

# Desktop 0.2.33

This is a performance release. The shared desktop client and TUI use fewer
background cycles and less memory churn:

- Menu bar and TUI screens no longer perform per-frame disk reads; configuration, node and portrait data is cached by file identity with explicit invalidation.
- Quadratic rendering and scanning loops are single-pass, and connection lists use shallow copies of immutable data.
- The core skips conflict polling while sing-box is stopped, caches watcher/proxy configuration, and parallelizes subscription, GeoIP and Tailscale generation work.
- URL testing runs off the selection event loop with deduplicated tags and bounded concurrency.

Behavior, recovery policy and configuration formats are unchanged.

# Desktop 0.2.29

On macOS, **Settings** in the menu bar panel opens a separate window. You can also press **Command–comma** while the panel has focus or choose **Settings** from the tray context menu.

# Desktop 0.2.28

- Settings opens from the tray menu after the menu closes. The Settings gear and tray menu both open the Settings page, including after using a source editor.
- The bundled macOS TUI can edit a manual node’s name, address and port without replacing its share link. Existing credentials and protocol settings are preserved.

# Desktop 0.2.27

Desktop Proxy groups now expose the existing automatic-group exclusion policy.

- Open **Settings → Proxy groups** or **Edit configuration → Proxy groups** to edit `RealityAuto` and `OthersAuto`.
- Exclude or restore individual nodes with searchable inclusion switches; excluded nodes remain available in `ManualPick`.
- Exclusions survive regeneration, absent nodes retain their saved policy, and new matching nodes join automatically.
- Saving remains source-only. Applying the saved policy uses the existing explicit regeneration and reconnect boundary.
- Stale edits, empty automatic groups, chain exits and unchained SOCKS candidates are validated by the desktop E2E workflow.

This release updates the shared desktop client. The CLI Homebrew formula remains independent.

# Desktop 0.2.26

Proxy chains now accept leaf proxy exits such as VLESS, VMess and Trojan, alongside the existing SOCKS and HTTP protocols.

- Set **Chain exit** to the exact node tag, save, then apply the configuration through the explicit connect/reconnect workflow.
- The selected exit is removed from entry groups and their defaults. PROXY rules, Global mode and ordinary proxy DNS use the complete chain.
- Missing exits, empty entry choices and proxy loops fail preparation. A failed exit is not bypassed by dialing destinations directly.
- Existing configurations retain automatic first-SOCKS selection when the exit field is empty; `socks_exit` remains a compatibility alias.
- Background services that cannot honor an explicit exit offer **Update service and apply** before regeneration.

A real loopback VLESS entry → VLESS exit → HTTP origin scenario verifies both hops and failure when the exit stops. Native iOS and Android scenarios cover save/reload, switching, disabled-chain restoration and validation. Group latency still measures the entry alone.

See [proxy chain configuration](https://github.com/pi-dal/sakamoto/blob/main/docs/proxy-chain.md).

# Desktop 0.2.25

Desktop policy management now includes an explicit apply workflow.

- Saving a policy remains source-only and does not restart the active core.
- Apply saved configuration shows whether the VPN will reconnect or connect for the first time.
- Legacy supervisors offer Update service and apply, upgrading the matching watcher and supervisor before regenerating saved sources.
- Watcher replacement is retained outside Homebrew and app bundles, checks version/protocol/PID, and rolls back on failure.
- The native recovery workflow verifies that wildcard policy rules are present in the configuration loaded by the replacement core.

# Desktop 0.2.24

MyGo now brings learning history and source management into the desktop panel.

- Learning shows the saved mode, learned route count and twenty recent checks.
- Select failed domains and add exact proxy rules, with duplicate prevention and existing direct/reject overrides retained.
- Add, edit and remove nodes, subscriptions and routing policies in the panel. Node remark, server and port edits retain credentials and advanced link parameters.
- Search lists, mask sensitive links by default and reject stale edits before replacing saved sources.
- Saving updates configuration sources. Use Check & repair to regenerate and apply through the existing explicit reconnect flow; external-core users apply through their service.

Input-driven desktop workflows cover editing, validation, stale saves, selection, search and light/dark renders. Both macOS architectures are signed, notarized and stapled; Windows/Linux portable clients use an existing external core. Physical platform accessibility/IME acceptance remains separate from these automated fixtures.

```sh
brew update
brew upgrade --cask pi-dal/tap/sakamoto-desktop
```

See [desktop management](https://github.com/pi-dal/sakamoto/blob/main/docs/desktop-management.md). The CLI Homebrew formula remains independent.

---

# Desktop 0.2.23

The menu bar GUI now includes a validated editor for persistent settings that were
previously available only in the TUI.

- Edit Network, DNS, Traffic policy, Privacy, Local proxy, Advanced, Cloud sync
  and Fallback settings from Settings, then Edit configuration.
- Save validates the complete candidate and atomically replaces the sidecar only
  after it can be loaded again. Invalid ports, DNS services, durations, paths,
  modes and source lists leave the active configuration unchanged.
- API URL and secret remain hidden and the existing API identity is preserved.
- Saving does not restart the core. Check & repair provides the explicit
  regenerate and reconnect boundary for applying saved changes.
- Nodes, subscription sources and policy rule collections continue to use the TUI
  list editors. The GUI exposes Open TUI for those workflows.
- Light and dark configuration renders, save feedback and configuration failure
  states are covered by the shared desktop E2E workflow.

The feature does not replace the running supervisor, change the active service or
connect a tunnel merely by opening or saving the editor.

```sh
brew update
brew upgrade --cask pi-dal/tap/sakamoto-desktop
```

The separate CLI formula remains independent. See [desktop configuration](https://github.com/pi-dal/sakamoto/blob/main/docs/desktop-configuration.md)
for the field groups, validation boundary and repeatable verification.

---

# Desktop 0.2.22

The home header now opens **Connections**, a searchable live list of active
connections across macOS, Windows and Linux.

- See the destination, application (when supplied by the core), outbound, network
  type and uploaded/downloaded totals. Search by any of these names or the
  destination IP. Newest connections appear first.
- Closed history is excluded and finished connections disappear. Delta-only
  traffic events update totals while preserving connection metadata.
- Connection tracking runs only while its page is visible. Leaving the page or
  hiding clears live rows and stops the subscription; reopening fetches the
  current snapshot. Inspection preserves active connections.
- Interrupted streams reconnect. Cores without connection tracking show that
  limitation while keeping node, mode and traffic controls available.
- Large lists virtualize their rows and coalesce lifecycle bursts. The panel
  retains Radix colors, concise copy and 0.5-point borders in both appearances.

The actual pinned core and loopback proxy workflow verify live connections,
traffic totals, closed-history filtering and that the same data stream survives
leaving/hiding the page. API/controller and input-driven view workflows cover
reconnect, idle subscriptions, search, empty/error states and 2,000-row lists.
These isolated checks do not modify the user's running service or network.

macOS arm64/Intel releases are signed, notarized and stapled. Windows/Linux
arm64/amd64 portable clients continue to use an existing external core service.
Installing this app does not replace the running supervisor or connect a tunnel.

```sh
brew update
brew upgrade --cask pi-dal/tap/sakamoto-desktop
```

The separate CLI formula remains independent; this display feature requires only
the GUI update. See [live connections](https://github.com/pi-dal/sakamoto/blob/main/docs/desktop-connections.md)
for protocol behavior and verification limits.
