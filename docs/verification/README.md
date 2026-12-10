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
