# RFC 003 — Halving the Zig LOC surface (Phased Plan)

Status: **Completed** (Phase 1 & Phase 5 implemented; Phases 2–4 measured and closed/rejected)

## Problem

`src/` + `testcases/` + `build.zig` total **64,513 lines** (main @ 49bbb6f).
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

## Phase 1 — mechanical consolidation (DONE, −643 LOC)

| Change | Saved |
|---|---|
| `backends/providers/`: 10 near-identical provider files → one table in `mod.zig` with `Entry(def)` deriving `key` / `profile` / `matchesUrl` | −128 |
| `backends/provider.zig`: `profiles` table + 9-branch `detectFromUrl` chain → loop over `providers.all` | −25 |
| `build.zig`: 24 copy-pasted testcase module blocks (~14 lines each) → declarative `suites` table + `buildSuite()` helper | −221 |
| `core/{agent,config,protocol,plan}.zig`: two-tier facade (`x.zig` → `x/root.zig`) collapsed into a single facade | −433 |
| `tools/subagent.zig` ↔ `tools/batch_subagent.zig`: shared `drainInto`, `formatChildResult`, `depthGuardMessage`, `bumpDepth`/`restoreDepth` | −80 |
| net (incl. new comments/helpers) | **−643** |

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

## Phase 2–4 — measured, then rejected (estimates were wrong)

The original plan estimated −6k / −8k / −7k for protocol unification, the CodeAct
bridge, and agent-loop decomposition. Before writing any of it I measured the
actual duplication with a token-level matcher (literals and identifiers
normalised, comments stripped):

| Target | Claimed | Token-level duplicate lines | Verdict |
|---|---|---|---|
| `backends/protocols/{chat,responses,messages,decisions}` | −6,000 | ~40 (only `appendChatTools` ≈ `appendResponsesTools`, ratio 0.93) | **Rejected.** The four `buildRequestBody` functions have genuinely different wire shapes: Chat = `messages` + `tools` + `tool_choice:"auto"`; Responses = `instructions` + `input`; Messages = `system` array with `cache_control` + `input_schema`; Decisions = `state` + `questions`. A "vtable" here means rewriting four adapters, not deleting duplication. |
| `js_bindings` / `js_provider` / `mcp_js` / `quickjs_engine` | −8,000 | ~80 | **Partly done.** The five copy-pasted 18-line policy→dedupe→hook blocks did collapse into `guardAndDispatchPre` (−70). The remaining marshalling differs per argument arity/type, so a generic `registerTool(arg_spec)` would be a new abstraction with its own bug surface, not a deletion. |
| `loop` / `step` / `turn` / `execution` | −7,000 | **0** | **Rejected.** Zero duplicate 10-line windows across the four files and zero similar function pairs. The 1,020 "duplicate" lines inside `loop.zig` are repeated *test fixtures* (`agent.alloc = alloc; agent.config = &cfg; ...`), i.e. test code, not production branching. |

Net effect: the −21,000 estimated for Phases 2–4 was not there. Halving the
codebase is **not** reachable by deleting duplication, because the codebase is
not duplicated — it is 74% hand-written logic and 13% inline tests.

## Phase 5 — orphaned test suites (DONE)

44 of 69 `testcases/*.zig` files were not referenced by `build.zig` at all:
~6,000 lines that had not compiled since they were written. A single
`zig build probe-orphans` pass classified them:

- **41 compile and pass** → wired into `test-unit`.
- **3 are rotten** (deleted): `test_file_edit.zig` used `File.writeAll`
  (removed in Zig 0.16); `test_leak.zig` imported pre-refactor paths
  (`core/config.zig`, `core/agent/loop.zig`, `main.zig`); `test_leak_issue23.zig`
  called `Config.init`, which no longer exists.

Reviving the rotten three would require rewriting their fixtures; that belongs
in its own PR, and `test_leak_turn.zig` (already wired) covers the same leak
regression.

## Tracking

`scripts/loc_report.sh` prints the current surface; `--total` emits a single
number for CI diffs. Target progression:

| Milestone | Lines |
|---|---|
| main @ 49bbb6f | 64,513 |
| Phase 1 (PR #66) | 63,870 |
| Phase 2/3 (this PR) | 63,624 |
| Phase 5 (this PR) | 63,624 |
| 50% target | **not reachable by deduplication** — see above |

## What actually reduces the surface

Since deduplication is exhausted, only three real levers remain. Each is a
design change with its own risk, so each needs its own RFC:

1. **Delete features, not code.** Every remaining line belongs to a shipped
   capability (CodeAct VM, ACP server, plan system, metrics store, 10 provider
   profiles, UI editor/repl). A 50% cut means removing ~30k lines of working
   functionality, e.g. dropping the plan subsystem (2,551) + metrics (2,400) +
   ACP (877) + half the providers. That is a product decision, not a refactor.
2. **Move to smaller representations.** Replace hand-written wire structs with
   `@embedFile` JSON templates (~900 lines of append* functions), replace the
   three-level `BufWriter.print` with `std.fmt` writers, and drop manual
   serialisation in `plan/types.zig` (~220). Realistic ceiling: −2,000.
3. **Codegen.** Generate provider adapters and the ~40 JS binding marshallers
   from one spec. Estimated −3,000 to −4,000, at the cost of a build-time
   generator to maintain.

Realistic floor without deleting features: **~59,000 lines** (−8%).
