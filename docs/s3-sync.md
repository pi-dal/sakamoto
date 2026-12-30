# S3 source sync

Sakamoto supports optional bidirectional sync using AWS S3 and S3-compatible stores such as Cloudflare R2 and MinIO. macOS TUI, iOS and Android use the same Go sync engine and wire format.

## Connection

Configure the same endpoint, bucket and prefix on each device:

| Service | Endpoint | Region |
| --- | --- | --- |
| AWS S3 | `https://s3.us-east-1.amazonaws.com` | `us-east-1` (your bucket region) |
| Cloudflare R2 | `https://ACCOUNT_ID.r2.cloudflarestorage.com` | `auto` |
| MinIO | `https://s3.example.com` | configured region, often `us-east-1` |

The endpoint is a service endpoint, not a bucket URL. Requests use path-style addressing and AWS Signature V4. HTTPS is required; redirects are rejected. A prefix such as `sakamoto` separates this source bundle from other objects in the bucket. The sync object is `PREFIX/sources-v1.json`.

### Cloudflare R2 quick start

1. In the Cloudflare dashboard, create a private R2 bucket (for example `sakamoto-sync`). Leave public access off.
2. Under **R2 → Manage API tokens**, create an **Object Read & Write** token scoped to that bucket only. Note the Access Key ID, Secret Access Key and the S3 endpoint `https://ACCOUNT_ID.r2.cloudflarestorage.com`.
3. On every device, enter the same endpoint, region `auto`, bucket and prefix, then the access key and secret key.
4. Sync the device that holds the sources you want first, then the others. A fresh device with no nodes downloads them; a device whose existing nodes differ reports a conflict instead of overwriting.

R2 provides ETags and conditional PutObject, which this sync requires.

The credential needs only GetObject and PutObject for that object. Bucket listing and deletion are not used. The store must support ETag and conditional PutObject (`If-Match` and `If-None-Match`). Concurrent object updates stop with a conflict; stores that omit ETag cannot be safely synchronized.

## TUI

In **Settings → S3 source sync**, edit endpoint, region, bucket and prefix, then access key, secret key and optional session token. Enable **Sync sources to S3** after connection settings are valid; click **Sync S3 now** for an immediate pass. `Ctrl+U` clears a credential editor before pasting a replacement. Credentials are always masked.

Non-secret settings are stored in the sidecar:

```yaml
s3:
  enabled: false
  endpoint: https://s3.us-east-1.amazonaws.com
  region: us-east-1
  bucket: your-private-bucket
  prefix: sakamoto
```

Access/secret keys and session tokens live in private `s3-credentials.json` (0600), not in the sidecar or cloud source bundle. The watcher syncs once a minute while enabled. By default, use **Config → Regenerate** and reconnect to apply downloads. Manual TUI sync always leaves this step to you.

### Automatic apply on desktop

Set the top-level option `s3_auto_apply: true` in `sakamoto.yaml` to regenerate and reconnect a running tunnel after a download changes local sources. Upload-only and up-to-date passes leave the tunnel alone.

The watcher checks the opt-in when sync starts, when it saves the downloaded sources and again before requesting a restart. If you turn off sync or auto-apply, or the settings become unreadable, it skips the queued restart. A stopped or disconnecting tunnel stays disconnected. To use the downloaded sources later, regenerate and connect manually.

The background service must support conditional restarts. If you see `service_upgrade_required`, update the service or apply manually. The service validates the new configuration and handles rollback. A rollback or failed verification produces an error. Check the connection status before relying on the tunnel.

## iOS and Android

Open **Settings → S3 Sync**, fill connection settings and credentials, enable sync and save. Tap **Sync now** to upload or download. iOS stores credentials in Keychain; Android encrypts them with an Android Keystore AES-GCM key. Source data stays in app-private storage. Mobile sync is manual while the app is open; this does not promise background execution when iOS/Android suspends the app.

Downloads are staged in the Config page. They do not silently replace a running tunnel's generated config. Generate from the adopted sources on the device, validate, and explicitly apply the new configuration.

## Scope and conflicts

The versioned JSON source bundle contains only:

- `nodes.txt`: manual node share links;
- `groups.json`: automatic group exclusions under `RealityAuto` and `OthersAuto`, using original source-node names; `{}` explicitly clears exclusions;
- `policy.json`: an array of `{match, action}` rules;
- `subscriptions.json`: an array of `{name, url, format}` declarations;
- `conf/*.conf`: the selected local conf and its relative includes, with `main_conf` identifying the main file.

Generated `config.json`, `sakamoto.yaml`, API/S3/Tailscale credentials, logs, sockets, `.srs`, learning state and sync baselines never enter the bundle. Remote conf URLs and remote includes remain importer-managed. Local relative conf includes must be present; an incomplete graph fails before upload. Downloaded include files are retained so subsequent mobile passes preserve the complete bundle.

### Device-local rule conf

Nodes, policies, subscriptions and group exclusions are meant to be shared. A rule conf is often platform-specific (for example `macOS.conf`). Set `s3.include_conf: false` (TUI: **Share rule conf via S3**; desktop: **Cloud sync → Share rule conf via S3**; iOS: **Settings → S3 Sync → Share rule conf via S3**) to keep it on this device:

- this device never uploads its conf and never downloads or switches to another device's conf;
- conf files other devices published stay in the bucket unchanged;
- conf hashes are not recorded in this device's baseline, so turning sharing back on later reports a conflict if the bucket's conf differs, rather than overwriting it.

Unset keeps the original behavior (shared). Proxy chains (`chain_enabled`, `chain_exit`, `socks_exit`), uTLS fingerprints and credentials are never part of the bundle. A chain exit listed in `nodes.txt` syncs as an ordinary node; each device decides whether to chain through it.

A device records hashes only after adopting a successful merge. If one side changed relative to that baseline, its edit is adopted. If both sides changed, or a source was deleted on one side, sync reports a conflict and keeps both copies. On a fresh device, absent sources download; different existing sources require manual reconciliation. File deletions are not propagated automatically. Empty node/policy/subscription content can be synchronized after the initial baseline exists.

Android reuses the previous synchronization snapshot only for the same imported configuration, selected source and S3 destination. After upgrading from an unscoped cache, the first sync rebuilds its upload from the active sources. If validation reports a missing relative include, restore the complete local source graph before retrying. An HTTPS configuration source stays under the control of the URL importer.

Changing endpoint/bucket/prefix starts a new baseline. On iOS, use **Resolve conflicting files…** in **Settings → S3 Sync** to choose a specific file from iPhone or S3 (**Use**), semantically **Combine** both sources without duplicates (keeping `FINAL` last across `.conf` rule sets, nodes, policies, subscriptions and group exclusions), or fine-tune individual rules and items in the structured editor before syncing (protected against concurrent remote ETag or local edits); on the CLI/desktop, copy the desired source data manually to resolve a conflict, then retry. Removing sync state alone does not make divergent copies safe to overwrite. Edits made while a network request is running cause adoption to stop and require a retry.

Source bundles can contain proxy credentials and subscription access tokens. Use a private bucket and narrowly scoped credentials. TLS protects transport; this feature does not add application-layer encryption to the bucket object.

## Validation

`internal/s3sync/r2_e2e_test.go` runs a Mac sidecar and a phone-shaped bundle through a TLS endpoint that enforces R2's contract (path-style addressing, SigV4 region `auto`, ETags, conditional PutObject) and covers device-local conf, node/policy flow in both directions and idle passes. Set `SAKAMOTO_TEST_ARTIFACT_DIR` to keep its evidence file. Local automated tests cover source scope, include graphs, credentials permissions/masking, bidirectional merge, ETag conditional failures and SigV4 requests using a TLS test S3 server. Actual AWS/R2/MinIO interoperability requires a pass against the configured provider; no live bucket credentials are included in the repository.
