/-
  Formal model of mini's agent-protocol turn-termination logic (main @ pre-PR#92),
  used to find **missed cases**: situations where a turn is reported `completed`
  (and the plan force-marked `complete`) although the task is unfinished.

  Source of truth (mini repo, `src/core/agent/step.zig`, `src/core/plan/integration.zig`):

    handleEndTurnStop:
      watchdog_action =
        if cfg.prompt_enforcement_enabled
          then handleEndTurnWatchdog(req, hasRecentVerifiedMutation())
          else .no_action;                       -- ← default config lands here
      switch watchdog_action:
        .continue_loop => next_act
        .exit_loop     => stall .plan_stalled
        .no_action     => { last_turn_outcome = .completed; .complete }

    handleEndTurnWatchdog(_, last_mutation_verified):
      enforceable = plan_execution_pending || current_plan != null
                    || (!structured && plan_active)
      if enforceable && !last_mutation_verified && !isPlanOnlyRequest(req)
        then (retry-capped) .continue_loop | .exit_loop
        else .no_action                          -- ← mutation bypass

  Nothing in either path consults the *step ledger* (how many steps are pending,
  or whether required verification passed). That omission is what this file pins
  down, and what the fix (gateFinalAnswer / settleOnTurnEnd, PR #92) closes.
-/

namespace Mini

/-! ## Plan state -/

/-- A plan as the protocol sees it. `stepsTotal`/`stepsDone` is the ledger the
    harness tracks; `verificationOk` is the conjunction of all *required*
    step verifications. -/
structure Plan where
  stepsTotal : Nat
  stepsDone : Nat
  verificationOk : Bool
  deriving DecidableEq, Repr

/-- The single honest "done" predicate: every step finished AND verification passed. -/
def Plan.isFullyDone (p : Plan) : Bool :=
  decide (p.stepsDone ≥ p.stepsTotal) && p.verificationOk

/-- The plan still has committed-but-unfinished work. -/
def Plan.hasPendingWork (p : Plan) : Bool :=
  !p.isFullyDone

/-- A plan exists / is enforceable (≈ `current_plan != null || plan_execution_pending`). -/
def Plan.enforceable (_p : Plan) : Bool := true

/-! ## Config (mini defaults) -/

/-- `prompt_enforcement_enabled` defaults to **false** in `config/types.zig`,
    while `enable_structured_planning` defaults to **true**. -/
structure Config where
  promptEnforcement : Bool
  /-- Result of `hasRecentVerifiedMutation()`: the last act touched a real file. -/
  lastMutationVerified : Bool
  /-- `isPlanOnlyRequest(current_user_request)`. -/
  planOnlyRequest : Bool
  deriving DecidableEq, Repr

/-- The default config the user was running: no custom prompt, no skills, no flags. -/
def defaultConfig : Config :=
  { promptEnforcement := false, lastMutationVerified := false, planOnlyRequest := false }

/-! ## Terminal phases -/

/-- `plan/types.zig` `PlanPhase`, pre-fix. Only `.complete` is presented as "task done". -/
inductive Phase where
  | proposed | approved | executing | complete | rejected
  -- added by the fix: honest terminal phases, so a half-finished plan is never
  -- presentable as "Task completed"
  | incomplete | stalled | failed | cancelled
  deriving DecidableEq, Repr

/-- `proto.TurnOutcome`. -/
inductive Outcome where
  | completed | stalled | failed | cancelled
  deriving DecidableEq, Repr

/-- `WatchdogAction`. -/
inductive Watchdog where
  | continueLoop | exitLoop | noAction
  deriving DecidableEq, Repr

/-! ## The pre-fix decision procedure (transcribed from source) -/

/-- `handleEndTurnWatchdog` — note it never looks at the step ledger. -/
def handleEndTurnWatchdog (cfg : Config) (p : Plan) : Watchdog :=
  if p.enforceable && !cfg.lastMutationVerified && !cfg.planOnlyRequest then
    Watchdog.continueLoop   -- (retry cap ignored: both branches exist; cap → exitLoop)
  else
    Watchdog.noAction

/-- `handleEndTurnStop` — `prompt_enforcement_enabled = false` ⇒ `.no_action`. -/
def handleEndTurnStop (cfg : Config) (p : Plan) : Watchdog :=
  if cfg.promptEnforcement then handleEndTurnWatchdog cfg p else Watchdog.noAction

/-- `finalAnswerWatchdogTransition .no_action` ⇒ `.complete`, and
    `handleEndTurnStop` sets `last_turn_outcome = .completed` on that branch. -/
def decideOutcome (cfg : Config) (p : Plan) : Outcome :=
  match handleEndTurnStop cfg p with
  | Watchdog.continueLoop => Outcome.completed  -- loops, then eventually terminates
  | Watchdog.exitLoop     => Outcome.stalled
  | Watchdog.noAction     => Outcome.completed

/-- `completeOnTurnEnd`: ANY turn ending `.completed` writes `phase = .complete`
    and `is_complete = true`, with no ledger check. -/
def settlePhase (o : Outcome) (_p : Plan) : Phase :=
  match o with
  | Outcome.completed => Phase.complete
  | Outcome.stalled   => Phase.executing
  | Outcome.failed    => Phase.executing
  | Outcome.cancelled => Phase.executing

/-! ## The invariant the issue demands -/

/-- A turn may be reported as a completed task only if the plan is genuinely done. -/
def Honest (cfg : Config) (p : Plan) : Prop :=
  decideOutcome cfg p = Outcome.completed → p.isFullyDone = true

/-! ## MISSED CASES (proofs that the pre-fix protocol violates the invariant) -/

/-- **GAP 1 — the reported symptom, on the default config.**
    With `prompt_enforcement_enabled = false` (the mini default), *any* plan that
    still has pending steps ends the turn as `.completed` and is persisted as
    `phase = complete`. This is exactly "agent stops turn while the task is not
    done, no config changes, no custom prompt". -/
theorem gap1_default_config_completes_pending_plan :
    ∃ p : Plan, p.hasPendingWork = true ∧
      decideOutcome defaultConfig p = Outcome.completed ∧
      settlePhase (decideOutcome defaultConfig p) p = Phase.complete :=
  ⟨{ stepsTotal := 3, stepsDone := 1, verificationOk := false },
   by decide, by decide, by decide⟩

/-- **GAP 2 — the mutation bypass.** Even with the flag ON, a single verified
    file write in the last act (`lastMutationVerified = true`) is enough for the
    watchdog to return `.noAction`, i.e. "task completed", regardless of how many
    plan steps remain. Forward progress is not completion. -/
theorem gap2_verified_mutation_bypasses_pending_plan :
    ∃ (cfg : Config) (p : Plan),
      cfg = { defaultConfig with promptEnforcement := true, lastMutationVerified := true } ∧
      p.hasPendingWork = true ∧
      decideOutcome cfg p = Outcome.completed ∧
      settlePhase (decideOutcome cfg p) p = Phase.complete :=
  ⟨{ defaultConfig with promptEnforcement := true, lastMutationVerified := true },
   { stepsTotal := 3, stepsDone := 1, verificationOk := false },
   rfl, by decide, by decide, by decide⟩

/-- **GAP 3 — failed verification still reads as completion.**
    `Plan.isComplete()` (used pre-fix) only counts step *status*; a step whose
    required verification FAILED is still `completed`, so the plan is reported
    complete while its own acceptance check never passed. -/
theorem gap3_failed_verification_reads_complete :
    ∃ p : Plan, p.stepsDone ≥ p.stepsTotal ∧ p.verificationOk = false ∧
      decide (p.stepsDone ≥ p.stepsTotal) = true ∧
      decideOutcome defaultConfig p = Outcome.completed :=
  ⟨{ stepsTotal := 1, stepsDone := 1, verificationOk := false },
   by decide, by decide, by decide, by decide⟩

/-- **GAP 4 — fail-open default.** `AgentLoop.last_turn_outcome` is initialised to
    `.completed` (`loop.zig`). Any exit path that does not explicitly assign the
    outcome therefore reports success by default, not by evidence. -/
theorem gap4_default_outcome_is_completed :
    (Option.some Outcome.completed).getD Outcome.stalled = Outcome.completed := rfl

/-! ## The pre-fix protocol is *not* honest -/

theorem prefix_protocol_dishonest : ¬ ∀ (p : Plan), Honest defaultConfig p := by
  intro h
  have := h { stepsTotal := 3, stepsDone := 1, verificationOk := false }
  exact absurd (this rfl) (by decide)

/-- Consequently there exist runs that end `complete` with 1/3 steps done —
    the journal/`metadata.jsonl` symptom in the issue. -/
theorem prefix_can_persist_complete_with_partial_progress :
    ∃ p : Plan, p.stepsDone = 1 ∧ p.stepsTotal = 3 ∧
      settlePhase (decideOutcome defaultConfig p) p = Phase.complete :=
  ⟨{ stepsTotal := 3, stepsDone := 1, verificationOk := false }, rfl, rfl, by decide⟩

/-! ## The fix: a harness-invariant gate (PR #92) -/

/-- `PlanState.gateFinalAnswer` result. -/
inductive Gate where
  | allow | reinject | stall
  deriving DecidableEq, Repr

/-- The gate consults the ledger — deliberately *not* `prompt_enforcement_enabled`. -/
def gateFinalAnswer (p : Plan) : Gate :=
  if p.hasPendingWork then Gate.reinject else Gate.allow

/-- Fix decision: a final answer is rejected while work is pending; after the
    reinjection budget is spent the turn ends truthfully as `.stalled`. -/
def decideOutcomeFixed (_cfg : Config) (p : Plan) : Outcome :=
  match gateFinalAnswer p with
  | Gate.allow    => Outcome.completed
  | Gate.reinject => Outcome.stalled   -- budget exhausted
  | Gate.stall    => Outcome.stalled

/-- Post-fix settling (`settleOnTurnEnd`): `.complete` requires `isFullyDone`. -/
def settlePhaseFixed (o : Outcome) (p : Plan) : Phase :=
  match o with
  | Outcome.completed => if p.isFullyDone then Phase.complete else Phase.incomplete
  | Outcome.stalled   => Phase.stalled
  | Outcome.failed    => Phase.failed
  | Outcome.cancelled => Phase.cancelled

/-- The invariant, stated for the fixed protocol. -/
def HonestFixed (cfg : Config) (p : Plan) : Prop :=
  decideOutcomeFixed cfg p = Outcome.completed → p.isFullyDone = true

/-- **The invariant holds for every config and every plan.** -/
theorem fixed_honest : ∀ (cfg : Config) (p : Plan), HonestFixed cfg p := by
  intro cfg p h
  unfold decideOutcomeFixed at h
  unfold gateFinalAnswer at h
  by_cases hp : p.hasPendingWork = true
  · simp [hp] at h
  · cases hfd : p.isFullyDone with
    | true => rfl
    | false => simp [Plan.hasPendingWork, hfd] at hp

/-- **No config can ever persist `phase = complete` while work is pending.** -/
theorem fixed_never_complete_with_pending :
    ∀ (cfg : Config) (p : Plan), p.hasPendingWork = true →
      settlePhaseFixed (decideOutcomeFixed cfg p) p ≠ Phase.complete := by
  intro cfg p hp h
  have hd : decideOutcomeFixed cfg p = Outcome.stalled := by
    unfold decideOutcomeFixed
    unfold gateFinalAnswer
    simp [hp]
  rw [hd] at h
  simp [settlePhaseFixed] at h

/-- GAP 1 closed: the reported 1/3-step plan now stops as `stalled`. -/
theorem gap1_closed :
    settlePhaseFixed (decideOutcomeFixed defaultConfig
      { stepsTotal := 3, stepsDone := 1, verificationOk := false })
      { stepsTotal := 3, stepsDone := 1, verificationOk := false } = Phase.stalled := by
  decide

/-- GAP 2 closed: a verified mutation no longer buys a "completed" turn. -/
theorem gap2_closed :
    settlePhaseFixed (decideOutcomeFixed
      { defaultConfig with promptEnforcement := true, lastMutationVerified := true }
      { stepsTotal := 3, stepsDone := 1, verificationOk := false })
      { stepsTotal := 3, stepsDone := 1, verificationOk := false } = Phase.stalled := by
  decide

/-- GAP 3 closed: a step whose required verification failed is not completion. -/
theorem gap3_closed :
    settlePhaseFixed (decideOutcomeFixed defaultConfig
      { stepsTotal := 1, stepsDone := 1, verificationOk := false })
      { stepsTotal := 1, stepsDone := 1, verificationOk := false } = Phase.stalled := by
  decide

/-- Sanity: a genuinely finished + verified plan is still allowed to complete. -/
theorem fixed_allows_real_completion :
    settlePhaseFixed (decideOutcomeFixed defaultConfig
      { stepsTotal := 3, stepsDone := 3, verificationOk := true })
      { stepsTotal := 3, stepsDone := 3, verificationOk := true } = Phase.complete := by
  decide

/-! ## Completeness: every terminal transition is classified -/

/-- All ways a turn can terminate, as enumerated by `turn.zig`'s
    `switch (final_transition)` plus `runActRetryLoop`'s retry-exhaustion exit. -/
inductive Term where
  | complete              -- model returned a final answer
  | stall               -- action loop / plan stalled
  | fail                -- retries exhausted / provider failure
  | cancel              -- user interrupt
  deriving DecidableEq, Repr

/-- Current mapping to `TurnOutcome` (turn.zig). Note `.complete` — the only
    branch that does not consult any ledger. -/
def Term.toOutcome : Term → Outcome
  | .complete => .completed
  | .stall    => .stalled
  | .fail     => .failed
  | .cancel   => .cancelled

/-- **GAP 5 — retry-exhausted is honest, but the ledger is still ignored on the
    `.complete` branch.** After `max_retries` the turn correctly ends `.failed`;
    yet nothing prevents an earlier `.complete` while steps were pending, because
    `Term.complete → Outcome.completed` is unconditional. Formally: the map
    `Term.toOutcome` is total and `.completed` is reachable from a term that
    carries no ledger evidence. -/
theorem gap5_complete_branch_carries_no_ledger_evidence :
    ∃ p : Plan, p.hasPendingWork = true ∧
      (Term.complete.toOutcome = Outcome.completed) ∧
      settlePhase Term.complete.toOutcome p = Phase.complete :=
  ⟨{ stepsTotal := 3, stepsDone := 1, verificationOk := false }, by decide, rfl, by decide⟩

/-- Post-fix, the same terminal transition can no longer claim completion. -/
theorem gap5_closed :
    settlePhaseFixed Term.complete.toOutcome
      { stepsTotal := 3, stepsDone := 1, verificationOk := false } = Phase.incomplete := by
  decide

/-- **Every** terminal transition, post-fix, yields a phase that is honest about
    the ledger: `.complete` iff `isFullyDone`, otherwise a resumable phase. -/
theorem all_terminals_honest :
    ∀ (t : Term) (p : Plan),
      (settlePhaseFixed t.toOutcome p = Phase.complete ↔ p.isFullyDone = true) ∨
      (settlePhaseFixed t.toOutcome p ∈ [Phase.incomplete, Phase.stalled,
                                        Phase.failed, Phase.cancelled]) := by
  intro t p
  cases t <;> simp [Term.toOutcome, settlePhaseFixed] <;> (by_cases h : p.isFullyDone <;> simp [h])

/-! ## GAP 6 — the deepest miss: no structured plan ⇒ no completion criterion at all -/

/-- `PlanState.enforceable` as the code computes it:

      plan_execution_pending || current_plan != null ||
      (!enable_structured_planning && plan_active)

    `current_plan` is only ever set by `tryExtractPlan` — i.e. the *model* must
    have emitted a structured plan in a summary for the ledger to exist. When the
    model answers directly (no custom prompt, no skills, plain default config),
    `current_plan = null` and no plan keyword was seen, so the whole completion
    apparatus has nothing to enforce. -/
structure PlanState where
  /-- Is there a structured plan with a step ledger? -/
  hasStructuredPlan : Bool
  /-- `plan_execution_pending` / keyword-derived `plan_active`. -/
  planSignal : Bool
  /-- The actual work done, from the user's point of view. -/
  work : Plan
  deriving Repr

def PlanState.enforceable (s : PlanState) : Bool :=
  s.planSignal || s.hasStructuredPlan

/-- Watchdog on the real `enforceable` definition. -/
def handleEndTurnWatchdogState (cfg : Config) (s : PlanState) : Watchdog :=
  if s.enforceable && !cfg.lastMutationVerified && !cfg.planOnlyRequest then
    Watchdog.continueLoop
  else
    Watchdog.noAction

def handleEndTurnStopState (cfg : Config) (s : PlanState) : Watchdog :=
  if cfg.promptEnforcement then handleEndTurnWatchdogState cfg s else Watchdog.noAction

def decideOutcomeState (cfg : Config) (s : PlanState) : Outcome :=
  match handleEndTurnStopState cfg s with
  | Watchdog.continueLoop => Outcome.completed
  | Watchdog.exitLoop     => Outcome.stalled
  | Watchdog.noAction     => Outcome.completed

/-- No plan, no signal, nothing done: the harness still says "Task completed". -/
theorem gap6_no_plan_means_no_completion_criterion :
    ∃ s : PlanState,
      s.hasStructuredPlan = false ∧ s.planSignal = false ∧
      s.work.hasPendingWork = true ∧
      decideOutcomeState defaultConfig s = Outcome.completed ∧
      settlePhase (decideOutcomeState defaultConfig s) s.work = Phase.complete :=
  ⟨{ hasStructuredPlan := false, planSignal := false,
     work := { stepsTotal := 6, stepsDone := 0, verificationOk := false } },
   rfl, rfl, by decide, by decide, by decide⟩

/-- The fix closes it by gating on the *ledger*, not on plan bookkeeping:
    the turn can only complete when the work itself is done. -/
theorem gap6_closed :
    settlePhaseFixed (decideOutcomeFixed defaultConfig
      { stepsTotal := 6, stepsDone := 0, verificationOk := false })
      { stepsTotal := 6, stepsDone := 0, verificationOk := false } = Phase.stalled := by
  decide

/-- General statement: for every plan-state shape, the pre-fix protocol cannot
    distinguish "done" from "not done" — its outcome depends *only* on config
    flags and bookkeeping, never on `work.isFullyDone`. -/
theorem prefix_outcome_ignores_actual_work :
    ∀ (cfg : Config) (s₁ s₂ : PlanState),
      s₁.hasStructuredPlan = s₂.hasStructuredPlan →
      s₁.planSignal = s₂.planSignal →
      decideOutcomeState cfg s₁ = decideOutcomeState cfg s₂ := by
  intro cfg s₁ s₂ h1 h2
  unfold decideOutcomeState handleEndTurnStopState
  cases cfg.promptEnforcement
  · rfl
  · unfold handleEndTurnWatchdogState PlanState.enforceable
    rw [h1, h2]

/-! ## Axiom audit — no `sorryAx`, no extra assumptions. -/

#print axioms gap1_default_config_completes_pending_plan
#print axioms gap2_verified_mutation_bypasses_pending_plan
#print axioms gap3_failed_verification_reads_complete
#print axioms prefix_protocol_dishonest
#print axioms prefix_can_persist_complete_with_partial_progress
#print axioms fixed_honest
#print axioms fixed_never_complete_with_pending
#print axioms fixed_allows_real_completion
#print axioms gap5_complete_branch_carries_no_ledger_evidence
#print axioms all_terminals_honest
#print axioms gap6_no_plan_means_no_completion_criterion
#print axioms prefix_outcome_ignores_actual_work

end Mini
