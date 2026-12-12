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

# Lean verification: Unified Plan Middleware & End-Turn Looper Model

Unified multi-turn formal model of mini's Plan Middleware Pipeline and End-Turn Looper
(`src/core/plan/{types,parser,middleware,integration,store}.zig`,
`src/core/agent/{execution,step,subagent,turn}.zig`), written in Lean 4
(zero Mathlib, zero `sorry`, zero `Lean.ofReduceBool`) to:

1. **Discover design-level logic flaws automatically** via a bounded BFS model checker
   over a single coupled multi-turn transition system (no hardcoded per-bug witnesses), and
2. **Prove universal safety & liveness invariants** by structural induction over ALL
   unbounded reachable traces (`Reachable`), quantifying over arbitrary untrusted LLM
   `RawPlan` payloads, arbitrary `reqHash : Nat`, and arbitrary transient `PlanStore`
   I/O save failures (`saveOk : Bool`).

```bash
lean docs/verification/PlanLooperModel.lean
```

Expected output: BFS discovery summaries across `Policy.pr105`, `Policy.pr106Draft`, and
`Policy.verified`, followed by 7 `#print axioms` lines depending only on standard core Lean
axioms (`propext`, `Classical.choice`, `Quot.sound`) — zero errors, zero warnings, zero `sorryAx`.

## Part I — Automated BFS Counterexample Discovery (No Hardcoded Gaps)

All three policies execute inside the **exact same unified transition system**
(`SystemState`, `Action`, `step`) against the **same 5 bug-agnostic architectural invariants**
up to depth 7 (with multi-turn transitions, untrusted LLM plan payloads, subagent dispatch,
user reject/cancel, TTL expiry, and `saveOk = false` I/O faults):

| Policy | Explored states | Violated invariants discovered by BFS | Shortest counterexamples |
|---|---:|---:|---|
| `Policy.pr105` (`origin/main` baseline) | 1,824 | **4** | `Inv5_ValidDAG` (len 2), `Inv1_HonestCompletion` (len 3), `Inv3_TurnIsolation` (len 3), `Inv2_StoreLiveCoherence` (len 5) |
| `Policy.pr106Draft` (first draft fix) | 2,158 | **4** | `Inv1_HonestCompletion` (len 2), `Inv5_ValidDAG` (len 2), `Inv2_StoreLiveCoherence` (len 4), `Inv4_BoundedTermination` (len 6) |
| `Policy.verified` (hardened design) | 1,938 | **0** | None |

### Additional design flaws discovered by BFS & inductive proof obligations (beyond PR #105 bugs)

1. **Untrusted LLM self-certification (`Inv1_HonestCompletion`)**: `parser.zig` accepted
   LLM-supplied `"status": "completed"` / `"skipped"` and `"phase": "complete"`, and
   `Plan.verificationSatisfied` exempted `.skipped` steps even when `verification != null`.
   Fixed via an explicit admission boundary (`PlanState.admitLlmPlan`) that sanitizes all
   untrusted LLM status/phase claims to `.proposed` / `.pending` / `.skipped`, plus strict
   verification checking across both `.completed` and `.skipped` in `types.zig` and `middleware.zig`.
2. **Unvalidated DAG admission (`Inv5_ValidDAG`)**: `validateDAG` existed only in tests and
   did not guard against duplicate step IDs. Fixed via `Plan.isValidDAG` (`hasUniqueStepIds` +
   `validateDAG`) enforced in `admitLlmPlan`.
3. **Store–Live regression under transient `save()` failure (`Inv2_StoreLiveCoherence`)**:
   `middleware.persist` swallows I/O errors; when `save()` fails after a step commits, the store
   retains a stale snapshot with the *same `plan.id`*, causing `decideEndTurn` / `settleOnTurnEnd`
   to regress live progress. Fixed via monotonic `Plan.revision` bumped on every middleware write
   (and on `restoreRunning` resume), checking `cp.id == live.id and cp.revision >= live.revision`.
4. **Unbounded replan / reject-replan reset loop (`Inv4_BoundedTermination`)**: Resetting
   `final_answer_blocks = 0` on every replan without a per-turn cap (or resetting it on `/plan reject`
   without tracking `had_plan_in_turn`) broke bounded looper termination. Fixed via
   `max_replans_per_turn = 3`, `had_plan_in_turn`, and `replan_count` preserved across `/plan reject`.

## Part II — Universal Inductive Proofs (`Policy.verified`, Unbounded Traces)

Proven by structural induction on `Reachable` (`docs/verification/PlanLooperModel.lean`):

| Property | Universal Theorem | Scope |
|---|---|---|
| Master state invariant | `reachable_verified_inv` | All 21 coupled safety, coherence, freshness, ordering & budget clauses over all reachable states |
| Honest completion & untrusted input isolation | `verified_honest_completion` | `.allow_final` and store `isComplete = true` imply every step was harness-committed and passed required verification |
| Store–Live coherence under save faults | `verified_store_live_coherence` | `llmFinalAnswer` always matches live truth under arbitrary `saveOk = false` I/O faults |
| Multi-turn isolation & terminal store monotonicity | `verified_turn_isolation` | `inTurn = false → live = none` and terminal store entries are never un-cancelled |
| Bounded termination (Liveness) | `verified_bounded_termination` | `replanCount ≤ 3`, `blocks ≤ 2`, `totalReinjects ≤ 8` across every turn |
| Admitted DAG well-formedness | `verified_valid_dag` | Every live and persisted plan has unique step IDs and an acyclic dependency graph |
| Progress / convergence under save faults | `verified_progress_converges_under_save_fault` | 2-step DAG (alias hint + required verification + null hint) converges through 422 retry and save faults to `.allow_final` |

---

# Known scope limitation: replanning across turns (mini#108)

Reality check on `verified_bounded_termination`: the bound is **per turn**, not per
session. `step .verified (.startTurn h)` resets `replanCount := 0` and
`hadPlanInTurn := false` (`PlanLooperModel.lean:466-483`), and the BFS universe only
contains two `startTurn` hashes at depth 7 (`PlanLooperModel.lean:763-775`). An
N-turn session therefore admits up to `4·N` replans by construction — which is
exactly the reported symptom (after 1–2 days of use a high-effort thinking model
replans many times per task).

Four model-level gaps made this invisible:

1. **No session-scoped counter.** `replanCount` is turn-local; there is no
   `replanTotal` and no invariant about it.
2. **No aborted-turn action.** The code can leave the turn without
   `settleOnTurnEnd` (`executeTurnWorker`'s `try runActRetryLoop`, `turn.zig`);
   the model has no `turnAborted`/`restart`, so the state it produces
   (`live ≠ none ∧ hadPlanInTurn = false`) is unrepresentable.
3. **No progress-monotonicity invariant.** `buildPlanFromRaw` rebuilds every step
   as `.pending`; nothing forbids a replan from discarding finished work.
4. **Attempts are not modelled.** A rejected/invalid plan leaves the state
   unchanged, so "invalid plan on every act" is an unobservable self-loop.

The production fixes for these live in `PlanState` (`src/core/plan/integration.zig`)
and are regression-tested there under `mini#108`:

| Fix | Code |
|---|---|
| Live-plan turn start counts as a replan (aborted turn cannot grant a free one) | `PlanState.resetTurn` sets `had_plan_in_turn = current_plan != null` |
| Every abnormal turn exit settles the open plan | `defer` in `AgentLoop.executeTurnWorker` (`turn.zig`) |
| Attempt budget (`max_replan_attempts_per_turn`) + explicit rejection notice injected before the next act | `PlanState.tryDetectPlanInResponse`, `takeReplanNotice`, `GuidanceProgressContext.inject` |
| Per-lineage replan budget persisted in the plan (`replan_count`), survives restore/restart | `Plan.replan_count`, `admitLlmPlan`, `max_replans_per_lineage` |
| Progress monotonicity: carry finished steps, refuse a replan that loses them unless `/plan replan` authorises it | `Plan.mergeCommittedFrom`, `finishedCount` |
| Identical re-emission is a no-op that still consumes budget | `Plan.sameContentAs` |
| Resume cap: stop re-arming the same unfinished plan forever | `Plan.resume_count`, `max_resumes`, `tryRestoreFromStore` |
| Drift/verification nudges no longer invite a replan on a single mismatch | `execution.zig` drift streak, `prompts/plan.zig` |

Re-proving the bound at session scope requires adding
`replanTotal`/`replanStreak`/committed-progress evidence to `SystemState`, the
actions `turnAborted` and `restart` (store kept, in-memory counters lost), an
`llmEmitInvalidPlan` action that counts attempts, and BFS over ≥4 `startTurn`
transitions interleaved with aborts at depth ≥12.
