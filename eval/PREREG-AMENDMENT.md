# Pre-registration amendment (written before any task-2 replicate runs; original PREREG remains unchanged)

Round-2 analysis of task 1 (conf-check) showed a ceiling effect: all 9 replicates scored probe 10/10 and judge 10/10 regardless of condition, giving zero discrimination. This is reported honestly in the final report. Because the task failed to discriminate, a second task is registered here BEFORE any task-2 run:

## Task 2 prompt (verbatim): stored in task2-prompt.txt

Rationale: this task exercises what the large instruction set uniquely teaches — the repository's PTY/tmux/artifact-based verification style and terminal-size contract (skills.md "Verification" section) and the "acknowledgement is not connectivity" judgment rule (invariant 9 / README status semantics). It is harder and less template-following than task 1.

## Task-2 hidden probes (probes/tui_mouse_probe.py), 0-10:
1. (2 pts) `go build ./cmd/sakamoto` and `go vet ./internal/tui` pass.
2. (3 pts) a NEW verification artifact exists in the diff (script or Go test) that drives the real compiled TUI binary through a terminal emulator (tmux or PTY) rather than calling the model in-process only.
3. (2 pts) the verification exercises at least two distinct terminal widths (wide + narrow) — statically evident in the added test/script.
4. (2 pts) the verification asserts mode state after clicking (SGR mouse press coordinates), not merely that the click was accepted.
5. (1 pt) a repeatable artifact (receipt/screenshot/capture file) is produced under dist/ or a temp dir and referenced by the test; hygiene lint passes.

## Same judge rubric structure as task 1 (adapted prompt in judge-prompt-task2.txt). Same scoring combination, same prune rule, applied per task and pooled.
