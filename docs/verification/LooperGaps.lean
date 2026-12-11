/-
  Formal model of mini's Plan Middleware Pipeline & End-Turn Looper
  (post PR #105, `src/core/plan/{middleware,integration,types,store}.zig` and
  `src/core/agent/{execution,step,subagent,turn}.zig`), written in Lean 4
  (zero Mathlib, zero `sorry`) to find logic bugs across the full looper
  lifecycle and verify fixes.

  Source-to-model map:
    * `middleware.routingChoose` / `looperDecision`    -> `routingChoose` / `looperDecision`
    * `middleware.proposalFromTool`                    -> `proposalFromTool`
    * `integration.PlanState.setStructuredPlan`        -> `setStructuredPlan`
    * `integration.PlanState.tryDetectPlanInResponse`  -> `tryDetectPlanInResponse`
    * `integration.PlanState.decideEndTurn`            -> `decideEndTurn`
    * `integration.PlanState.settleOnTurnEnd`          -> `settleOnTurnEnd`
    * `integration.PlanState.resetTurn` / `restore`    -> `nextTurnStart`
    * `subagent.maybeDispatchPlanStep`                 -> `dispatchSubagentStep`
    * `types.Plan.fromJson` + `store.PlanStore`        -> `fromJsonHash` / `settleWithStore`
    * `step.handleEndTurnStop` + `turn.runActRetryLoop`-> `parkAndRunRetryLoop`

  Run:
    lean docs/verification/LooperGaps.lean
-/

namespace MiniLooper

/-! ## Core types (transcribed from `src/core/plan/types.zig` & `middleware.zig`) -/

inductive StepStatus where
  | pending | active | completed | failed | skipped
  deriving DecidableEq, Repr

inductive PlanPhase where
  | proposed | approved | executing | complete | rejected
  | incomplete | stalled | failed | cancelled
  deriving DecidableEq, Repr

def isTerminalPhase : PlanPhase → Bool
  | .complete | .rejected | .failed | .cancelled => true
  | .proposed | .approved | .executing | .incomplete | .stalled => false

inductive VerifSpec where
  | none | required
  deriving DecidableEq, Repr

inductive VerifStatus where
  | skipped | passed | failed
  deriving DecidableEq, Repr

inductive CanonTool where
  | file_edit | bash | file_read
  deriving DecidableEq, Repr

/-- Raw tool_hint string as parsed into `PlanStep.tool_hint`.
    `registry.normalizeToolName` maps aliases (`edit`/`sh`/`read`) to canonical
    tool names when filtering tools, while `middleware.proposalFromTool` checks
    raw string equality (`std.mem.eql`). -/
inductive RawHint where
  | none
  | canon (t : CanonTool)
  | alias_edit
  | alias_sh
  | alias_read
  deriving DecidableEq, Repr

def normalizeHint : RawHint → Option CanonTool
  | .none => Option.none
  | .canon t => Option.some t
  | .alias_edit => Option.some .file_edit
  | .alias_sh => Option.some .bash
  | .alias_read => Option.some .file_read

def rawHintMatchesCanon (h : RawHint) (t : CanonTool) : Bool :=
  match h with
  | .canon t' => decide (t' = t)
  | _ => false

structure PlanStep where
  id : Nat
  deps : List Nat
  status : StepStatus
  toolHint : RawHint := .canon .file_edit
  verif : VerifSpec := .none
  verifStatus : VerifStatus := .skipped
  subagentMode : Bool := false
  deriving DecidableEq, Repr

structure Plan where
  planId : Nat
  reqHash : Nat
  phase : PlanPhase
  steps : List PlanStep
  deriving DecidableEq, Repr

def Plan.allDepsSatisfied (p : Plan) (s : PlanStep) : Bool :=
  s.deps.all fun depId =>
    p.steps.all fun st =>
      if st.id == depId then st.status == .completed || st.status == .skipped else true

def Plan.findReadyStepIndexAux (p : Plan) : List PlanStep → Nat → Option Nat
  | [], _ => none
  | s :: rest, idx =>
      if (s.status == .pending || s.status == .active) && p.allDepsSatisfied s then
        some idx
      else
        p.findReadyStepIndexAux rest (idx + 1)

def Plan.findReadyStepIndex (p : Plan) : Option Nat :=
  p.findReadyStepIndexAux p.steps 0

/-- `types.zig:443` — all steps completed or skipped, non-empty. -/
def Plan.isComplete (p : Plan) : Bool :=
  !p.steps.isEmpty && p.steps.all fun s => s.status == .completed || s.status == .skipped

/-- `types.zig:458` — every completed step with a declared verification passed. -/
def Plan.verificationSatisfied (p : Plan) : Bool :=
  p.steps.all fun s => !(s.verif == .required && s.status == .completed && s.verifStatus != .passed)

/-- `types.zig:475` — single honest "done" predicate. -/
def Plan.isFullyDone (p : Plan) : Bool :=
  p.isComplete && p.verificationSatisfied

/-- `types.zig:480` — true while committed work remains unfinished. -/
def Plan.hasPendingWork (p : Plan) : Bool :=
  !p.steps.isEmpty && !p.isFullyDone

def Plan.completedCount (p : Plan) : Nat :=
  (p.steps.filter fun s => s.status == .completed).length

/-! ## Section 1: `routingChoose` and `looperDecision` (`middleware.zig:101-192`) -/

inductive RoutingResult where
  | active_step (idx : Nat) (stepId : Nat)
  | none_ready (pending : Nat)
  | all_done
  deriving DecidableEq, Repr

inductive LooperDecision where
  | allow_final
  | park_awaiting_approval
  | reinject (stepIdx : Option Nat) (stepId : Option Nat)
  | none_ready (pending : Nat)
  | stall
  deriving DecidableEq, Repr

/-- Exact transcription of `middleware.zig:101-111`.
    Notice `pending` counts ONLY `.pending` and `.active` — NOT `.failed` and
    NOT `.completed` steps whose verification failed. -/
def routingChoose (p : Plan) : RoutingResult :=
  match p.findReadyStepIndex with
  | some idx =>
      match p.steps[idx]? with
      | some s => .active_step idx s.id
      | none => .none_ready 0
  | none =>
      let pending := (p.steps.filter fun s => s.status == .pending || s.status == .active).length
      if pending == 0 && !p.steps.isEmpty then .all_done else .none_ready pending

/-- Exact transcription of `middleware.zig:171-192`. -/
def looperDecision (p : Plan) (blocks cap : Nat) (awaitingApproval : Bool) : LooperDecision :=
  if p.steps.isEmpty || !p.hasPendingWork then .allow_final
  else if awaitingApproval then .park_awaiting_approval
  else if blocks >= cap then .stall
  else match routingChoose p with
    | .active_step idx sid => .reinject (some idx) (some sid)
    | .none_ready pend => .none_ready pend
    | .all_done => .allow_final

/-- Honesty invariant: `looperDecision` must NEVER return `.allow_final` while
    the plan still has unfinished/unverified work (unless explicitly user-rejected). -/
def looperViolatesHonesty (p : Plan) (blocks cap : Nat) (awaitingApproval : Bool) : Bool :=
  looperDecision p blocks cap awaitingApproval == .allow_final && p.hasPendingWork

/-- **GAP 1a**: A plan whose step `.failed` is NOT done (`hasPendingWork = true`),
    yet `routingChoose` counts 0 pending/active steps -> `.all_done` -> `.allow_final`,
    so the turn closes as `TurnOutcome.completed`! -/
def failedStepPlan : Plan :=
  { planId := 1, reqHash := 42, phase := .executing,
    steps := [{ id := 1, deps := [], status := .failed }] }

theorem gap1a_failed_step_allows_final :
    failedStepPlan.hasPendingWork = true ∧
    routingChoose failedStepPlan = .all_done ∧
    looperDecision failedStepPlan 0 2 false = .allow_final ∧
    looperViolatesHonesty failedStepPlan 0 2 false = true :=
  ⟨by decide, by decide, by decide, by decide⟩

/-- **GAP 1b**: A plan with a `.completed` step whose required verification
    failed (`verif = .required, verifStatus = .failed`) has `isFullyDone = false`,
    yet `routingChoose` returns `.all_done` -> `looperDecision = .allow_final`! -/
def unverifiedCompletedPlan : Plan :=
  { planId := 2, reqHash := 42, phase := .executing,
    steps := [{ id := 1, deps := [], status := .completed, verif := .required, verifStatus := .failed }] }

theorem gap1b_unverified_completed_allows_final :
    unverifiedCompletedPlan.isFullyDone = false ∧
    unverifiedCompletedPlan.hasPendingWork = true ∧
    routingChoose unverifiedCompletedPlan = .all_done ∧
    looperDecision unverifiedCompletedPlan 0 2 false = .allow_final ∧
    looperViolatesHonesty unverifiedCompletedPlan 0 2 false = true :=
  ⟨by decide, by decide, by decide, by decide, by decide⟩

/-- **Exhaustive finite scan for Gap 1** across all 1-step plans
    (`StepStatus × VerifSpec × VerifStatus`, 5 × 2 × 3 = 30 plans) and all
    2-step plans with dep `[]` or `[1]` (30 × 30 × 2 = 1800 plans). -/
def allStatuses : List StepStatus := [.pending, .active, .completed, .failed, .skipped]
def allVerifSpecs : List VerifSpec := [.none, .required]
def allVerifStatuses : List VerifStatus := [.skipped, .passed, .failed]

def allSteps1 : List PlanStep :=
  allStatuses.flatMap fun st =>
  allVerifSpecs.flatMap fun vs =>
  allVerifStatuses.map fun v =>
    { id := 1, deps := [], status := st, verif := vs, verifStatus := v }

def allOneStepPlans : List Plan :=
  allSteps1.map fun s => { planId := 1, reqHash := 1, phase := .executing, steps := [s] }

def gap1OneStepViolations : List Plan :=
  allOneStepPlans.filter fun p => looperViolatesHonesty p 0 2 false

#eval ("gap1_1step_total", allOneStepPlans.length, "violations", gap1OneStepViolations.length)

theorem gap1_exhaustive_1step_has_violations : gap1OneStepViolations.length = 8 := by decide

/-- Fixed `routingChoose` + `looperDecision`:
    1. User-rejected plan (`.rejected` committed by `/plan reject`) allows final.
    2. `routingChooseFixed` only returns `.all_done` when `p.isFullyDone` holds;
       otherwise returns `.none_ready` (blocked by failed/unverified/cyclic steps). -/
def routingChooseFixed (p : Plan) : RoutingResult :=
  if p.isFullyDone then .all_done
  else match p.findReadyStepIndex with
    | some idx =>
        match p.steps[idx]? with
        | some s => .active_step idx s.id
        | none => .none_ready 0
    | none =>
        let unfinished := (p.steps.filter fun s =>
          (s.status != .completed && s.status != .skipped) ||
          (s.verif == .required && s.status == .completed && s.verifStatus != .passed)).length
        .none_ready unfinished

def looperDecisionFixed (p : Plan) (blocks cap : Nat) (awaitingApproval : Bool) : LooperDecision :=
  if p.steps.isEmpty || !p.hasPendingWork || p.phase == .rejected then .allow_final
  else if awaitingApproval then .park_awaiting_approval
  else if blocks >= cap then .stall
  else match routingChooseFixed p with
    | .active_step idx sid => .reinject (some idx) (some sid)
    | .none_ready pend => .none_ready pend
    | .all_done => .allow_final

/-- Universal proof (for ALL plans of ANY length, not just finite cases):
    `looperDecisionFixed` NEVER returns `.allow_final` while an active
    (non-rejected) plan has pending/unverified work. -/
theorem fixed_looper_honest :
    ∀ (p : Plan) (blocks cap : Nat) (awaiting : Bool),
      p.phase ≠ .rejected →
      looperDecisionFixed p blocks cap awaiting = .allow_final →
      p.hasPendingWork = false := by
  intro p blocks cap awaiting hnotrej hdec
  unfold looperDecisionFixed at hdec
  have hrej : (p.phase == .rejected) = false := by
    cases h : p.phase <;> simp_all
  by_cases hempty : p.steps.isEmpty = true
  · simp [Plan.hasPendingWork, hempty]
  · by_cases hpend : p.hasPendingWork = true
    · have hfd : p.isFullyDone = false := by
        unfold Plan.hasPendingWork at hpend
        cases h1 : p.steps.isEmpty <;> cases h2 : p.isFullyDone <;> simp_all
      simp only [hempty, hpend, hrej, Bool.not_true, Bool.or_false,
                 Bool.false_eq_true, ↓reduceIte] at hdec
      by_cases haw : awaiting = true
      · simp [haw] at hdec
      · simp only [haw, Bool.false_eq_true, ↓reduceIte] at hdec
        by_cases hcap : blocks >= cap
        · simp [hcap] at hdec
        · simp only [hcap, ↓reduceIte] at hdec
          unfold routingChooseFixed at hdec
          simp only [hfd, Bool.false_eq_true, ↓reduceIte] at hdec
          cases hr : p.findReadyStepIndex with
          | none => simp [hr] at hdec
          | some idx =>
              cases hs : p.steps[idx]? <;> simp [hr, hs] at hdec
    · cases hp : p.hasPendingWork <;> simp_all

theorem gap1_exhaustive_1step_fixed_zero :
    (allOneStepPlans.filter fun p =>
      looperDecisionFixed p 0 2 false == .allow_final && p.hasPendingWork).length = 0 := by decide

/-! ## Section 2: `settleOnTurnEnd` leaks `.complete` plan across REPL turns
    (`src/core/plan/integration.zig:314, 334, 553-645` & `execution.zig:210-218`) -/

inductive TurnOutcome where
  | completed | stalled | failed | cancelled
  deriving DecidableEq, Repr

def terminalPhaseForOutcome : TurnOutcome → PlanPhase
  | .completed => .incomplete
  | .stalled => .stalled
  | .failed => .failed
  | .cancelled => .cancelled

/-- Persisted store record (append-only `metadata.jsonl` + CAS blob). -/
structure StoreEntry where
  plan : Plan
  ageExpired : Bool := false
  deriving DecidableEq, Repr

/-- PlanState across turns (`integration.zig`). -/
structure PlanState where
  currentPlan : Option Plan := none
  currentStepIdx : Nat := 0
  planActive : Bool := false
  finalAnswerBlocks : Nat := 0
  driftScoreTenths : Nat := 0
  reqHash : Nat := 0
  store : List StoreEntry := []  -- newest at head
  deriving DecidableEq, Repr

def storeRestore (store : List StoreEntry) (reqHash : Nat) : Option Plan :=
  match store.find? fun e => e.plan.reqHash == reqHash with
  | some e => some e.plan
  | none => none

def storeRestoreRunning (store : List StoreEntry) (reqHash : Nat) : Option Plan :=
  match store.find? fun e => e.plan.reqHash == reqHash with
  | none => none
  | some e =>
      if isTerminalPhase e.plan.phase || e.ageExpired then none
      else some { e.plan with phase := match e.plan.phase with | .incomplete | .stalled => .executing | ph => ph }

def storeSave (store : List StoreEntry) (p : Plan) : List StoreEntry :=
  { plan := p, ageExpired := false } :: store

def clearPlan (ps : PlanState) : PlanState :=
  { ps with
    currentPlan := none
    currentStepIdx := 0
    planActive := false
    finalAnswerBlocks := 0
    driftScoreTenths := 0 }

/-- `integration.zig:153-174` — note: does NOT persist to `store` and does NOT
    reset `finalAnswerBlocks`. -/
def setStructuredPlan (ps : PlanState) (p : Plan) : PlanState :=
  let adopted : Plan := {
    p with
    phase := match p.phase with | .proposed | .approved => .executing | ph => ph
    reqHash := if ps.reqHash != 0 then ps.reqHash else p.reqHash
  }
  { ps with
    currentPlan := some adopted
    currentStepIdx := 0
    planActive := true
    driftScoreTenths := 0 }

/-- `integration.zig:585-600` — ignores ANY emitted plan when `currentPlan ≠ none`. -/
def tryDetectPlanInResponse (ps : PlanState) (emitted : Plan) : PlanState :=
  match ps.currentPlan with
  | none => if !emitted.steps.isEmpty then setStructuredPlan ps emitted else ps
  | some _ => ps

/-- `integration.zig:553-560` + `610-635` — start of a new REPL turn. -/
def startNewTurn (ps : PlanState) (newReqHash : Nat) : PlanState :=
  -- resetTurn()
  let ps1 := match ps.currentPlan with
    | none => clearPlan ps
    | some _ => ps
  -- tryRestoreFromStore()
  let ps2 := { ps1 with reqHash := newReqHash }
  match ps2.currentPlan with
  | some _ => ps2
  | none =>
      match storeRestoreRunning ps2.store newReqHash with
      | some restored => setStructuredPlan ps2 restored
      | none => ps2

/-- `integration.zig:298-343` — exact transcription of `settleOnTurnEnd`.
    BUG: lines 314 and 334 return early WITHOUT calling `clearPlan`! -/
def settleOnTurnEnd (ps : PlanState) (outcome : TurnOutcome) : PlanState :=
  match storeRestore ps.store ps.reqHash with
  | some cp =>
      if cp.phase == .complete && cp.isFullyDone then
        ps  -- <-- integration.zig:314 early return without clearPlan()!
      else
        let target := if cp.isFullyDone then .complete else terminalPhaseForOutcome outcome
        let cp' := { cp with phase := target }
        clearPlan { ps with store := storeSave ps.store cp' }
  | none =>
      match ps.currentPlan with
      | none => ps
      | some p =>
          if p.phase == .complete && p.isFullyDone then
            ps  -- <-- integration.zig:334 early return without clearPlan()!
          else
            let target := if p.isFullyDone then .complete else terminalPhaseForOutcome outcome
            let p' := { p with phase := target }
            clearPlan { ps with store := storeSave ps.store p' }

def getToolHint (ps : PlanState) : Option RawHint :=
  match ps.currentPlan with
  | none => none
  | some p =>
      match p.steps[ps.currentStepIdx]? with
      | some s => some s.toolHint
      | none => none

def completedTurn1Plan : Plan :=
  { planId := 101, reqHash := 1001, phase := .complete,
    steps := [{ id := 1, deps := [], status := .completed, toolHint := .canon .bash }] }

def turn2NewPlan : Plan :=
  { planId := 202, reqHash := 2002, phase := .proposed,
    steps := [{ id := 1, deps := [], status := .pending, toolHint := .canon .file_edit }] }

/-- **GAP 2**: After Turn 1 completes (as in `execution.zig:214` which commits
    `phase = .complete` and leaves clearing to `settleOnTurnEnd`), `settleOnTurnEnd`
    returns early without `clearPlan()`. On Turn 2 (different prompt `2002`):
    1. `currentPlan` STILL holds Turn 1's completed plan (`planId = 101`),
    2. `tryDetectPlanInResponse` SILENTLY DROPS Turn 2's new plan (`planId = 202`),
    3. `getToolHint` STILL leaks Turn 1's `.bash` hint into Turn 2's tool filter! -/
theorem gap2_completed_plan_leaks_to_next_turn :
    let psAfterT1Exec : PlanState := {
      currentPlan := some completedTurn1Plan
      currentStepIdx := 0
      planActive := true
      reqHash := 1001
      store := storeSave [] completedTurn1Plan
    }
    let psSettled := settleOnTurnEnd psAfterT1Exec .completed
    let psTurn2 := startNewTurn psSettled 2002
    let psTurn2AfterEmit := tryDetectPlanInResponse psTurn2 turn2NewPlan
    psSettled.currentPlan = some completedTurn1Plan ∧
    psTurn2.currentPlan = some completedTurn1Plan ∧
    psTurn2AfterEmit.currentPlan = some completedTurn1Plan ∧
    getToolHint psTurn2 = some (.canon .bash) :=
  ⟨by decide, by decide, by decide, by decide⟩

/-- Fixed `settleOnTurnEndFixed`: ALWAYS calls `clearPlan` on turn end, even
    when the committed plan is already `.complete`. -/
def settleOnTurnEndFixed (ps : PlanState) (outcome : TurnOutcome) : PlanState :=
  match ps.currentPlan with
  | none => clearPlan ps
  | some p =>
      if p.phase == .complete && p.isFullyDone then
        clearPlan ps
      else
        let target := if p.isFullyDone then .complete else terminalPhaseForOutcome outcome
        let p' := { p with phase := target }
        clearPlan { ps with store := storeSave ps.store p' }

theorem fixed_settle_always_clears :
    ∀ (ps : PlanState) (o : TurnOutcome),
      (settleOnTurnEndFixed ps o).currentPlan = none ∧
      (settleOnTurnEndFixed ps o).planActive = false := by
  intro ps o
  unfold settleOnTurnEndFixed
  cases hp : ps.currentPlan with
  | none => simp [clearPlan]
  | some p =>
      by_cases hc : (p.phase == .complete && p.isFullyDone) = true
      · simp [hc, clearPlan]
      · simp [hc, clearPlan]

/-! ## Section 3: Store-vs-Memory Split-Brain in `decideEndTurn`
    (`src/core/plan/integration.zig:153-174, 376-425`) -/

def isAwaitingApproval (ps : PlanState) : Bool :=
  match ps.currentPlan with
  | none => false
  | some p => p.phase == .proposed && p.hasPendingWork

/-- `integration.zig:394-418` — loads `storeRestore` FIRST (no TTL, no `planId`
    check) and combines it with `isAwaitingApproval` from `ps.currentPlan`. -/
def decideEndTurn (ps : PlanState) (cap : Nat := 2) : LooperDecision × PlanState :=
  match storeRestore ps.store ps.reqHash with
  | some cp =>
      let d := looperDecision cp ps.finalAnswerBlocks cap (isAwaitingApproval ps)
      let blocks' := match d with | .reinject _ _ => ps.finalAnswerBlocks + 1 | _ => ps.finalAnswerBlocks
      (d, { ps with finalAnswerBlocks := blocks' })
  | none =>
      match ps.currentPlan with
      | some p =>
          let d := looperDecision p ps.finalAnswerBlocks cap (isAwaitingApproval ps)
          let blocks' := match d with | .reinject _ _ => ps.finalAnswerBlocks + 1 | _ => ps.finalAnswerBlocks
          (d, { ps with finalAnswerBlocks := blocks' })
      | none => (.allow_final, ps)

def freshUnfinishedPlanSameHash : Plan :=
  { planId := 999, reqHash := 1001, phase := .proposed,
    steps := [
      { id := 1, deps := [], status := .pending, toolHint := .canon .file_edit },
      { id := 2, deps := [1], status := .pending, toolHint := .canon .bash }
    ] }

/-- **GAP 3**: Same prompt (`reqHash = 1001`) ran earlier and finished
    (`completedTurn1Plan` is in `store`). On a new turn with the same prompt:
    `startNewTurn` sees `.complete` in store -> does not restore -> `currentPlan = none`.
    Model emits a fresh 2-step plan (`freshUnfinishedPlanSameHash`) and tries to
    end the turn without running any non-exploratory tool (so `setStructuredPlan`
    did NOT persist the new plan to `store`).
    `decideEndTurn` loads OLD `completedTurn1Plan` from `store` and returns
    **`.allow_final`** while the live plan has **0/2 steps done**! -/
theorem gap3_stale_store_shadows_fresh_plan :
    let psStart := startNewTurn { store := storeSave [] completedTurn1Plan } 1001
    let psFresh := tryDetectPlanInResponse psStart freshUnfinishedPlanSameHash
    (psFresh.currentPlan.map Plan.hasPendingWork) = some true ∧
    (decideEndTurn psFresh).1 = .allow_final :=
  ⟨by decide, by decide⟩

/-- Fixed `setStructuredPlanFixed` + `decideEndTurnFixed`:
    1. `setStructuredPlanFixed` persists immediately AND resets `finalAnswerBlocks = 0`.
    2. `decideEndTurnFixed` only trusts a store snapshot when its `planId` matches
       `currentPlan.planId` (eliminating cross-plan shadowing). -/
def setStructuredPlanFixed (ps : PlanState) (p : Plan) : PlanState :=
  let adopted : Plan := {
    p with
    phase := match p.phase with | .proposed | .approved => .executing | ph => ph
    reqHash := if ps.reqHash != 0 then ps.reqHash else p.reqHash
  }
  { ps with
    currentPlan := some adopted
    currentStepIdx := 0
    planActive := true
    finalAnswerBlocks := 0
    driftScoreTenths := 0
    store := storeSave ps.store adopted }

def decideEndTurnFixed (ps : PlanState) (cap : Nat := 2) : LooperDecision × PlanState :=
  match ps.currentPlan with
  | none => (.allow_final, ps)
  | some live =>
      let truth := match storeRestore ps.store ps.reqHash with
        | some cp => if cp.planId == live.planId then cp else live
        | none => live
      let d := looperDecisionFixed truth ps.finalAnswerBlocks cap false
      let blocks' := match d with | .reinject _ _ => ps.finalAnswerBlocks + 1 | _ => ps.finalAnswerBlocks
      (d, { ps with finalAnswerBlocks := blocks' })

theorem gap3_closed_fresh_plan_never_shadowed :
    ∀ (oldStore : List StoreEntry) (fresh : Plan),
      fresh.steps.isEmpty = false →
      fresh.hasPendingWork = true →
      fresh.phase ≠ .rejected →
      let psFresh := setStructuredPlanFixed { reqHash := fresh.reqHash, store := oldStore } fresh
      (decideEndTurnFixed psFresh).1 ≠ .allow_final := by
  intro oldStore fresh hne hpend hrej
  dsimp only [setStructuredPlanFixed, decideEndTurnFixed, storeSave, storeRestore]
  have hneq : ((if fresh.reqHash != 0 then fresh.reqHash else fresh.reqHash) == fresh.reqHash) = true := by
    cases h : (fresh.reqHash != 0) <;> simp
  simp only [List.find?, hneq, beq_self_eq_true, ↓reduceIte]
  intro hall
  have adoptedPending :
      ({ fresh with
          phase := match fresh.phase with | .proposed | .approved => .executing | ph => ph,
          reqHash := if fresh.reqHash != 0 then fresh.reqHash else fresh.reqHash } : Plan).hasPendingWork = true := by
    simpa [Plan.hasPendingWork, Plan.isFullyDone, Plan.isComplete, Plan.verificationSatisfied] using hpend
  have adoptedNotRej :
      ({ fresh with
          phase := match fresh.phase with | .proposed | .approved => .executing | ph => ph,
          reqHash := if fresh.reqHash != 0 then fresh.reqHash else fresh.reqHash } : Plan).phase ≠ .rejected := by
    cases hp : fresh.phase <;> simp_all
  have hfalse := fixed_looper_honest _ 0 2 false adoptedNotRej hall
  rw [adoptedPending] at hfalse
  cases hfalse

/-! ## Section 4: Replan Dead-End & `final_answer_blocks` Trap
    (Session `journal_24794.jsonl` acts 54 -> 86 -> 117 -> 118 -> 120) -/

/-- Simplified transition system capturing Turn 0 of session 24794:
    - Step 1 has `tool_hint = file_edit` and a declared verification.
    - `verifPasses` models whether the declared shell command can pass
      (false for `zig build test-unit` on broken baseline, true after replan
       to `zig build test-unit-only`). -/
structure RunState where
  ps : PlanState
  verifPasses : Bool
  deriving DecidableEq, Repr

/-- Tool execution (`execution.zig:149-208`):
    - Mismatched tool -> `driftScoreTenths += 8` (never decays).
    - Matching tool -> runs verification; commits iff `verifPasses = true`. -/
def execTool (st : RunState) (tool : CanonTool) : RunState :=
  match st.ps.currentPlan with
  | none => st
  | some p =>
      if p.phase == .rejected then st
      else match p.steps[st.ps.currentStepIdx]? with
        | none => st
        | some s =>
            if !rawHintMatchesCanon s.toolHint tool then
              -- Drift accumulates monotonically (`execution.zig:151`)
              { st with ps := { st.ps with driftScoreTenths := st.ps.driftScoreTenths + 8 } }
            else
              -- Matched tool -> run verification (`middleware.zig:218-234`)
              if s.verif == .required && !st.verifPasses then
                let s' := { s with status := .active, verifStatus := .failed }
                let p' := { p with steps := p.steps.set st.ps.currentStepIdx s' }
                { st with ps := { st.ps with currentPlan := some p', store := storeSave st.ps.store p' } }
              else
                let s' := { s with status := .completed, verifStatus := if s.verif == .required then .passed else .skipped }
                let p' := { p with steps := p.steps.set st.ps.currentStepIdx s' }
                let p'' := if p'.isFullyDone then { p' with phase := .complete } else p'
                { st with ps := { st.ps with currentPlan := some p'', store := storeSave st.ps.store p'' } }

/-- Model emits an updated plan (`REPLAN`) with a passing verification command
    (exactly what happened at Act 118 in `journal_24794.jsonl`). -/
def emitReplanCurrent (st : RunState) (newPlan : Plan) (newVerifPasses : Bool) : RunState :=
  let ps' := tryDetectPlanInResponse st.ps newPlan
  -- Because `tryDetectPlanInResponse` is a no-op when `currentPlan ≠ none`,
  -- `verifPasses` stays bound to the old plan's broken command!
  if ps'.currentPlan == st.ps.currentPlan then st
  else { ps := ps', verifPasses := newVerifPasses }

def act54BrokenPlan : Plan :=
  { planId := 1797005081067, reqHash := 106217, phase := .executing,
    steps := [{ id := 1, deps := [], status := .active, toolHint := .canon .file_edit,
                verif := .required, verifStatus := .failed }] }

def act118Replan : Plan :=
  { planId := 1797009650000, reqHash := 106217, phase := .proposed,
    steps := [{ id := 1, deps := [], status := .pending, toolHint := .canon .file_edit,
                verif := .required, verifStatus := .skipped }] }

/-- **GAP 4a (Session 24794 exact replay)**:
    Act 86 reinjects (`blocks: 0 -> 1`), Act 117 reinjects (`blocks: 1 -> 2`),
    Act 118 emits a valid REPLAN with passing verification -> IGNORED ->
    Act 119 runs `bash` -> `driftScoreTenths` still climbs (`+8`) ->
    Act 120 hits `decideEndTurn` -> **`.stall`**! -/
theorem gap4a_session24794_replan_ignored_and_stalls :
    let ps0 : PlanState := {
      currentPlan := some act54BrokenPlan
      currentStepIdx := 0
      planActive := true
      finalAnswerBlocks := 0
      driftScoreTenths := 16
      reqHash := 106217
      store := storeSave [] act54BrokenPlan
    }
    let (d86, ps86) := decideEndTurn ps0 2
    let (d117, ps117) := decideEndTurn ps86 2
    let st118 := emitReplanCurrent { ps := ps117, verifPasses := false } act118Replan true
    let st119 := execTool st118 .bash
    let (d120, _) := decideEndTurn st119.ps 2
    d86 = .reinject (some 0) (some 1) ∧
    d117 = .reinject (some 0) (some 1) ∧
    st118.ps.currentPlan = some act54BrokenPlan ∧
    st119.ps.driftScoreTenths = 24 ∧
    d120 = .stall :=
  ⟨by decide, by decide, by decide, by decide, by decide⟩

/-- **GAP 4b**: Even if `setStructuredPlan` WERE called at Act 118 (when
    `finalAnswerBlocks = 2`), current `setStructuredPlan` forgets to reset
    `finalAnswerBlocks`, so `decideEndTurn` STILL stalls immediately! -/
theorem gap4b_setStructuredPlan_retains_spent_budget :
    let psSpent : PlanState := {
      currentPlan := some act54BrokenPlan
      finalAnswerBlocks := 2
      reqHash := 106217
    }
    let psReplaced := setStructuredPlan psSpent act118Replan
    psReplaced.finalAnswerBlocks = 2 ∧
    (decideEndTurn psReplaced 2).1 = .stall :=
  ⟨by decide, by decide⟩

/-- Fixed `tryDetectPlanInResponseFixed`: accepts explicit structured JSON
    replan when `currentPlan ≠ none`, replaces & persists via
    `setStructuredPlanFixed` (resetting `driftScoreTenths = 0` and
    `finalAnswerBlocks = 0`), enabling recovery to `.allow_final`! -/
def tryDetectPlanInResponseFixed (ps : PlanState) (emitted : Plan) (isExplicitJsonPlan : Bool) : PlanState :=
  if emitted.steps.isEmpty then ps
  else match ps.currentPlan with
    | none => setStructuredPlanFixed ps emitted
    | some _ => if isExplicitJsonPlan then setStructuredPlanFixed ps emitted else ps

theorem fixed_replan_converges_to_allow_final :
    let ps0 : PlanState := {
      currentPlan := some act54BrokenPlan
      currentStepIdx := 0
      planActive := true
      finalAnswerBlocks := 2  -- budget was already exhausted!
      driftScoreTenths := 272 -- drift was 27.20!
      reqHash := 106217
      store := storeSave [] act54BrokenPlan
    }
    let psReplan := tryDetectPlanInResponseFixed ps0 act118Replan true
    let stExec := execTool { ps := psReplan, verifPasses := true } .file_edit
    let (dFinal, _) := decideEndTurnFixed stExec.ps 2
    psReplan.finalAnswerBlocks = 0 ∧
    psReplan.driftScoreTenths = 0 ∧
    dFinal = .allow_final :=
  ⟨by decide, by decide, by decide⟩

/-! ## Section 5: `proposalFromTool` deadlocks on `tool_hint = none` and unnormalized aliases
    (`src/core/plan/middleware.zig:131-144`, `src/tooling/registry.zig:1117-1157`) -/

def proposalFromTool (p : Plan) (tool : CanonTool) : Option Nat :=
  match routingChoose p with
  | .active_step idx _ =>
      match p.steps[idx]? with
      | none => none
      | some s => if rawHintMatchesCanon s.toolHint tool then some idx else none
  | _ => none

/-- **GAP 5a**: When `tool_hint` is omitted (`RawHint.none`, permitted by both
    `plan_wire_format_spec` and `parser.zig`), NO canonical tool call can ever
    produce a completion candidate — the step is permanently stuck until `.stall`. -/
theorem gap5a_null_hint_never_proposes :
    ∀ (t : CanonTool),
      let p : Plan := { planId := 1, reqHash := 1, phase := .executing,
                        steps := [{ id := 1, deps := [], status := .pending, toolHint := .none }] }
      proposalFromTool p t = none := by
  intro t
  cases t <;> decide

/-- **GAP 5b**: When `tool_hint` uses an alias (`"edit"`, `"sh"`, `"read"`),
    `registry.filterDefinitionsForPlan` normalizes it so the model calls
    `file_edit`/`bash`/`file_read`, yet `proposalFromTool` uses raw `std.mem.eql`
    and rejects EVERY canonical tool! -/
theorem gap5b_alias_hint_never_proposes :
    ∀ (h : RawHint) (t : CanonTool),
      (h = .alias_edit ∨ h = .alias_sh ∨ h = .alias_read) →
      let p : Plan := { planId := 1, reqHash := 1, phase := .executing,
                        steps := [{ id := 1, deps := [], status := .pending, toolHint := h }] }
      proposalFromTool p t = none := by
  intro h t hh
  rcases hh with rfl | rfl | rfl <;> cases t <;> decide

/-- Fixed `proposalFromToolFixed`: normalizes `tool_hint` AND allows any
    non-exploratory tool to propose completion when `tool_hint = none`. -/
def proposalFromToolFixed (p : Plan) (tool : CanonTool) : Option Nat :=
  match routingChooseFixed p with
  | .active_step idx _ =>
      match p.steps[idx]? with
      | none => none
      | some s =>
          match normalizeHint s.toolHint with
          | none => some idx  -- unhinted step: non-exploratory tool proposes candidate
          | some expected => if expected == tool then some idx else none
  | _ => none

theorem fixed_proposal_matches_normalized_and_null :
    ∀ (h : RawHint),
      ∃ (t : CanonTool),
        let p : Plan := { planId := 1, reqHash := 1, phase := .executing,
                          steps := [{ id := 1, deps := [], status := .pending, toolHint := h }] }
        proposalFromToolFixed p t = some 0 := by
  intro h
  cases h with
  | none => exact ⟨.file_edit, by decide⟩
  | canon c => exact ⟨c, by cases c <;> decide⟩
  | alias_edit => exact ⟨.file_edit, by decide⟩
  | alias_sh => exact ⟨.bash, by decide⟩
  | alias_read => exact ⟨.file_read, by decide⟩

/-! ## Section 6: User-rejected plan (`/plan reject`) deadlocks
    (`src/core/plan/integration.zig:242-248`, `execution.zig:134`, `middleware.zig:171-192`) -/

def rejectedPlan : Plan :=
  { planId := 5, reqHash := 55, phase := .rejected,
    steps := [{ id := 1, deps := [], status := .pending, toolHint := .canon .file_edit }] }

/-- **GAP 6**: After `/plan reject`, `trackPlanToolExecution` ignores all tool
    calls (`phase == .rejected`), yet `looperDecision` still blocks final answers
    with `.reinject` × 2 -> `.stall`. -/
theorem gap6_rejected_plan_deadlocks :
    ∀ (t : CanonTool),
      let st0 : RunState := {
        ps := { currentPlan := some rejectedPlan, reqHash := 55, store := storeSave [] rejectedPlan },
        verifPasses := true
      }
      let st1 := execTool st0 t
      st1 = st0 ∧
      (decideEndTurn st0.ps 2).1 = .reinject (some 0) (some 1) ∧
      (decideEndTurn { st0.ps with finalAnswerBlocks := 2 } 2).1 = .stall := by
  intro t
  cases t <;> exact ⟨by decide, by decide, by decide⟩

theorem fixed_rejected_plan_allows_final :
    looperDecisionFixed rejectedPlan 0 2 false = .allow_final := by decide

/-! ## Section 7: `maybeDispatchPlanStep` single-step subagent infinite re-dispatch
    (`src/core/agent/subagent.zig:156-244` & `middleware.zig:255-265`) -/

/-- Exact transcription of `middleware.syncDerived` (`middleware.zig:255-265`):
    only clamps `currentStepIdx`, NEVER advances to the next ready step. -/
def syncDerivedIdx (p : Plan) (curIdx : Nat) : Nat :=
  if curIdx >= p.steps.length then
    if p.steps.isEmpty then 0 else p.steps.length - 1
  else curIdx

/-- Exact transcription of `subagent.maybeDispatchPlanStep` (`subagent.zig:156-244`)
    for a single subagent step: commits `steps[currentStepIdx]` (idempotent if
    already done) and NEVER calls `activateReadyStep`. -/
def dispatchSubagentStepCurrent (ps : PlanState) : Option Nat × PlanState :=
  match ps.currentPlan with
  | none => (none, ps)
  | some p =>
      match p.steps[ps.currentStepIdx]? with
      | none => (none, ps)
      | some s =>
          if !s.subagentMode then (none, ps)
          else
            let s' := { s with status := .completed }
            let p' := { p with steps := p.steps.set ps.currentStepIdx s' }
            let idx' := syncDerivedIdx p' ps.currentStepIdx
            (some ps.currentStepIdx, { ps with currentPlan := some p', currentStepIdx := idx' })

def twoStepSubagentPlan : Plan :=
  { planId := 7, reqHash := 77, phase := .executing,
    steps := [
      { id := 1, deps := [], status := .active, subagentMode := true },
      { id := 2, deps := [1], status := .pending, subagentMode := true }
    ] }

/-- **GAP 7**: On a 2-step subagent plan, Act 1 dispatches & completes step 0,
    leaving `currentStepIdx = 0`. Act 2 dispatches the ALREADY-COMPLETED step 0
    again, and step 1 remains `.pending` forever! -/
theorem gap7_subagent_single_step_redispatches_step0 :
    let ps0 : PlanState := { currentPlan := some twoStepSubagentPlan, currentStepIdx := 0 }
    let (d1, ps1) := dispatchSubagentStepCurrent ps0
    let (d2, ps2) := dispatchSubagentStepCurrent ps1
    d1 = some 0 ∧
    d2 = some 0 ∧
    ps2.currentStepIdx = 0 ∧
    (ps2.currentPlan.bind fun p => p.steps[1]?.map PlanStep.status) = some .pending :=
  ⟨by decide, by decide, by decide, by decide⟩

/-- Fixed `dispatchSubagentStepFixed`: routes via `findReadyStepIndex` and
    calls `activateReadyStep` after commit, advancing cleanly from 0 -> 1 -> done. -/
def dispatchSubagentStepFixed (ps : PlanState) : Option Nat × PlanState :=
  match ps.currentPlan with
  | none => (none, ps)
  | some p =>
      match p.findReadyStepIndex with
      | none => (none, ps)
      | some idx =>
          match p.steps[idx]? with
          | none => (none, ps)
          | some s =>
              if !s.subagentMode then (none, ps)
              else
                let s' := { s with status := .completed }
                let p' := { p with steps := p.steps.set idx s' }
                let nextIdx := p'.findReadyStepIndex.getD (syncDerivedIdx p' idx)
                (some idx, { ps with currentPlan := some p', currentStepIdx := nextIdx })

theorem fixed_subagent_advances_and_completes :
    let ps0 : PlanState := { currentPlan := some twoStepSubagentPlan, currentStepIdx := 0 }
    let (d1, ps1) := dispatchSubagentStepFixed ps0
    let (d2, ps2) := dispatchSubagentStepFixed ps1
    let (d3, _) := dispatchSubagentStepFixed ps2
    d1 = some 0 ∧
    d2 = some 1 ∧
    d3 = none ∧
    (ps2.currentPlan.map Plan.isFullyDone) = some true :=
  ⟨by decide, by decide, by decide, by decide⟩

/-! ## Section 8: `Plan.fromJson` corrupts high-bit `u64` `request_hash` (`>= 2^63`)
    (`src/core/plan/types.zig:780-783` + Zig 0.16.0 `std/json/dynamic.zig:39-44`) -/

/-- `std.json.Value.parseFromNumberSlice` returns `.number_string` on `i64`
    overflow (`h >= 2^63`), and `Plan.fromJson` only matches `.integer` (`else => 0`). -/
def i64MaxPlusOne : Nat := 9223372036854775808  -- 2^63

def fromJsonReqHashBuggy (h : Nat) : Nat :=
  if h < i64MaxPlusOne then h else 0

def fromJsonReqHashFixed (h : Nat) : Nat := h

/-- Store `restore` as implemented: `metadata.jsonl` matches `u64` `reqHash`,
    then `Plan.fromJson` reconstructs `plan.reqHash` via `fromJsonReqHashBuggy`. -/
def storeRestoreWithJsonBug (store : List StoreEntry) (reqHash : Nat) : Option Plan :=
  match store.find? fun e => e.plan.reqHash == reqHash with
  | none => none
  | some e => some { e.plan with reqHash := fromJsonReqHashBuggy e.plan.reqHash }

/-- **GAP 8**: For ANY prompt whose FNV-1a 64-bit hash has MSB = 1 (50% of all
    prompts, e.g. `10001062555894061941` from real `metadata.jsonl`):
    `settleOnTurnEnd` loads `cp` via `fromJson` (gets `cp.reqHash = 0`), then
    commits `.failed` under key `0` instead of `H`.
    On the next turn, `storeRestoreRunning` for `H` misses the `.failed` record
    and resurrects the old `.executing` plan! -/
theorem gap8_high_bit_hash_resurrects_failed_plan :
    ∀ (h : Nat), h ≥ i64MaxPlusOne →
      let execPlan : Plan := {
        planId := 10, reqHash := h, phase := .executing,
        steps := [{ id := 1, deps := [], status := .active }]
      }
      let store0 := storeSave [] execPlan
      -- settleOnTurnEnd(.failed) loads via Plan.fromJson (reqHash becomes 0!) and saves
      let settledStore := match storeRestoreWithJsonBug store0 h with
        | some cp => storeSave store0 { cp with phase := .failed }
        | none => store0
      -- Next turn queries restoreRunning(h): terminal `.failed` was saved under 0,
      -- so `.executing` under `h` is resurrected!
      (storeRestoreRunning settledStore h).map Plan.phase = some .executing := by
  intro h hh
  have hlt : ¬ (h < i64MaxPlusOne) := Nat.not_lt.mpr hh
  have hne : (0 == h) = false := by
    have hpos : 0 < h := Nat.lt_of_lt_of_le (by decide : 0 < i64MaxPlusOne) hh
    simp [Nat.ne_of_lt hpos]
  simp [storeSave, storeRestoreWithJsonBug, fromJsonReqHashBuggy, hlt,
        storeRestoreRunning, List.find?, hne, isTerminalPhase]

theorem fixed_hash_roundtrip_never_resurrects_failed_plan :
    ∀ (h : Nat),
      let execPlan : Plan := {
        planId := 10, reqHash := h, phase := .executing,
        steps := [{ id := 1, deps := [], status := .active }]
      }
      let store0 := storeSave [] execPlan
      let settledStore := match storeRestore store0 h with
        | some cp => storeSave store0 { cp with phase := .failed }
        | none => store0
      storeRestoreRunning settledStore h = none := by
  intro h
  simp [storeSave, storeRestore, storeRestoreRunning, isTerminalPhase]

/-! ## Section 9: `runActRetryLoop` truncates `park_awaiting_approval` directive
    (`src/core/agent/step.zig:933-940` + `src/core/agent/turn.zig:905-908`) -/

inductive MsgKind where | userPrompt | assistantPlan | awaitingApprovalDirective
  deriving DecidableEq, Repr

/-- `step.zig:1530-1538` + `933-940` + `turn.zig:905-908`:
    1. Checkpoint history length at act start (`base`).
    2. Assistant response added (`assistantPlan`).
    3. `handleEndTurnStop` `.park_awaiting_approval` appends `awaitingApprovalDirective`
       and returns `.stall`.
    4. `runActRetryLoop` sees `.stall` and calls `history.truncate(checkpoint)`! -/
def parkHistoryBuggy (base : List MsgKind) : List MsgKind :=
  let checkpoint := base.length
  let afterAssistant := base ++ [.assistantPlan]
  let afterDirective := afterAssistant ++ [.awaitingApprovalDirective]
  -- turn.zig:906: self.history.truncate(self.act_history_checkpoint)
  afterDirective.take checkpoint

/-- **GAP 9**: The `Awaiting Approval` directive written by `step.zig:935` is
    unconditionally erased by `turn.zig:906` before the turn exits! -/
theorem gap9_park_directive_erased_by_retry_truncate :
    ∀ (base : List MsgKind),
      parkHistoryBuggy base = base ∧
      (parkHistoryBuggy [.userPrompt]).contains .awaitingApprovalDirective = false := by
  intro base
  constructor
  · simp [parkHistoryBuggy, List.append_assoc]
  · decide

/-! ## Section 10: Ghost Store Resurrection & Un-Cancelling on `current_plan = none`
    (`src/core/plan/integration.zig:308-320, 394-410, 610-635` & `store.zig:124-200`) -/

/-- **GAP 10a (Ghost Store Haunting)**:
    A previous turn with prompt `H` was cancelled by the user (Ctrl+C -> `.cancelled`),
    rejected (`.rejected`), or stalled > 30 minutes ago (`ageExpired = true`).
    On a new turn with the same prompt `H`:
    1. `startNewTurn` calls `storeRestoreRunning` -> correctly returns `none`
       (because `.cancelled` is terminal and expired plans exceed the 30m TTL).
       So `currentPlan = none` (pure chat / no active plan).
    2. Model delivers a normal final answer -> `decideEndTurn` calls `storeRestore`
       (which checks NEITHER `currentPlan ≠ none`, NOR `isTerminalPhase`, NOR TTL!)
       -> loads the ghost plan and **blocks & stalls** the turn (`reinject` × 2 -> `stall`)! -/
def cancelledGhostPlan : Plan :=
  { planId := 303, reqHash := 3003, phase := .cancelled,
    steps := [{ id := 1, deps := [], status := .active }] }

def expiredStalledGhostPlan : Plan :=
  { planId := 304, reqHash := 3004, phase := .stalled,
    steps := [{ id := 1, deps := [], status := .active }] }

theorem gap10a_cancelled_ghost_blocks_and_uncancels_on_noplan_turn :
    let psTurn2 := startNewTurn { store := [{ plan := cancelledGhostPlan, ageExpired := false }] } 3003
    let (d1, ps1) := decideEndTurn psTurn2 2
    let (d2, ps2) := decideEndTurn ps1 2
    let (d3, ps3) := decideEndTurn ps2 2
    let psSettled := settleOnTurnEnd ps3 .stalled
    -- Turn 2 had NO active plan (`currentPlan = none`):
    psTurn2.currentPlan = none ∧
    -- Yet `decideEndTurn` resurrected the `.cancelled` plan and stalled the turn:
    d1 = .reinject (some 0) (some 1) ∧
    d2 = .reinject (some 0) (some 1) ∧
    d3 = .stall ∧
    -- AND `settleOnTurnEnd(.stalled)` overwrote `.cancelled` -> `.stalled`,
    -- UN-CANCELLING it so Turn 3's `storeRestoreRunning` now revives it as `.executing`!
    (storeRestoreRunning psSettled.store 3003).map Plan.phase = some .executing :=
  ⟨by decide, by decide, by decide, by decide, by decide⟩

theorem gap10b_expired_ttl_ghost_stalls_noplan_turn :
    let psTurn2 := startNewTurn { store := [{ plan := expiredStalledGhostPlan, ageExpired := true }] } 3004
    let (d1, _) := decideEndTurn psTurn2 2
    psTurn2.currentPlan = none ∧
    d1 = .reinject (some 0) (some 1) :=
  ⟨by decide, by decide⟩

/-- **Exhaustive Store × Live Split-Brain Scan** across all combinations of:
    - `hasLive ∈ {false, true}`, `livePending ∈ {false, true}`
    - `hasStore ∈ {false, true}`, `storeSameId ∈ {false, true}`,
      `storePhase ∈ allPhases`, `storePending ∈ {false, true}`, `storeExpired ∈ {false, true}`
    Counts every state where `decideEndTurn` disagrees with the true live state:
      * Ghost block: `hasLive = false`, yet `decideEndTurn ≠ .allow_final`
      * False allow: `hasLive = true ∧ livePending = true`, yet `decideEndTurn = .allow_final` -/
structure SplitCase where
  hasLive : Bool
  livePending : Bool
  hasStore : Bool
  storeSameId : Bool
  storePhase : PlanPhase
  storePending : Bool
  storeExpired : Bool
  deriving DecidableEq, Repr

def allPhases : List PlanPhase :=
  [.proposed, .approved, .executing, .complete, .rejected, .incomplete, .stalled, .failed, .cancelled]

def allSplitCases : List SplitCase :=
  [false, true].flatMap fun hl =>
  [false, true].flatMap fun lp =>
  [false, true].flatMap fun hs =>
  [false, true].flatMap fun same =>
  allPhases.flatMap fun sp =>
  [false, true].flatMap fun spend =>
  [false, true].map fun exp =>
    ⟨hl, lp, hs, same, sp, spend, exp⟩

def splitCaseToState (c : SplitCase) : PlanState :=
  let livePlan : Option Plan :=
    if !c.hasLive then none
    else some {
      planId := 200, reqHash := 500, phase := .executing,
      steps := [{ id := 1, deps := [], status := if c.livePending then .pending else .completed }]
    }
  let storeEntries : List StoreEntry :=
    if !c.hasStore then []
    else [{
      plan := {
        planId := if c.storeSameId then 200 else 100,
        reqHash := 500,
        phase := c.storePhase,
        steps := [{ id := 1, deps := [], status := if c.storePending then .pending else .completed }]
      },
      ageExpired := c.storeExpired
    }]
  { currentPlan := livePlan, reqHash := 500, store := storeEntries }

def splitCaseViolatesCurrent (c : SplitCase) : Bool :=
  let ps := splitCaseToState c
  let d := (decideEndTurn ps 2).1
  -- Case A: no live plan, yet store ghost blocks final answer
  (!c.hasLive && d != .allow_final) ||
  -- Case B: live plan has pending work (and isn't shadowed by a same-id finished commit), yet store causes false allow_final
  (c.hasLive && c.livePending && !c.storeSameId && d == .allow_final)

def splitCaseViolatesFixed (c : SplitCase) : Bool :=
  let ps := splitCaseToState c
  let d := (decideEndTurnFixed ps 2).1
  (!c.hasLive && d != .allow_final) ||
  (c.hasLive && c.livePending && !c.storeSameId && d == .allow_final)

def currentSplitViolations : List SplitCase := allSplitCases.filter splitCaseViolatesCurrent
def fixedSplitViolations : List SplitCase := allSplitCases.filter splitCaseViolatesFixed

#eval ("split_brain_total_cases", allSplitCases.length,
       "current_violations", currentSplitViolations.length,
       "fixed_violations", fixedSplitViolations.length)

set_option maxRecDepth 4096 in
theorem split_brain_scan_current_violations : currentSplitViolations.length = 90 := by decide

theorem split_brain_fixed_universal : ∀ (c : SplitCase), splitCaseViolatesFixed c = false := by
  intro ⟨hl, lp, hs, same, sp, spend, exp⟩
  cases hl <;> cases lp <;> cases hs <;> cases same <;> cases sp <;> cases spend <;> cases exp <;> decide

set_option maxRecDepth 4096 in
theorem split_brain_scan_fixed_zero : fixedSplitViolations.length = 0 := by decide

/-- **Exhaustive 2-step DAG scan for Gap 1**:
    All pairs `(s1, s2)` across `{pending, active, completed, failed, skipped}` ×
    `verif ∈ {none, required}` × `verifStatus ∈ {skipped, passed, failed}` with
    step 2 depending on `[]` or `[1]` (25 × 2 = 50 status/dep shapes × verif). -/
def compactSteps : List PlanStep :=
  allStatuses.flatMap fun st =>
  [(.none, .skipped), (.required, .passed), (.required, .failed)].map fun (vs, v) =>
    { id := 1, deps := [], status := st, verif := vs, verifStatus := v }

def allTwoStepPlans : List Plan :=
  compactSteps.flatMap fun s1 =>
  compactSteps.flatMap fun s2 =>
  [[], [1]].map fun deps2 =>
    { planId := 1, reqHash := 1, phase := .executing,
      steps := [s1, { s2 with id := 2, deps := deps2 }] }

def gap1TwoStepViolationsCurrent : List Plan :=
  allTwoStepPlans.filter fun p => looperViolatesHonesty p 0 2 false

def gap1TwoStepViolationsFixed : List Plan :=
  allTwoStepPlans.filter fun p =>
    looperDecisionFixed p 0 2 false == .allow_final && p.hasPendingWork

#eval ("gap1_2step_total", allTwoStepPlans.length,
       "current_violations", gap1TwoStepViolationsCurrent.length,
       "fixed_violations", gap1TwoStepViolationsFixed.length)

theorem gap1_exhaustive_2step_current_violations : gap1TwoStepViolationsCurrent.length = 112 := by decide
theorem gap1_exhaustive_2step_fixed_zero : gap1TwoStepViolationsFixed.length = 0 := by decide

/-! ## Axiom audit (all theorems must rely only on standard core Lean axioms, no `sorryAx`) -/

#print axioms gap1a_failed_step_allows_final
#print axioms gap1b_unverified_completed_allows_final
#print axioms gap1_exhaustive_1step_has_violations
#print axioms fixed_looper_honest
#print axioms gap1_exhaustive_1step_fixed_zero
#print axioms gap1_exhaustive_2step_current_violations
#print axioms gap1_exhaustive_2step_fixed_zero
#print axioms gap2_completed_plan_leaks_to_next_turn
#print axioms fixed_settle_always_clears
#print axioms gap3_stale_store_shadows_fresh_plan
#print axioms gap3_closed_fresh_plan_never_shadowed
#print axioms gap4a_session24794_replan_ignored_and_stalls
#print axioms gap4b_setStructuredPlan_retains_spent_budget
#print axioms fixed_replan_converges_to_allow_final
#print axioms gap5a_null_hint_never_proposes
#print axioms gap5b_alias_hint_never_proposes
#print axioms fixed_proposal_matches_normalized_and_null
#print axioms gap6_rejected_plan_deadlocks
#print axioms fixed_rejected_plan_allows_final
#print axioms gap7_subagent_single_step_redispatches_step0
#print axioms fixed_subagent_advances_and_completes
#print axioms gap8_high_bit_hash_resurrects_failed_plan
#print axioms fixed_hash_roundtrip_never_resurrects_failed_plan
#print axioms gap9_park_directive_erased_by_retry_truncate
#print axioms gap10a_cancelled_ghost_blocks_and_uncancels_on_noplan_turn
#print axioms gap10b_expired_ttl_ghost_stalls_noplan_turn
#print axioms split_brain_scan_current_violations
#print axioms split_brain_fixed_universal
#print axioms split_brain_scan_fixed_zero
