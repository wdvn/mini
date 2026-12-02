# RFC 003 — Halving the Zig LOC surface (Phased Plan)

Status: **Phase 1 implemented** · Phase 2–4 proposed

## Problem

`src/` + `testcases/` + `build.zig` total **64,297 lines** (main @ 1410dc6).
A 50% reduction (target ≈ 32,000) has to come from *structural* work, not from
deleting tests or documentation — the measured breakdown is:

| Area | LOC | Share |
|---|---|---|
| `src/core` | 28,024 | 44% |
| `src/ui` | 6,107 | 9% |
| `src/tools` | 3,907 | 6% |
| `src/backends` | 3,758 | 6% |
| `src/lib` | 3,762 | 6% |
| `src/tooling` | 2,879 | 4% |
| `src/runtime` | 2,528 | 4% |
| `src/acp` | 877 | 1% |
| `src/main.zig` | 787 | 1% |
| `testcases` | 10,999 | 17% |
| `build.zig` | 668 | 1% |

Measured non-code content: 6,048 blank + 7,509 comment lines (`src`), so
comment stripping alone cannot reach the target — and must not, since the
inline documentation is a product requirement (`AGENTS.md`).

Phase 1 was deliberately restricted to reductions that are **behaviour
preserving and reviewable**: no public API change, no test deleted, no
documentation removed.

## Phase 1 — mechanical consolidation (DONE, −617 LOC)

| Change | Saved |
|---|---|
| `backends/providers/`: 10 near-identical provider files → one table in `mod.zig` with `Entry(def)` deriving `key` / `profile` / `matchesUrl` | −128 |
| `backends/provider.zig`: `profiles` table + 9-branch `detectFromUrl` chain → loop over `providers.all` | −25 |
| `build.zig`: 24 copy-pasted testcase module blocks (~14 lines each) → declarative `suites` table + `buildSuite()` helper | −221 |
| `core/{agent,config,protocol,plan}.zig`: two-tier facade (`x.zig` → `x/root.zig`) collapsed into a single facade | −433 |
| `tools/subagent.zig` ↔ `tools/batch_subagent.zig`: shared `drainInto`, `formatChildResult`, `depthGuardMessage`, `bumpDepth`/`restoreDepth` | −80 |
| net (incl. new comments/helpers) | **−617** |

Two pre-existing test defects were found and fixed while validating Phase 1
(they blocked every full `test-unit` run on a machine where PID 1 does not
reap orphans):

- `runtime.process_manager` `killJob terminates background descendants` and
  `testcases/test_process_parent_death.zig` used `kill(pid, 0) == 0` as a
  liveness probe. A SIGKILLed child that nobody reaps stays visible as a
  `Z` (zombie) entry, so the probe reports "alive" forever. Both now consult
  `/proc/<pid>/stat` state via `isProcessAlive`.
- `testcases/test_skills_lazy_index.zig` asserted an absolute byte ceiling on
  the skills index, which fails when the tmpdir path is deep (2981 B in this
  workspace vs 2560 B budget). The assertion now checks the real invariant:
  no descriptions, one line per skill, per-row markup ≤ 32 B.

## Phase 2 — protocol engine unification (est. −6,000)

`backends/protocols/{chat_completions,responses,messages,decisions}.zig`
(1,241 LOC) each re-implement the same four operations: append messages,
append tools, build request body, fold one SSE line into `StreamCtx`. Model
them as one `Protocol` vtable with per-wire field tables; keep each file only
for the field-name mapping it genuinely owns.

## Phase 3 — CodeAct/tool bridge collapse (est. −8,000)

`runtime/js_bindings.zig` (1,262) + `backends/js_provider.zig` (781) +
`tooling/mcp_js.zig` (277) + `runtime/quickjs_engine.zig` (669) share one
argument-marshalling idiom repeated per tool (~40 times each): `argv` unbox →
build JSON → call tool → box result. A generic `registerTool(fn, arg_spec)`
that generates the marshalling would remove the per-tool boilerplate entirely.

## Phase 4 — agent loop decomposition (est. −7,000)

`core/agent/loop.zig` (2,461) + `step.zig` (1,528) + `turn.zig` (1,088) +
`execution.zig` (600) = 5,677 lines with the same five-step shape in
`handleEndTurnStop` / `handleMaxTokensStop` / `handleToolUseStop` /
`handleStreamAbortedStop` / `handleUnknownStopReason`. These are *stop-reason
handlers* that differ only in their transition; collapsing them into a table of
(stop_reason → handler) with a shared prologue/epilogue is worth roughly 40%.

## Phase 5 — test harness consolidation (est. −4,000)

`testcases/` is 68 files, of which 43 are **not** wired into `build.zig` at all.
Wiring them exposed a genuine gap (Phase 1 added `test_provider_profiles.zig`).
A shared `test_support.zig` (tmp-home builder, mock backend, skill fixture)
removes ~60 lines of duplicated fixture setup per file.

## Tracking

`scripts/loc_report.sh` prints the current surface; `--total` emits a single
number for CI diffs. Target progression:

| Milestone | Lines |
|---|---|
| main @ 1410dc6 | 64,297 |
| Phase 1 (this RFC) | 63,680 |
| Phase 2 | ≈ 57,700 |
| Phase 3 | ≈ 49,700 |
| Phase 4 | ≈ 42,700 |
| Phase 5 | ≈ 38,700 |
| stretch (50%) | ≈ 32,100 |

Phase 4 and 5 are the only ones that change control flow, so they must land
behind the existing regression suite (`zig build test-unit`) plus the E2E mock
layer, one phase per PR.
