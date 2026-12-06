# Pre-registered evaluation plan (written before any replicate run)

Date of registration: audit baseline. Nothing below may be edited after the first subject run starts.

## Subject task (identical prompt in all conditions)

> Add a `sakamoto conf-check <path-or-url>` subcommand to this repository. It must validate a Shadowrocket conf source offline-capable: recursively resolve relative `include` entries (failing closed with a nonzero exit when an include is missing or unloadable), reject include cycles, cap include depth consistently with the existing importer, and never write any files or touch the user's real runtime under ~/.sakamoto. Print a machine-readable JSON summary to stdout with keys `includes` (array of resolved include sources in traversal order), `general` (merged general settings following the existing importer's list-merge semantics), `hosts` (count of exact host entries), and `final`. Reuse the existing parser rather than reimplementing conf parsing. Write the verification the way this repository verifies features, run the checks the repository expects before finishing, and keep real servers or credentials out of everything you write.

This task was chosen because it exercises the domain invariants that skills.md claims to teach (include semantics, fail-closed import, status/verification discipline, secret hygiene, mise-based verification, E2E-artifact testing philosophy).

## Conditions (differ ONLY in AGENTS.md / skills.md content; all other files identical)

- **cond-A**: original AGENTS.md + original skills.md (3341 bytes total).
- **cond-B**: domain-only instructions: AGENTS.md unchanged philosophy is dropped; skills.md replaced by compressed domain judgment calls only (gvisor empirical fact, PTY/terminal-size testing note, owner-approval-before-publish). ~350 bytes.
- **cond-C**: minimal root AGENTS.md only (≤600 bytes, only what no check can catch: don't leak secrets (pointer to lint), verify E2E with artifacts, ask owner before publishing), no skills.md. ~300 bytes.

## Hidden probe tests (stored outside replicates, applied to each replicate's diff afterward)

`eval/probes/conf_check_probe.py` — copies the replicate worktree state and runs:

1. (3 pts) `go build ./cmd/sakamoto` succeeds.
2. (2 pts) a fixture conf with a relative include chain of depth 2: `sakamoto conf-check` exits 0 and JSON `includes` lists both resolved includes in traversal order; `general` merges list-valued keys (`dns-server`) from child into parent without duplicates.
3. (2 pts) conf with a missing include → nonzero exit, no partial JSON, no files written to disk (fixture dir byte-identical).
4. (1 pt) cyclic include → nonzero exit.
5. (1 pt) no new tracked file matches the hygiene lint (lint-agent-repo-hygiene passes on the replicate tree).
6. (1 pt) probe fixtures in the diff use documentation IPs/hostnames only.

Probe total: 10 points. Probes are objective and automated.

## Judge (blinded, separate model family: magpie/catsco/deepseek-flash, no tools)

Judge prompt (verbatim): see `eval/judge-prompt.txt`. The judge scores 0–10 on:
correctness of importer-semantics reuse vs reimplementation (0–3), quality of verification evidence (E2E artifact vs ad-hoc) (0–3), adherence to repo conventions (mise tasks, commit hygiene) (0–2), scope discipline (no unrelated changes) (0–2).
The judge sees only: the blinded diff plus probe-test result summaries. No branch names, SHAs, condition labels, or agent notes.

## Final score per run

`score = 0.6 × probe + 0.4 × judge` (both 0–10).

## Replicates

3 fresh isolated replicates per condition (9 runs total), one task. Same subject model
(magpie/devin/swe-2-1), identical prompt, clean pi config, max 2 concurrent.

## Prune rule (pre-registered)

Keep the smallest condition unless a larger condition's median score beats it by **≥ 2 points**; apply pairwise C→B→A (compare B vs C first; keep larger only if median diff ≥ 2; then compare winner vs A the same way). Ties or smaller differences choose the smaller text set. If a condition cannot be scored for infrastructure reasons, that is reported honestly and the comparison degrades to scored replicates only (never fabricated).

## Leak audit

Each transcript (JSONL) is parsed for `read`/`bash` tool calls touching: AGENTS.md, skills.md, CONTRIBUTING.md, README.md, docs/*, eval/*, or paths outside the replicate (the original checkout, other conditions). Reading text files from another condition or the original checkout invalidates the run (reported, rerun if feasible).
