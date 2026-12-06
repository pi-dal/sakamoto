# Agent-facing text inventory (audit baseline)

Byte counts at baseline commit. Classification per claim:
**D** = restates code/types (delete), **E** = mechanically enforceable (converted, then prose deleted),
**K** = irreducible judgment call (candidate to keep if concise).

## In-scope: agent-instruction files (loaded into agent context)

### `AGENTS.md` — 357 bytes
| Claim | Class | Disposition |
| --- | --- | --- |
| Never write unit tests after writing code | K | judgment/process; not enforceable. Candidate keep. |
| Prefer E2E tests as sole testing mechanism; end with verifiable repeatable artifact | K | judgment; partially enforced by repo culture only. |
| If testing in isolation, enumerate failure modes first | K | judgment. |

### `skills.md` — 2984 bytes (discovered as root skill by pi and other agents)
| Claim | Class | Disposition |
| --- | --- | --- |
| Product: macOS TUI/controller for sing-box, Shadowrocket-inspired | D | restates README/go.mod — delete |
| 1. Never commit runtime files/credentials; `~/.sakamoto` paths | E | → `scripts/lint-agent-repo-hygiene.py` forbidden-tracked-files check + existing `.gitignore` — delete prose |
| 2. No subscription URLs/node secrets in source/fixtures/docs | E | → lint: share-link credential scan + non-fixture public IP scan — delete prose |
| 3. Chain exit = `detour` through MainProxy; preserve `FINAL,DIRECT` as `route.final=direct` | E | already enforced by `internal/gen/chain_exit_integration_test.go`, `mode_integration_test.go` — delete prose |
| 4. `fallback_enabled` ordered RealityAuto→OthersAuto; consume fresh URL-test before switching; respect manual selections | E | already enforced by `internal/watch/cooldown_integration_test.go`, `recovery_integration_test.go` — delete prose |
| 5. macOS TUN defaults to `gvisor` on this machine; `system` doesn't route browser TCP | K | machine-specific judgment call — candidate keep (one line) |
| 6. Browser support needs `system_proxy.enabled`+`mixed_inbound.enabled`; watcher restores macOS proxy | D/E | behavior is coded in `internal/sysproxy` + watcher tests — delete prose |
| 7. Shadowrocket and sing-box must never both hold TUN; daemon stops sing-box | E | enforced in `internal/svc`/watch tests — delete prose |
| 8. Import: follow relative includes, merge list-valued General keys, map exact [Host], fail closed | E | enforced in `internal/gen` parser + integration tests; probes in this audit re-verify — delete prose |
| 9. Test status vocabulary (`Untested`, `Testing…`, `Reachable Nms`, `Failed`) is meaningful; dot ≠ connectivity | E | string literals + TUI tests in `internal/tui` — delete prose |
| 10. iCloud sync opt-in, explicit source paths only, never sync secrets/generated files, no clobbering | E | enforced by `internal/icloud/settings_e2e_test.go` and sources allowlist code — delete prose |
| 11. Use pnpm/PDM/mise preferences; Go deps via go.mod | D/E | mise.toml is the enforcement; no node module exists — delete prose |
| Verification commands (mise run go:check, ci:check, sing-box check) | D | already in CONTRIBUTING.md (user-facing, stays) — delete duplicate |
| PTY/mouse/TUI terminal-size validation guidance | K | empirical testing judgment — candidate keep (compressed) |
| Safe publication checklist (grep secrets, .gitignore coverage, RFC 5737 fixtures, ask owner before publishing) | E+K | items 1–3 → lint (enforced); "ask owner before pushing" is a judgment/process rule — one-line keep |

### `skills.md` (continued) — totals
Enforceable lines converted to lint or confirmed covered by tests: items 1,2,3,4,6,7,8,9,10,11 + checklist items 1–3.
Irreducible: item 5 (machine empirical fact), PTY testing note, owner-approval-before-publish, AGENTS.md testing philosophy.

## In-scope: living architecture/spec docs referenced by agent files

| File | Bytes | Classification | Disposition |
| --- | ---: | --- | --- |
| `README.md` | 8755 | user-facing quick start + doc index (published doc) | **Excluded from deletion scope** — it is the product front page, not agent instructions. Not modified in conditions. |
| `CONTRIBUTING.md` | 6061 | maintainer guide; verification commands duplicate mise.toml descriptions (D), private-data rules (E→lint), "review X before modifying lifecycle" (K) | Referenced by skills.md; not loaded into agent context automatically. Kept as human doc; not part of ablation text. |
| `DESIGN.md` | 9210 | desktop design tokens/surface spec (living spec) | Referenced for desktop visual work only; not agent instructions. Unchanged. |
| `PRODUCT.md` | 3344 | product-definition schema doc | Living spec; unchanged. |
| `docs/prd.md` | 14673 | implementation-baseline PRD, references skills.md | Living spec describing current system; unchanged in ablation (never auto-loaded). |
| `docs/tui.md` | 7973 | TUI user/dev guide | Living spec; unchanged. |
| `docs/configuration.md` | 16418 | configuration reference | Living spec; unchanged. |
| `docs/import.md` | 2258 | import behavior contract | Living spec; unchanged. |
| `docs/dns-protection.md` | 11759 | DNS feature contract | Living spec; unchanged. |
| `docs/stability-recovery.md` | 14713 | recovery contract | Living spec; unchanged. |
| `docs/mobile-stability-recovery.md` | 21960 | mobile recovery contract | Living spec; unchanged. |
| `docs/migration.md` | 7070 | install/migration guide | User doc; unchanged. |
| `docs/icloud.md` / `docs/s3-sync.md` | 7802 / 7350 | sync feature guides | User docs; unchanged. |
| `docs/proxy-chain.md` | 4716 | chain-exit behavior contract | Living spec; unchanged. |
| `docs/routing-sync-latency.md` | 7971 | latency/probe contract | Living spec; unchanged. |
| `docs/configuration-repair.md` | 10399 | repair commands contract | Living spec; unchanged. |
| `docs/mobile-node-editing.md`, `mobile-policy-matching.md`, `mobile-observation.md`, `mobile-updates.md`, `mobile-profile-lifecycle.md` | 6518+2046+6444+5262+83461 | mobile feature contracts + verification scripts guide | Living specs; `mobile-profile-lifecycle.md` is a test-runbook duplicates of scripts — candidate for future pruning, out of ablation scope. |
| `docs/desktop-*.md` (6 files) | 4046+3437+5896+6375+2801+3924 | desktop feature contracts | Living specs; unchanged. |
| `docs/virtual-location-setup.md` | 14987 | feature guide | Living spec; unchanged. |
| `docs/tailscale-packet-forwarding.md` | 3728 | failure-case contract | Living spec; unchanged. |
| `docs/release-checklist.md` | 3353 | publication checklist | Overlaps lint; "ask owner" rule moved to minimal instructions. Doc kept for humans. |

## Excluded files (in inventory, not edited)

| File | Reason |
| --- | --- |
| `docs/code-quality.md` | dated analysis/review artifact ("historical analysis and refactoring plan") |
| `docs/menubar-gui-research.md` | dated research (2026-10-22) |
| `docs/menubar-design-review.md` | dated design review |
| `docs/menubar-failure-scenarios.md` | pre-implementation evidence artifact |
| `docs/menubar-surface.md` | dated design artifact |
| `docs/ios-location-settings-research.md` | dated research (2026-10-14) |
| `docs/virtual-location-feasibility.md` | dated research (2026-10-12) |
| `docs/desktop-learning.md`, `docs/desktop-management.md`, `docs/mobile-learning.md` | "failure cases before implementation" verification-evidence artifacts (pre-implementation records) |
| `docs/portrait-license.md` | license/legal attribution, not agent instruction |
| `desktop/RELEASE_NOTES.md` | release notes (dated evidence) |
| `android/README.md`, `ios/README.md`, `desktop/README.md` | platform user docs (end-user facing); not agent instructions |
| `NOTICE.md`, `LICENSE` | legal |
| `scripts/e2e/mobileexport`, `mobileorigin` | fixture trees (runtime-consumed), not prose |

## Net in-scope ablation text

Only **two files are auto-loaded into agent context**: `AGENTS.md` (357 B) and `skills.md` (2984 B) — total **3341 bytes**. That is the entire text set the ablation can meaningfully vary; every other doc is read on demand (or never). The conditions therefore differ only in these two files.
