# mini-agent — Audit: exit-path leak, tool timeouts, and bench findings

Date: 2026-12-12
Sources: `src/**` at `e1b50b0`, bench run of the mini agent
(`/tmp/minibench/mini_agent.log`, 34m49s, 40 tool calls), pi-agent fix branch
`bench/pi-leakfix` (commit `b4da052`).

Status legend: ✅ fixed · ⬜ open

Landed so far: A4/A5 in #109 (`b4da052`), A1/A2/A3 + B1 in #111 (`0fb546e`). Subsequent updates: structured plans removed, general repeat + read-only ratio loop guard implemented in `src/core/agent/loop_monitor.zig` (A7), and Debug & Bench Discipline added to `AGENTS.md` (B3/B4).

---

## A. Code / harness defects

| # | Problem | Evidence (file:line) | Fix | Priority | Status |
|---|---|---|---|---|---|
| A1 | **Timeout discards all streamed output** → the agent loses everything it waited for, so it re-runs the identical command (root cause of the observed loop). | `src/tools/bash.zig:402,417` return only `formatTimeoutError`; message `src/core/tool_timeout.zig:283` ("Partial output, if any, was discarded"); bench log shows 6 occurrences. | Return `partial_stdout/stderr` + `truncated` flag + `status = killed_by_budget`; append the timeout notice *after* the captured output. Apply to bash/codeact/http. | P0 | ✅ #111 |
| A2 | **Model-estimated `timeout_ms` overrides the per-kind default with no floor.** Structural mismatch: a 4-minute build gets a 15–30 s budget. | `src/core/tool_timeout.zig:122-134` (`inputOverrideMs` wins over `resolveTimeoutMs`, `:143-161`); `Kind.defaultMs()` bash = 600 s (`:25-34`); log: budgets 15 s / 30 s / 180 s for `zig build test-unit`. | Landed: `minAcceptMs(kind) = defaultMs/2`, applied to the model estimate only; operator env overrides are checked first and bypass the floor. Still open: carry-forward calibration from observed durations (`~/.mini/metrics.db`). | P0 | ✅ #111 |
| A3 | **"Killed by budget" is indistinguishable from "exit code ≠ 0"** → blind retries. | `src/tooling/registry.zig:262-282` collapse every failure into `Tool error: <name>`; log: `✗ Error after 2m: Exit code: 1` ×4 (from `timeout 120 zig build test…`). | Add `termination: completed \| killed_by_budget \| signalled \| failed` to `ToolExecOutcome` and render it in the observation. | P0 | ✅ #111 |
| A4 | **Leak class not eliminated, only patched with a `defer`.** `initSchemaInjection` duped 16 schemas into the process GPA; any exit path that skips the defer leaks all 16 again. | `5d5650a` added `defer deinitSchemaInjection`; root allocation site `src/tooling/registry.zig:328` → `withModelTimeoutSchema` (`:317`, `:304`) — reproduced as exactly 16 leaked blocks on `5d5650a^`. | Inject `timeout_ms` at **comptime** (`injectTimeoutSchemaAtComptime` in the `definitions` `blk:`) → zero allocation → impossible to leak regardless of exit path. Regression test uses `FailingAllocator(fail_index = 0)` and asserts 0 allocations. | P1 | ✅ #109 `b4da052` |
| A5 | **Guardian exit bypasses pending defers** (`std.process.exit` with live allocations). | pre-fix `src/main.zig:499`; leaked `args_raw` and skipped `gpa.deinit()`. | `return try process_manager.runGuardian(...)` so the registered defers run; guardian status still propagates. | P1 | ✅ #109 `b4da052` |
| A6 | **No act or wall-clock budget for `-e` single-shot** → 35 minutes unattended, 40 acts, nothing produced. | no `max_acts` / `max_turns` / `act_budget` anywhere in `src/`; bench log elapsed 34:49. | `MINI_MAX_ACTS` (default ~25 for `-e`) + `MINI_MAX_WALL_MS`; on exhaustion print a summary ("what is done / what is missing") and exit non-zero. | P1 | ⬜ |
| A7 | **Loop breaker only exists inside structured plans.** Unstructured runs (no plan) have no repeat detection at all. | plan monitor (`src/core/plan/monitor.zig`) only runs with a plan; bench log: 6× identical `zig build test-unit`, no warning ever fired. | Structured plans removed; general repeat-command and read-only ratio loop guard implemented in `src/core/agent/loop_monitor.zig`. | P1 | ✅ |
| A8 | **Test fixtures use fixed `/tmp/...` paths and the mock server defaults to port 8399** → two concurrent suites overwrite each other and produce false failures. | 118 hardcoded `"/tmp/...";` fixtures across `src/`+`testcases/` (e.g. `/tmp/test_mini_task_store`, `/tmp/test_mini_plan_integ_cas`); `scripts/mock_llm_server.js:8`. Observed: parallel runs produced spurious `Exit code: 1`. | Per-process fixtures (`/tmp/test_mini_<pid>_<name>` or `std.testing.tmpDir`); mock server binds an ephemeral port and reports it back. | P1 | ⬜ |
| A9 | **No self-verification path without a TTY** — the REPL refuses pipes. | bench log: `error: NotATerminal` (cost 42 s + 30 s + 15 s); the agent had to invent `script -qec` on its own. | `mini --selftest` (init → one mock act → exit with a status line) and put the `script -qec "…"` hint in the bash tool description. | P2 | ⬜ |
| A10 | **No process-exit leak regression test.** In-process unit tests cannot catch `std.process.exit` skipping defers. | only `testcases/test_clean_exit_leak.zig` (constructs objects, never exits a process). | Testcase that runs the real binary via `script -qec` and asserts `grep -c leaked == 0` for three paths: `/quit`, double Ctrl-C, guardian invocation. | P2 | ⬜ |

---

## B. Agent behaviour during the bench

Log: `/tmp/minibench/mini_agent.log` — 34m49s, 40 tool calls (10 `file_read`, 30 `bash`), 8 errors, **0 edits**.

| # | Problem | Evidence | Fix | Priority | Status |
|---|---|---|---|---|---|
| B1 | **Verify first, edit never.** The whole run was baseline confirmation; no source line was ever written. | 0 `file_edit` / `file_write` / `codeact` calls out of 40. | Execution rule: after ≤3 failed repro attempts, record the negative result and move to hardening; forbid running the full gate before the first edit. | P0 | ✅ #111 |
| B2 | **Action loop** — the same command re-issued with only the pipe suffix changed. | 6× `zig build test-unit`, 8× `zig build test -Dskip-e2e=true`; violates the repo's own "Avoid Action Loops & Plan Ahead". | Enforce via A7, not via prompt text. | P1 | — |
| B3 | **Guess-and-check on CLI flags.** | 2× `zig build test -Dtest.filter=…` → `invalid option` (334 ms, 138 ms) *before* reading `build.zig`; the real option is `-Dunit-filter`. | Enforce "verify API/option against source", and list the cheap steps (`-Dunit-filter=…`, `test-tool-timeout`) in `AGENTS.md`. | P1 | ✅ |
| B4 | **Ran the 4-minute aggregate suite instead of the second-scale step** while iterating. | 6× `test-unit` (≈4 min each) vs. an available `-Dunit-filter=registry`. | `AGENTS.md`: iterate with filtered steps, run `zig build test` once at the end. | P2 | ✅ |
| B5 | **No strategy change after failure.** | Tried to reproduce a PTY bug through a pipe → `NotATerminal`; never switched to building the pre-fix commit (the technique that actually reproduced the 16 leaks). | Covered by B1 + A7 + A9. | P1 | — |

---

## Suggested order of work

1. **A1 + A2 + A3** — one small PR; removes most of the observed looping.
2. **A6 + A7** — cap cost, break repeats outside plans.
3. **B1 / B3 / B4** — docs + execution rules so the agent stops wasting gates.
4. **A8** — per-PID fixtures; required for any parallel bench.
5. **A9 + A10** — verification infrastructure.
6. A4 / A5 already done on `bench/pi-leakfix` (`b4da052`); review and merge.

## How to verify the leak fix

```bash
# 1. Pre-fix reference (16 leaked blocks), throw-away worktree
git worktree add --detach /tmp/wt-before 5d5650a^ && (cd /tmp/wt-before && zig build)
(cd /tmp/wt-before && (sleep 4; printf '\003'; sleep 1; printf '\003'; sleep 4) \
  | MINI_HOME=/tmp/h timeout 40 script -qec "stty rows 40 cols 120; ./zig-out/bin/mini" /dev/null 2>&1 \
  | grep -c leaked)     # -> 16

# 2. Fixed branch (0 leaked blocks)
cd <repo> && zig build
(sleep 4; printf '\003'; sleep 1; printf '\003'; sleep 4) \
  | MINI_HOME=/tmp/h timeout 40 script -qec "stty rows 40 cols 120; ./zig-out/bin/mini" /dev/null 2>&1 \
  | grep -c leaked      # -> 0
```
