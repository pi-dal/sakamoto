# Optional macOS iCloud Drive sync

## Sharing nodes with iOS

The TUI default directory is `iCloud Drive/sakamoto` (macOS:
`~/Library/Mobile Documents/com~apple~CloudDocs/sakamoto`). The iOS app's own
iCloud document container is a separate location; it cannot automatically access
the global Drive folder without Files authorization. The sync screen requires a
shared folder selection so a pass targets the same files as the TUI.

On iOS, open Settings → iCloud Sync → Choose TUI iCloud folder and select that
same `sakamoto` folder in iCloud Drive, or the custom directory configured in the
TUI. Sync uses the selected folder directly, without adding another `sakamoto`
subdirectory. Access is saved as a security-scoped bookmark; reselect the folder
if authorization expires. The app checks that the selected folder belongs to iCloud Drive before copying sources. Each directory and profile has a separate conflict baseline.
An empty device can download `nodes.txt` on first sync. Differing existing local
and cloud nodes without a shared baseline require a choice. Use **Resolve conflicting files…** to **Use** a specific file from iPhone or iCloud, semantically **Combine** both copies, or toggle and edit individual rules, nodes, policies and subscriptions before syncing. A change to either version requires a fresh review.
While iCloud transfers files, the app reports the pending downloads or uploads.
Run Sync now again to check completion. Downloaded files are staged in the
selected profile. Use Config → Apply changes to use them.

For a one-time import, use Config → Nodes & sources → Import nodes.txt from Files.
Imports accept UTF-8 share links, blank lines and `#` comments, deduplicate links,
and add nodes while preserving existing nodes and subscription sources. A malformed
line rejects the entire import. Importing stages source nodes; generation of a
running sing-box configuration still follows the host generation workflow.


Generated state stays local. Once source sync is explicitly enabled, sakamoto can sync manual node links **and the actual local rule conf with its relative conf includes**:

```yaml
icloud:
  enabled: true           # still off by default; enabling needs confirmation
  include_conf: true      # local conf + recursive relative .conf includes
  directory: /absolute/path/to/iCloudDrive/sakamoto
  files: [nodes.txt]       # additional source paths; conf discovery is separate
```

## What is synchronized

**Settings → Sync sources to iCloud** enables the feature. **Include conf and rule includes** controls rule discovery. It defaults to true for fresh configurations but cannot upload anything while overall sync is disabled. Existing iCloud configs without this field retain nodes-only scope until you explicitly set `include_conf: true` or confirm the new control; an upgrade never expands old consent silently. The watcher reloads settings and checks about once a minute; no VPN restart is required for syncing sources.

If `conf:` points at `~/.sakamoto/sources/current/macOS.conf`, the cloud copies keep that relative layout:

```text
sakamoto/
├── nodes.txt
├── groups.json
├── policy.json
├── subscriptions.json
└── sources/current/
    ├── macOS.conf
    └── sr_top500_banlist_ad_5_25.conf
```

Relative includes are discovered recursively on **both sides**, so a cloud-only conf or a cloud edit that introduces a new nested include downloads its dependencies too. Include paths stay within the conf's source directory, with cycle/depth/size limits. For a local conf outside the runtime directory (e.g. Downloads), the cloud copy uses `conf/<filename>.conf` and keeps relative subdirectories. To share across Macs, use matching runtime-relative paths or the same external main filename; sync does not change `conf:` or select another rule profile for you.

`groups.json` shares `RealityAuto` and `OthersAuto` exclusions using original source-node names. TUI, iOS and Android retain those exclusions when new nodes arrive; local remark changes do not change their source identity. `{}` explicitly clears the shared exclusions. Custom groups, device paths, API credentials and local node overrides stay on their device. After downloading a group change, regenerate and apply the checked configuration.

`policy.json` and `subscriptions.json` share routing rules (`policy:`) and subscription sources (`subscriptions:`) in the same format iOS, Android and S3 use. On the desktop they are mirrors of `sakamoto.yaml`, which stays the source of truth: a downloaded change is validated with the shared mobile rules, saved into `sakamoto.yaml`, then mirrored. They sync automatically once either exists locally or in the folder. Clearing every rule publishes `[]`, so the clear reaches other devices instead of looking like a deletion. Proxy chains (`chain_enabled`, `chain_exit`, `socks_exit`), uTLS fingerprints, API credentials and sync settings never leave the device. An exit server listed in `nodes.txt` still syncs as an ordinary node; each device decides whether to chain through it.

`files:` remains the explicit list for nodes and other source paths. Safe relative subdirectories are supported; **Additional source paths** in Settings edits this list. The conf and its includes do not need to be manually listed. To keep the old nodes-only behavior, set `include_conf: false`.

URL-only main configs and remote HTTP(S) includes/`RULE-SET` lists remain importer-managed network sources; sync does not upload their URLs, download them itself, or pretend a cached generated snapshot is the complete source. Import a local `.conf` with local dependencies if you want a fully shared rule-source bundle.

## Conflicts and safety

- One-sided first-use files are copied; identical files establish a shared hash baseline.
- Different copies without a common baseline, or simultaneous edits on both sides, stop the pass without overwriting either copy. The whole source graph is preflighted before copying unrelated files.
- Deletions are not propagated or silently restored; resolve them manually. A missing required include stops the pass.
- Symlinks, traversal, hidden paths, generated JSON/SRS/database files, sockets/locks, logs and known API/credential filenames are rejected, including at nested paths.
- The local-only `icloud-state.json` tracks completed copies. A later filesystem failure may stop the pass; successful copies keep their baseline and the error is reported.
- Synced files are written atomically with mode `0600`; new source subdirectories use `0700`.

Never sync the entire runtime folder. `sakamoto.yaml`, `config.json`, `dns-restore.json`, API rotation state, learned domains, `.srs`, watch/daemon sockets and logs must remain local. Downloading a source change does **not** regenerate the active core config or reconnect the VPN: generate/check it separately and plan a reconnect to apply route changes.

**Privacy:** node files can contain UUIDs/passwords. Conf files can contain proxy credentials and private host mappings. Enabling sync uploads those selected sources to your iCloud Drive; a rule-only setup can use `files: []` with `include_conf: true`. Make that choice explicitly and consider Advanced Data Protection. Do not enable another Mac's previously disabled sync merely because the CLI was upgraded.

Evicted or dataless files are requested for download and retried on the next pass; macOS uses a bounded `brctl download` request, and iOS uses the native ubiquity download API. A pending file is never treated as missing, overwritten, or given a new baseline. If any `.conf` is pending, the entire discovered rule graph waits while independent sources such as `nodes.txt` continue syncing. The pending sources are reported. Other I/O errors and genuine conflicts still stop the pass. Avoid editing a source on two Macs before their shared baseline has synchronized.
