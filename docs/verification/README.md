# Lean verification: agent-protocol completion gaps

Formal model of mini's turn-termination logic (`src/core/agent/step.zig`,
`src/core/plan/integration.zig`, `src/core/plan/types.zig`) written to answer one
question:

> **Which cases does the agent protocol miss when it decides a turn is "completed"?**

Reported symptom: with **mini's default config** (no flags changed, no custom
system prompt, no skills installed) the agent stops the turn while the task is
still unfinished, and the turn is reported as `Task completed`.

## How to check

Any Lean 4 toolchain (no Mathlib needed):

```bash
lean docs/verification/ProtocolGaps.lean
```

Expected output: only `#print axioms` lines, all of the form
`'Mini.<thm>' does not depend on any axioms` (or only `propext` / `Quot.sound`).
No `sorryAx` appears — the file contains no `sorry` or `admit`.

## What was modelled

| Code | Model |
|---|---|
| `PlanState.handleEndTurnWatchdog` | `handleEndTurnWatchdog` / `...State` |
| `handleEndTurnStop` (`prompt_enforcement_enabled` branch) | `handleEndTurnStop` |
| `finalAnswerWatchdogTransition` | `decideOutcome` |
| `PlanState.completeOnTurnEnd` | `settlePhase` |
| `Plan.isComplete` / verification conjunction | `Plan.isFullyDone` |
| `turn.zig switch (final_transition)` | `Term.toOutcome` |
| proposed fix (`gateFinalAnswer` / `settleOnTurnEnd`, PR #92) | `gateFinalAnswer` / `settlePhaseFixed` |

## The six missed cases (all proven on the pre-fix code)

| # | Missed case | Theorem |
|---|---|---|
| 1 | `prompt_enforcement_enabled = false` (the **default**) makes the entire completion watchdog a no-op: any plan, any number of pending steps, ends `.completed` and is persisted `phase=complete`. | `gap1_default_config_completes_pending_plan` |
| 2 | Even with the flag ON, one **verified file mutation** in the last act (`lastMutationVerified = true`) lets the final answer through, whatever the remaining steps. Forward progress ≠ completion. | `gap2_verified_mutation_bypasses_pending_plan` |
| 3 | A step whose **required verification failed** still counts as `completed`; `isComplete` only looks at step status, so `phase=complete` can be written while the plan's own acceptance check never passed. | `gap3_failed_verification_reads_complete` |
| 4 | `last_turn_outcome` is **initialised to `.completed`** (fail-open): any exit path that forgets to assign an outcome reports success by default. | `gap4_default_outcome_is_completed` |
| 5 | The `.complete` terminal transition carries **no ledger evidence**: `Term.complete → Outcome.completed` is unconditional, so retry-exhaustion is honest but normal completion is not. | `gap5_complete_branch_carries_no_ledger_evidence` |
| 6 | **Deepest miss.** `enforceable = plan_execution_pending ‖ current_plan ≠ null ‖ (legacy && plan_active)`. `current_plan` only exists if the *model* emitted a structured plan. When the model answers directly, there is no ledger at all — so there is no completion criterion, and the turn is still reported complete. Formally, the pre-fix outcome is **provably independent of the actual work**. | `gap6_no_plan_means_no_completion_criterion`, `prefix_outcome_ignores_actual_work` |

Gap 6 is the important one for the reported symptom: with a default config and
no prompt/skills, if the model never emits a structured plan, the harness has no
notion of "unfinished" to check against.

## The proposed fix is verified, not just claimed

(The fix itself lives in PR #92 / branch `fix/plan-incomplete-final-answer`; the
theorems below model it so the claim can be checked before merging.)

| Property | Theorem |
|---|---|
| The gate consults the ledger, not config flags. | `fixed_honest` |
| **No** config can persist `phase=complete` while work is pending. | `fixed_never_complete_with_pending` |
| Genuine completion (all steps + verification) is still allowed. | `fixed_allows_real_completion` |
| Gaps 1, 2, 3, 5 are each closed by the same gate. | `gap1_closed`, `gap2_closed`, `gap3_closed`, `gap5_closed` |
| **Every** terminal transition maps to an honest phase. | `all_terminals_honest` |

On `main` the invariant is provably violated (`prefix_protocol_dishonest`,
`prefix_can_persist_complete_with_partial_progress`), which is exactly the
`metadata.jsonl` line `phase=complete, steps_completed=1/3` in the issue.

## Remaining limitation (honest scope of the fix)

The fix makes **every plan the harness knows about** honest. It cannot invent a
ledger for a plan that was never emitted — that is gap 6's root: the *criterion*
for "the task is done" only exists once a structured plan exists. Closing gap 6
fully needs a second, plan-independent completion signal (e.g. a required
`task_done` verification act, or treating "no plan emitted" as its own explicit
outcome instead of silently defaulting to `completed`).

---

# Lean verification: watchdog self-kill guard

Formal model of every path by which mini's watchdog / shutdown code sends a
signal, written to answer one question:

> **Can a watchdog kill hit mini itself, and which signalling discipline
> provably cannot?**

Reported symptom: `pkill -f "zig build"` (or a stale tracked pid) kills the
agent's own shell — the watchdog kills the process it is supposed to protect.

```bash
lean docs/verification/WatchdogSelfKill.lean
```

Same expectations as above: only `#print axioms` lines, no `sorry`/`admit`.

## What was modelled

| Code | Model |
|---|---|
| `process_manager.signalProcessGroup` (old: only `pid > 0`) | `oldGroupKill` |
| its `kill(pid)` fallback (ESRCH path, MCP children) | `oldGroupKillFallback` |
| `bash.interruptCurrent` / `forceKillCurrent` | same old shape over `g_active_pid` |
| `registry.interruptActiveMcp` / `forceKillActiveMcp`, `mcp.McpServer.shutdown` | same old shape over `child_pid` (children had **no** own group — inherited mini's) |
| `runGuardian` handler `kill(0, 9)` | `guardianKill0` |
| shell-level `pkill -f PATTERN` | `patternKill` |
| **fix** `process_manager.isSafeSignalTarget` + `signalProcessGroup` / `signalProcessPid` | `Guard`, `guardedGroupTarget`, `guardedPidFallback` |

Three recipient shapes are kept separate (`hitsPid`, `hitsGroup`,
`hitsCallerGroup`) so each hazard is named instead of hidden in an `if`-chain:
`kill(t>0)` → exactly `t`; `kill(-g)` → group `g`; `kill(0)` → caller's group.

## Self-hit witnesses on the pre-fix code

| # | Hazard | Theorem |
|---|---|---|
| 1 | Stale/recycled tracked pid equal to `getpid()`: the `kill(pid)` fallback is direct suicide (this is `pkill -f` in syscall form). | `old_pid_hits_self_when_pid_is_selfPid` |
| 2 | Tracked pid equal to `getpgrp()`: `kill(-pid)` kills mini's whole group even though `pid ≠ selfPid`. | `old_group_hits_self_when_pid_is_selfPgid` |
| 3 | `pkill -f PATTERN` matches the caller's own command line by construction. | `pattern_kill_can_hit_self` |
| 4 | Guardian `kill(0)` hits its own group — safe for the parent **only** because `setpgid(0,0)` ran first. | `hitsCallerGroup_always`, `guardian_kill0_parent_safe` |

## Replacement candidates (safe ∧ complete)

| Variant | Safe | Complete | Verdict |
|---|---|---|---|
| `guardedGroupTarget` + `guardedPidFallback` (`pid>0 ∧ pid≠getpid() ∧ pid≠getpgrp()`, then `kill(-pid)` → `kill(pid)`) | ✅ `guarded_group_safe`, `guarded_pid_safe` | ✅ `guarded_group_complete`, `guarded_fires_on_genuine` | **chosen** |
| `pidOnlyTarget` | ✅ `pid_only_safe` | ❌ leaks grandchildren — `pid_only_incomplete` | only for children without their own group (MCP today) |
| `strictLeaderTarget` (re-check `getpgid(pid)=pid`) | ✅ `strict_leader_safe` | ❌ dead leader ⇒ orphaned group survives — `strict_leader_incomplete` | rejected |
| `memberListTarget` (pidfd/cgroup sweep) | ✅ iff self not enumerated — `member_list_safe` | ✅ iff enumerator covers group — `member_list_complete` | future work |
| `cooperativeTarget` (never signal) | ✅ `cooperative_safe` | ❌ by design | not acceptable for a watchdog |

Both guard clauses are **necessary**: clause `pid ≠ getpid()` covers witness 1,
clause `pid ≠ getpgrp()` covers witness 2. Removing either re-opens a self-kill
(`guarded_refuses_self` pins the refusal on both self values).

`guarded_safe_and_complete` packages the chosen variant: it fires on every
genuine managed group (live leader with `pgidOf pid = pid`, i.e. what
`spawnManaged`'s `pgid = 0` arranges), reaches every member, and hits mini
neither via `kill(-pid)` nor via the fallback. A finite exhaustive check over
all pid triples in `1..6` (`finite_old_admits_self_hit`, `finite_guard_exact`)
confirms the guard accepts *iff* neither hit shape occurs.

## Side conditions the fix must keep (proved, not assumed)

1. **MCP children keep inheriting mini's group** (spawn stays unchanged on
   purpose): `kill(-child_pid)` was always an ESRCH no-op there, so the plain
   pid signal is the only effective one — hence `signalProcessPid` for that
   path. Giving them `pgid = 0` later (to sweep their descendants) is safe to
   do only together with making them survive mini's death some other way
   (today they die because the terminal's SIGINT reaches them through mini's
   group); that is a follow-up, not a silent behaviour change here.
2. **Guardian handler only after `setpgid(0,0)` succeeds** — that is what makes
   `kill(own_pgid)` safe for the parent (`guardian_kill0_parent_safe`); the
   handler now checks `getpgrp() == getpid()` and skips the signal otherwise.
3. **Never derive kill targets from command-line patterns** — `patternKill`
   cannot be made safe.

---

# Lean verification: Plan Middleware & End-Turn Looper logic gaps (post PR #105)

Formal model of mini's Plan Middleware Pipeline and End-Turn Looper
(`src/core/plan/{middleware,integration,types,store}.zig`,
`src/core/agent/{execution,step,subagent,turn}.zig`,
`src/tooling/registry.zig`), written in Lean 4 (no Mathlib, no `sorry`, no
`Lean.ofReduceBool`) to answer:

> **What logic flaws remain in the single-authority looper, plan store,
> replanning, and subagent dispatch paths after PR #105?**

```bash
lean docs/verification/LooperGaps.lean
```

Expected output: 3 finite exhaustive scan `#eval` summaries and 27
`#print axioms` lines depending only on standard core Lean axioms (`propext`,
`Classical.choice`, `Quot.sound`) — zero warnings, zero `sorryAx`.

## Exhaustive finite scans

| Scan | State space | Current code violations | Fixed model violations | Theorems |
|---|---:|---:|---:|---|
| 1-step `looperDecision` honesty | 30 | **8** | **0** | `gap1_exhaustive_1step_has_violations`, `gap1_exhaustive_1step_fixed_zero` |
| 2-step DAG `looperDecision` honesty | 450 | **112** | **0** | `gap1_exhaustive_2step_current_violations`, `gap1_exhaustive_2step_fixed_zero` |
| Store × Live split-brain (`decideEndTurn`) | 576 | **90** | **0** | `split_brain_scan_current_violations`, `split_brain_fixed_universal`, `split_brain_scan_fixed_zero` |

## Ten proven logic gaps

| # | Bug in current Zig code | Source location | Witness / Proof | Fixed proof |
|---|---|---|---|---|
| 1 | `routingChoose` counts `pending` only over `.pending`/`.active`, returning `.all_done` → `.allow_final` (`.completed`) on plans with a `.failed` step or an unverified `.completed` step. | `middleware.zig:101-111, 171-192` | `gap1a_failed_step_allows_final`, `gap1b_unverified_completed_allows_final` (8/30 1-step, 112/450 2-step) | `fixed_looper_honest` (universal) |
| 2 | `settleOnTurnEnd` returns early on `.complete && isFullyDone()` without calling `clearPlan()`, leaking the completed plan into Turn 2 (`resetTurn` skips `clearPlan`, `tryDetectPlanInResponse` rejects new plans, `getToolHint` still filters Turn 2 tools). | `integration.zig:314, 334, 553-645`, `execution.zig:210-218` | `gap2_completed_plan_leaks_to_next_turn` | `fixed_settle_always_clears` (universal) |
| 3 | Store-vs-memory split-brain: `setStructuredPlan` does not persist, while `decideEndTurn` reads `store.restore(request_hash)` first (no TTL, no `plan_id` check). A previously completed plan for the same prompt shadows a fresh 0/N plan and returns `.allow_final`. | `integration.zig:153-174, 394-425` | `gap3_stale_store_shadows_fresh_plan` | `gap3_closed_fresh_plan_never_shadowed` (universal) |
| 4 | Replan dead-end (session `journal_24794.jsonl` act 118): `tryDetectPlanInResponse` skips parsing whenever `current_plan != null`, ignoring explicit JSON replans; `setStructuredPlan` also fails to reset `final_answer_blocks` while `plan_drift_score` grows unbounded. | `integration.zig:153-174, 585-600`, `execution.zig:150-157` | `gap4a_session24794_replan_ignored_and_stalls`, `gap4b_setStructuredPlan_retains_spent_budget` | `fixed_replan_converges_to_allow_final` |
| 5 | `proposalFromTool` returns `null` on optional `tool_hint = null` and checks raw `std.mem.eql` instead of `registry.normalizeToolName` (mismatching `filterDefinitionsForPlan` for `"edit"`/`"sh"`/`"read"` aliases), guaranteeing stall. | `middleware.zig:131-144`, `registry.zig:1117-1157` | `gap5a_null_hint_never_proposes`, `gap5b_alias_hint_never_proposes` | `fixed_proposal_matches_normalized_and_null` (universal) |
| 6 | `/plan reject` sets `phase = .rejected` without clearing `current_plan`; `trackPlanToolExecution` ignores all tools while `looperDecision` still blocks final answers until `.stall`. | `integration.zig:242-248`, `execution.zig:134`, `middleware.zig:171-192` | `gap6_rejected_plan_deadlocks` | `fixed_rejected_plan_allows_final` |
| 7 | `maybeDispatchPlanStep` (single-step subagent) never calls `activateReadyStep` after `commitCandidate`; `syncDerived` only clamps `current_step_idx`, so step 0 is re-dispatched forever and step 1 never runs. | `subagent.zig:156-244`, `middleware.zig:255-265` | `gap7_subagent_single_step_redispatches_step0` | `fixed_subagent_advances_and_completes` |
| 8 | `Plan.fromJson` only accepts `std.json.Value.integer` (`i64`) for `request_hash`; in Zig 0.16.0, `u64 >= 2^63` (50% of FNV-1a hashes) parses as `.number_string` → `0`. `settleOnTurnEnd` then persists `.failed`/`.cancelled` under key `0`, allowing `restoreRunning(H)` to resurrect the old `.executing` plan. | `types.zig:780-783`, `integration.zig:308-319` | `gap8_high_bit_hash_resurrects_failed_plan` (universal for `h >= 2^63`) | `fixed_hash_roundtrip_never_resurrects_failed_plan` (universal) |
| 9 | On `.park_awaiting_approval`, `handleEndTurnStop` appends the directive to history and returns `.stall`, which `runActRetryLoop` immediately wipes via `history.truncate(act_history_checkpoint)`. | `step.zig:933-940`, `turn.zig:905-908` | `gap9_park_directive_erased_by_retry_truncate` (universal) | — |
| 10 | Ghost store resurrection & un-cancelling: when `current_plan == null` (e.g. previous plan was `.cancelled`, `.rejected`, or expired >30m TTL so `tryRestoreFromStore` returned `null`), `decideEndTurn` still loads it via `store.restore(request_hash)` and stalls the turn; `settleOnTurnEnd(.stalled)` then overwrites `.cancelled` with `.stalled` (non-terminal), **un-cancelling** it for the next turn. | `integration.zig:308-320, 394-410, 610-635`, `store.zig:124-200` | `gap10a_cancelled_ghost_blocks_and_uncancels_on_noplan_turn`, `gap10b_expired_ttl_ghost_stalls_noplan_turn` (90/576 split-brain scan) | `split_brain_fixed_universal`, `split_brain_scan_fixed_zero` |
