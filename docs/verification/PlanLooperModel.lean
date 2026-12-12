/-
  Formal Design Verification of mini's Plan Middleware Pipeline & End-Turn Looper
  (`src/core/plan/{types,parser,middleware,integration,store}.zig`,
   `src/core/agent/{execution,step,subagent,turn}.zig`).

  Methodology (zero hardcoded bug witnesses, zero `sorry`, zero `Lean.ofReduceBool`):
    1. Define ONE unified multi-turn state machine (`SystemState`, `Action`, `step`)
       faithfully capturing the real lifecycle: turn start & store restore,
       untrusted LLM plan/replan admission, tool execution + verification + commit,
       subagent dispatch, user reject/cancel, end-turn looper gate, turn-end settle,
       TTL expiry, and transient PlanStore I/O save faults (`saveOk = false`).
    2. Define general architectural invariants independent of any specific bug:
         - Honest Completion & Untrusted-Input Isolation (Safety)
         - Store–Live Coherence under I/O Save Faults (Refinement)
         - Multi-Turn Isolation & Terminal Store Monotonicity (Safety)
         - Bounded Replan & End-Turn Reinjection Termination (Liveness)
         - Admitted DAG Acyclicity & Unique Step IDs (Well-Formedness)
         - Progress / Convergence for Valid DAGs (Liveness)
    3. Part I (Automated Discovery): Run a bounded BFS model checker (`#eval`)
       on the SAME unified transition system under three policies:
         - `Policy.pr105`      (pre-fix baseline on `origin/main`)
         - `Policy.pr106Draft` (first draft before unified model checking)
         - `Policy.verified`   (hardened design)
       BFS automatically prints shortest counterexample traces for `pr105` and
       `pr106Draft` and confirms 0 violations on `verified`.
    4. Part II (Universal Inductive Proofs): Define `Reachable` over UNBOUNDED
       traces with ARBITRARY untrusted `RawPlan` inputs, ARBITRARY `reqHash : Nat`,
       and ARBITRARY `saveOk : Bool`, and prove all architectural invariants for
       `Policy.verified` by structural induction on `Reachable`.

  Run:
    lean docs/verification/PlanLooperModel.lean
-/

import Std.Data.HashSet

namespace PlanLooperModel

/-! ## 1. Core Domain Types -/

inductive StepStatus where
  | pending | active | completed | failed | skipped
  deriving DecidableEq, Repr

inductive PlanPhase where
  | proposed | approved | executing | complete | rejected
  | incomplete | stalled | failed | cancelled
  deriving DecidableEq, Repr

def isTerminalPhase : PlanPhase → Bool
  | .complete | .rejected | .failed | .cancelled => true
  | _ => false

inductive VerifStatus where
  | skipped | passed | failed
  deriving DecidableEq, Repr

inductive Tool where
  | file_edit | bash | file_read
  deriving DecidableEq, Repr

inductive ToolHint where
  | none
  | canon (t : Tool)
  | alias_edit
  deriving DecidableEq, Repr

def normalizeHint : ToolHint → Option Tool
  | .none => Option.none
  | .canon t => some t
  | .alias_edit => some .file_edit

inductive TurnOutcome where
  | completed | stalled | failed | cancelled
  deriving DecidableEq, Repr

inductive RoutingResult where
  | active_step (idx : Nat) (stepId : Nat)
  | none_ready (pending : Nat)
  | all_done
  deriving DecidableEq, Repr

inductive LooperDecision where
  | allow_final
  | reinject (stepId : Option Nat)
  | none_ready (pending : Nat)
  | stall
  deriving DecidableEq, Repr

/-- A single step inside a plan. `committedByHarness` is a specification ghost
    field (never inspected by the transition logic) recording whether
    `CommitMiddleware` actually committed this step's terminal status. -/
structure Step where
  id : Nat
  deps : List Nat
  status : StepStatus
  hint : ToolHint
  hasVerif : Bool
  verifStatus : VerifStatus
  committedByHarness : Bool := false
  deriving DecidableEq, Repr

structure Plan where
  id : Nat
  revision : Nat
  reqHash : Nat
  phase : PlanPhase
  steps : List Step
  deriving DecidableEq, Repr

/-- Arbitrary untrusted plan payload emitted by the LLM.
    Universal proofs quantify over ALL possible values of `RawPlan`. -/
structure RawStep where
  id : Nat
  deps : List Nat
  status : StepStatus
  hint : ToolHint
  hasVerif : Bool
  verifStatus : VerifStatus
  deriving DecidableEq, Repr

structure RawPlan where
  phase : PlanPhase
  steps : List RawStep
  deriving DecidableEq, Repr

structure StoreRecord where
  plan : Plan
  isComplete : Bool
  ageExpired : Bool := false
  deriving DecidableEq, Repr

/-! ## 2. Pure Plan & DAG Predicates -/

def allDepsSatisfied (steps : List Step) (s : Step) : Bool :=
  s.deps.all fun depId =>
    steps.all fun other =>
      if other.id == depId then
        other.status == .completed || other.status == .skipped
      else true

def findReadyIdxAux (all : List Step) : List Step → Nat → Option Nat
  | [], _ => none
  | s :: rest, i =>
    if (s.status == .pending || s.status == .active) && allDepsSatisfied all s then
      some i
    else
      findReadyIdxAux all rest (i + 1)

def Plan.findReadyStepIndex (p : Plan) : Option Nat :=
  findReadyIdxAux p.steps p.steps 0

def Plan.isComplete (p : Plan) : Bool :=
  !p.steps.isEmpty && p.steps.all (fun s => s.status == .completed || s.status == .skipped)

/-- Legacy `verificationSatisfied` (only checked `status == .completed`, letting
    `status == .skipped` with `hasVerif = true` slip through). -/
def Plan.verificationSatisfiedLegacy (p : Plan) : Bool :=
  p.steps.all fun s =>
    !(s.hasVerif && s.status == .completed && s.verifStatus != .passed)

/-- Hardened `verificationSatisfied`: any step with a declared verification
    cannot be counted done (neither `.completed` nor `.skipped`) without `.passed`. -/
def Plan.verificationSatisfiedStrict (p : Plan) : Bool :=
  p.steps.all fun s =>
    !(s.hasVerif && (s.status == .completed || s.status == .skipped) && s.verifStatus != .passed)

def Plan.isFullyDoneWith : Bool → Plan → Bool
  | false, p => p.isComplete && p.verificationSatisfiedLegacy
  | true,  p => p.isComplete && p.verificationSatisfiedStrict

def Plan.hasPendingWorkWith (strict : Bool) (p : Plan) : Bool :=
  !p.steps.isEmpty && !p.isFullyDoneWith strict

/-- Unique step IDs check (prevents duplicate-ID shadowing in DAG & routing). -/
def uniqueStepIds (ids : List Nat) : Bool :=
  match ids with
  | [] => true
  | x :: xs => !xs.contains x && uniqueStepIds xs

/-- Fuel-bounded reachability along dependency edges (exact cycle detection
    for finite step lists of length `n` with fuel `n + 1`). -/
def depReaches (steps : List Step) (target : Nat) : Nat → Nat → Bool
  | 0, _ => false
  | fuel + 1, cur =>
    match steps.find? (fun s => s.id == cur) with
    | none => false
    | some st =>
      st.deps.any fun d => d == target || depReaches steps target fuel d

/-- A step list is a valid DAG iff it is non-empty, has unique step IDs,
    and no step can reach itself along dependency edges (acyclic, no self-loops). -/
def validPlanDAG (steps : List Step) : Bool :=
  !steps.isEmpty &&
  uniqueStepIds (steps.map (·.id)) &&
  steps.all (fun s => !depReaches steps s.id steps.length s.id)

/-! ## 3. Policy Parameterization (PR #105 vs PR #106 Draft vs Verified Design) -/

/-- Selects which version of the design runs inside the SAME unified state machine.
    Used ONLY for automated BFS comparison; Part II proves invariants universally
    for `Policy.verified`. -/
inductive Policy where
  | pr105       -- `origin/main` baseline after PR #105
  | pr106Draft  -- PR #106 before unified model checking
  | verified    -- Hardened design with all model-checked fixes
  deriving DecidableEq, Repr

def Policy.isStrict : Policy → Bool
  | .verified => true
  | _ => false

def blockCap : Nat := 2
def maxReplans : Nat := 3

def routingChoose (pol : Policy) (p : Plan) : RoutingResult :=
  match pol with
  | .pr105 =>
    match p.findReadyStepIndex with
    | some idx =>
      match p.steps[idx]? with
      | some s => .active_step idx s.id
      | none => .none_ready 0
    | none =>
      let pending := (p.steps.filter fun s => s.status == .pending || s.status == .active).length
      if pending > 0 then .none_ready pending else .all_done
  | .pr106Draft =>
    if p.isFullyDoneWith false then .all_done
    else match p.findReadyStepIndex with
    | some idx =>
      match p.steps[idx]? with
      | some s => .active_step idx s.id
      | none => .none_ready 0
    | none =>
      let pending := (p.steps.filter fun s => s.status == .pending || s.status == .active).length
      let failedOrUnv := (p.steps.filter fun s =>
        s.status == .failed || (s.hasVerif && s.status == .completed && s.verifStatus != .passed)).length
      .none_ready (if pending > 0 then pending else failedOrUnv)
  | .verified =>
    if p.isFullyDoneWith true then .all_done
    else match p.findReadyStepIndex with
    | some idx =>
      match p.steps[idx]? with
      | some s => .active_step idx s.id
      | none => .none_ready 0
    | none =>
      let pending := (p.steps.filter fun s => s.status == .pending || s.status == .active).length
      let failedOrUnv := (p.steps.filter fun s =>
        s.status == .failed || (s.hasVerif && (s.status == .completed || s.status == .skipped) && s.verifStatus != .passed)).length
      .none_ready (if pending > 0 then pending else failedOrUnv)

def proposalFromTool (pol : Policy) (p : Plan) (route : RoutingResult) (t : Tool) : Option Nat :=
  match route with
  | .active_step idx _ =>
    match p.steps[idx]? with
    | none => none
    | some s =>
      match pol with
      | .pr105 =>
        -- Raw string equality on non-null hint only (`none` and aliases never match).
        match s.hint with
        | .canon expected => if expected == t then some idx else none
        | _ => none
      | .pr106Draft | .verified =>
        match normalizeHint s.hint with
        | none => some idx
        | some expected => if expected == t then some idx else none
  | _ => none

def adoptPlan (pol : Policy) (p : Plan) : Plan :=
  match p.phase with
  | .proposed | .approved =>
    { p with
      phase := .executing
      revision := match pol with | .verified => p.revision + 1 | _ => p.revision }
  | _ => p

def enforceCompleteInvariant (pol : Policy) (p : Plan) : Plan :=
  let strict := pol == .verified
  let done := p.isFullyDoneWith strict
  if p.phase == .complete && !done then { p with phase := .executing }
  else if done && !p.steps.isEmpty then { p with phase := .complete }
  else p

def terminalPhaseForOutcome : TurnOutcome → PlanPhase
  | .completed => .incomplete
  | .stalled => .stalled
  | .failed => .failed
  | .cancelled => .cancelled

def looperDecision (pol : Policy) (p : Plan) (blocks : Nat) : LooperDecision :=
  let strict := pol == .verified
  if p.steps.isEmpty || !p.hasPendingWorkWith strict then .allow_final
  else if blocks >= blockCap then .stall
  else match routingChoose pol p with
  | .active_step _ sid => .reinject (some sid)
  | .none_ready n => .none_ready n
  | .all_done => .allow_final

def storeSave (strict : Bool) (store : List StoreRecord) (p : Plan) : Bool → List StoreRecord
  | false => store
  | true =>
    { plan := p
      isComplete := p.phase == .complete && p.isFullyDoneWith strict
      ageExpired := false } :: store

def storeRestore (store : List StoreRecord) (reqHash : Nat) : Option Plan :=
  match store.find? (fun r => r.plan.reqHash == reqHash) with
  | some r => some r.plan
  | none => none

def storeRestoreRunning (pol : Policy) (store : List StoreRecord) (reqHash : Nat) : Option Plan :=
  match store.find? (fun r => r.plan.reqHash == reqHash) with
  | none => none
  | some r =>
    if r.isComplete || isTerminalPhase r.plan.phase || r.ageExpired then none
    else
      let p := r.plan
      let p' := match p.phase with
        | .incomplete | .stalled =>
          { p with
            phase := .executing
            revision := match pol with | .verified => p.revision + 1 | _ => p.revision }
        | _ => p
      some p'

/-! ## 4. Unified Multi-Turn System State & Transitions -/

structure SystemState where
  inTurn : Bool := false
  reqHash : Nat := 1
  nextPlanId : Nat := 1
  live : Option Plan := none
  store : List StoreRecord := []
  blocks : Nat := 0
  hadPlanInTurn : Bool := false
  replanCount : Nat := 0
  totalReinjects : Nat := 0
  lastDecision : Option LooperDecision := none
  deriving DecidableEq, Repr

inductive Action where
  | startTurn (reqHash : Nat)
  | llmEmitPlan (raw : RawPlan) (saveOk : Bool)
  | llmCallTool (tool : Tool) (verifPasses : Bool) (saveOk : Bool)
  | dispatchSubagent (verifPasses : Bool) (saveOk : Bool)
  | stepMarkedFailed (saveOk : Bool)
  | userReject (saveOk : Bool)
  | llmFinalAnswer (saveOk : Bool)
  | userCancelTurn (saveOk : Bool)
  | expireStore
  deriving DecidableEq, Repr

def updateStepAt (steps : List Step) (idx : Nat) (f : Step → Step) : List Step :=
  steps.mapIdx fun i s => if i == idx then f s else s

def buildPlanFromRaw (pol : Policy) (raw : RawPlan) (id reqHash : Nat) : Option Plan :=
  if raw.steps.isEmpty then none
  else match pol with
  | .pr105 | .pr106Draft =>
    -- Untrusted parser: preserves LLM-supplied step.status and does not check DAG.
    let steps := raw.steps.map fun rs =>
      { id := rs.id, deps := rs.deps, status := rs.status, hint := rs.hint,
        hasVerif := rs.hasVerif, verifStatus := rs.verifStatus, committedByHarness := false }
    let p0 : Plan := { id, revision := 1, reqHash, phase := raw.phase, steps }
    let p1 := if isTerminalPhase p0.phase && p0.hasPendingWorkWith false then { p0 with phase := .proposed } else p0
    some p1
  | .verified =>
    -- Admission boundary: sanitize ALL untrusted LLM status/phase claims and validate DAG.
    let steps := raw.steps.map fun rs =>
      { id := rs.id, deps := rs.deps, status := .pending, hint := rs.hint,
        hasVerif := rs.hasVerif, verifStatus := .skipped, committedByHarness := false }
    if !validPlanDAG steps then none
    else some { id, revision := 1, reqHash, phase := .proposed, steps }

def resolveTruth (pol : Policy) (store : List StoreRecord) (reqHash : Nat) (live : Plan) : Plan :=
  match pol with
  | .pr105 =>
    match storeRestore store reqHash with
    | some cp => enforceCompleteInvariant pol cp
    | none => enforceCompleteInvariant pol live
  | .pr106Draft =>
    match storeRestore store reqHash with
    | some cp => if cp.id == live.id then enforceCompleteInvariant pol cp else enforceCompleteInvariant pol live
    | none => enforceCompleteInvariant pol live
  | .verified =>
    match storeRestore store reqHash with
    | some cp =>
      if cp.id == live.id && cp.revision >= live.revision then enforceCompleteInvariant pol cp
      else enforceCompleteInvariant pol live
    | none => enforceCompleteInvariant pol live

def setStructuredPlan (pol : Policy) (s : SystemState) (p : Plan) (isRestored : Bool) (saveOk : Bool) : SystemState :=
  let newId := if isRestored then p.id else max p.id s.nextPlanId
  let nextId := max s.nextPlanId (newId + 1)
  let baseRev := match pol with
    | .verified => if isRestored then p.revision + 1 else 1
    | _ => p.revision
  let p0 := { p with id := newId, revision := baseRev, reqHash := s.reqHash }
  let p1 := adoptPlan pol p0
  let store' := match pol with
    | .pr105 => s.store -- PR #105 did not persist in setStructuredPlan
    | .pr106Draft => storeSave false s.store p1 saveOk
    | .verified => storeSave true s.store p1 saveOk
  let blocks' := match pol with
    | .pr105 => s.blocks -- PR #105 did not reset final_answer_blocks
    | .pr106Draft | .verified => 0
  { s with
    live := some p1
    nextPlanId := nextId
    blocks := blocks'
    hadPlanInTurn := true
    store := store'
  }

def settleOnTurnEnd (pol : Policy) (s : SystemState) (outcome : TurnOutcome) (saveOk : Bool) : SystemState :=
  let strict := pol == .verified
  match pol with
  | .pr105 =>
    -- PR #105 checked store even when live == none, and returned early without clearing on .complete.
    match storeRestore s.store s.reqHash with
    | some cp =>
      let cp1 := enforceCompleteInvariant pol cp
      if cp1.phase == .complete && cp1.isFullyDoneWith false then
        { s with inTurn := false } -- Bug: leaked live plan!
      else
        let target := if cp1.isFullyDoneWith false then PlanPhase.complete else terminalPhaseForOutcome outcome
        let settled := enforceCompleteInvariant pol { cp1 with phase := target }
        { s with inTurn := false, live := none, blocks := 0, store := storeSave false s.store settled saveOk }
    | none =>
      match s.live with
      | none => { s with inTurn := false, live := none, blocks := 0 }
      | some live =>
        if live.phase == .complete && live.isFullyDoneWith false then
          { s with inTurn := false } -- Bug: leaked live plan!
        else
          let target := if live.isFullyDoneWith false then PlanPhase.complete else terminalPhaseForOutcome outcome
          let settled := enforceCompleteInvariant pol { live with phase := target }
          { s with inTurn := false, live := none, blocks := 0, store := storeSave false s.store settled saveOk }
  | .pr106Draft | .verified =>
    match s.live with
    | none =>
      { s with inTurn := false, live := none, blocks := 0, hadPlanInTurn := false, replanCount := 0, totalReinjects := 0 }
    | some live =>
      let truth := resolveTruth pol s.store s.reqHash live
      let store' :=
        if truth.phase == .complete && truth.isFullyDoneWith strict then s.store
        else
          let target := if truth.isFullyDoneWith strict then PlanPhase.complete else terminalPhaseForOutcome outcome
          let nextRev := if strict then truth.revision + 1 else truth.revision
          let settled := enforceCompleteInvariant pol { truth with phase := target, revision := nextRev }
          storeSave strict s.store settled saveOk
      { s with
        inTurn := false
        live := none
        blocks := 0
        hadPlanInTurn := false
        replanCount := 0
        totalReinjects := 0
        store := store'
      }

/-- Single unified transition function for the entire Plan Middleware & Looper architecture. -/
def step (pol : Policy) (s : SystemState) (a : Action) : Option SystemState :=
  match a with
  | .startTurn h =>
    if s.inTurn then none
    else
      -- Note: PR #105 resetTurn skipped clearPlan when live != none!
      let s0 : SystemState := {
        s with
        inTurn := true
        reqHash := h
        blocks := 0
        hadPlanInTurn := false
        replanCount := 0
        totalReinjects := 0
        lastDecision := none
      }
      if s0.live.isSome then some s0
      else match storeRestoreRunning pol s0.store h with
      | some restored => some (setStructuredPlan pol s0 restored true true)
      | none => some s0

  | .expireStore =>
    if s.inTurn then none
    else some { s with store := s.store.map fun r => { r with ageExpired := true } }

  | .llmEmitPlan raw saveOk =>
    if !s.inTurn then none
    else match pol with
    | .pr105 =>
      match s.live with
      | none =>
        match buildPlanFromRaw pol raw s.nextPlanId s.reqHash with
        | none => some { s with lastDecision := none }
        | some parsed => some { (setStructuredPlan pol s parsed false saveOk) with lastDecision := none }
      | some _ => some { s with lastDecision := none }
    | .pr106Draft =>
      match buildPlanFromRaw pol raw s.nextPlanId s.reqHash with
      | none => some { s with lastDecision := none }
      | some parsed =>
        let inc := if s.live.isSome then 1 else 0
        let s' := setStructuredPlan pol s parsed false saveOk
        some { s' with replanCount := s.replanCount + inc, lastDecision := none }
    | .verified =>
      -- Verified design: first plan of a turn is free; ANY subsequent plan in the
      -- same turn (including after `/plan reject`) counts toward `maxReplans`.
      if s.hadPlanInTurn && s.replanCount >= maxReplans then
        some { s with lastDecision := none }
      else match buildPlanFromRaw pol raw s.nextPlanId s.reqHash with
      | none => some { s with lastDecision := none }
      | some parsed =>
        let inc := if s.hadPlanInTurn then 1 else 0
        let s' := setStructuredPlan pol s parsed false saveOk
        some { s' with replanCount := s.replanCount + inc, lastDecision := none }

  | .llmCallTool tool verifPasses saveOk =>
    if !s.inTurn then none
    else match s.live with
    | none => none
    | some p =>
      if p.phase == .rejected then some { s with lastDecision := none }
      else
        let p0 := adoptPlan pol p
        let route := routingChoose pol p0
        match proposalFromTool pol p0 route tool with
        | none =>
          some { s with live := some p0, store := storeSave pol.isStrict s.store p0 saveOk, lastDecision := none }
        | some idx =>
          match p0.steps[idx]? with
          | none => none
          | some st =>
            let (vStat, passed) :=
              if !st.hasVerif then (VerifStatus.skipped, true)
              else if verifPasses then (VerifStatus.passed, true)
              else (VerifStatus.failed, false)
            let revV := if pol.isStrict then p0.revision + 1 else p0.revision
            let pV := { p0 with
              revision := revV
              steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat })
            }
            let storeV := storeSave pol.isStrict s.store pV saveOk
            if !passed then
              some { s with live := some pV, store := storeV, lastDecision := none }
            else
              let revC := if pol.isStrict then pV.revision + 1 else pV.revision
              let pC := enforceCompleteInvariant pol {
                pV with
                revision := revC
                steps := updateStepAt pV.steps idx (fun x => { x with status := .completed, committedByHarness := true })
              }
              let storeC := storeSave pol.isStrict storeV pC saveOk
              some { s with live := some pC, store := storeC, lastDecision := none }

  | .dispatchSubagent verifPasses saveOk =>
    if !s.inTurn then none
    else match s.live with
    | none => none
    | some p =>
      if p.phase == .rejected then some { s with lastDecision := none }
      else
        let p0 := adoptPlan pol p
        match p0.findReadyStepIndex with
        | none => some { s with live := some p0, lastDecision := none }
        | some idx =>
          match p0.steps[idx]? with
          | none => none
          | some st =>
            let (vStat, passed) :=
              if !st.hasVerif then (VerifStatus.skipped, true)
              else if verifPasses then (VerifStatus.passed, true)
              else (VerifStatus.failed, false)
            let revV := if pol.isStrict then p0.revision + 1 else p0.revision
            let pV := { p0 with
              revision := revV
              steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat })
            }
            let storeV := storeSave pol.isStrict s.store pV saveOk
            if !passed then
              some { s with live := some pV, store := storeV, lastDecision := none }
            else
              let revC := if pol.isStrict then pV.revision + 1 else pV.revision
              let pC := enforceCompleteInvariant pol {
                pV with
                revision := revC
                steps := updateStepAt pV.steps idx (fun x => { x with status := .completed, committedByHarness := true })
              }
              let storeC := storeSave pol.isStrict storeV pC saveOk
              some { s with live := some pC, store := storeC, lastDecision := none }

  | .stepMarkedFailed saveOk =>
    if !s.inTurn then none
    else match s.live with
    | none => none
    | some p =>
      if p.phase == .rejected || p.phase == .complete then none
      else match p.findReadyStepIndex with
      | none => none
      | some idx =>
        let revF := if pol.isStrict then p.revision + 1 else p.revision
        let pF := enforceCompleteInvariant pol {
          p with
          revision := revF
          steps := updateStepAt p.steps idx (fun x => { x with status := .failed })
        }
        some { s with live := some pF, store := storeSave pol.isStrict s.store pF saveOk, lastDecision := none }

  | .userReject saveOk =>
    if !s.inTurn then none
    else match s.live with
    | none => none
    | some p =>
      if p.phase == .rejected || p.phase == .complete then none
      else
        let revR := if pol.isStrict then p.revision + 1 else p.revision
        let pR := { p with phase := .rejected, revision := revR }
        match pol with
        | .pr105 =>
          some { s with live := some pR, store := storeSave false s.store pR saveOk, lastDecision := none }
        | .pr106Draft =>
          some { s with live := none, blocks := 0, store := storeSave false s.store pR saveOk, lastDecision := none }
        | .verified =>
          some { s with live := none, store := storeSave true s.store pR saveOk, lastDecision := none }

  | .llmFinalAnswer saveOk =>
    if !s.inTurn then none
    else match s.live with
    | none =>
      match pol with
      | .pr105 =>
        match storeRestore s.store s.reqHash with
        | some cp =>
          let truth := enforceCompleteInvariant pol cp
          let d := looperDecision pol truth s.blocks
          match d with
          | .allow_final =>
            some (settleOnTurnEnd pol { s with lastDecision := some d } .completed saveOk)
          | .reinject _ =>
            some { s with blocks := s.blocks + 1, totalReinjects := s.totalReinjects + 1, lastDecision := some d }
          | .none_ready _ | .stall =>
            some (settleOnTurnEnd pol { s with lastDecision := some d } .stalled saveOk)
        | none =>
          some (settleOnTurnEnd pol { s with lastDecision := some .allow_final } .completed saveOk)
      | .pr106Draft | .verified =>
        some (settleOnTurnEnd pol { s with lastDecision := some .allow_final } .completed saveOk)
    | some live =>
      let truth := resolveTruth pol s.store s.reqHash live
      let d := looperDecision pol truth s.blocks
      match d with
      | .allow_final =>
        some (settleOnTurnEnd pol { s with lastDecision := some d } .completed saveOk)
      | .reinject _ =>
        some { s with blocks := s.blocks + 1, totalReinjects := s.totalReinjects + 1, lastDecision := some d }
      | .none_ready _ | .stall =>
        some (settleOnTurnEnd pol { s with lastDecision := some d } .stalled saveOk)

  | .userCancelTurn saveOk =>
    if !s.inTurn then none
    else some (settleOnTurnEnd pol { s with lastDecision := none } .cancelled saveOk)

/-! ## 5. General Architectural Invariants (Design-Level, Bug-Agnostic) -/

/-- Specification predicate: every finished step in `p` was genuinely committed
    by `CommitMiddleware` and passed any declared verification. -/
def stepHonest (st : Step) : Bool :=
  !((st.status == .completed || st.status == .skipped) &&
    (!st.committedByHarness || (st.hasVerif && st.verifStatus != .passed)))

def planCompletedHonestly (p : Plan) : Bool :=
  !p.steps.isEmpty && p.steps.all (fun st =>
    st.committedByHarness &&
    (st.status == .completed || st.status == .skipped) &&
    (!st.hasVerif || st.verifStatus == .passed))

/-- Inv1 (Honest Completion & Untrusted Input Isolation):
    Never return `.allow_final` for an active plan, nor persist `isComplete = true`
    in `PlanStore`, unless every step was genuinely committed by the harness and
    passed its declared verification. -/
def inv1_HonestCompletion (sBefore : SystemState) (a : Action) (sAfter : SystemState) : Bool :=
  let gateOk :=
    match a, sBefore.live, sAfter.lastDecision with
    | .llmFinalAnswer _, some p, some .allow_final => planCompletedHonestly p
    | _, _, _ => true
  let storeOk := sAfter.store.all fun r => !r.isComplete || planCompletedHonestly r.plan
  gateOk && storeOk

/-- Inv2 (Store–Live Coherence under I/O Save Faults):
    On `llmFinalAnswer`, the looper decision MUST agree with the pure decision on
    the live plan (`allow_final` when `live = none`, `looperDecision live` when
    `live = some p`), even if `store.save()` failed or prior turns wrote to `store`. -/
def inv2_StoreLiveCoherence (pol : Policy) (sBefore : SystemState) (a : Action) (sAfter : SystemState) : Bool :=
  match a, sBefore.live, sAfter.lastDecision with
  | .llmFinalAnswer _, none, some d => d == .allow_final
  | .llmFinalAnswer _, some p, some d =>
    d == looperDecision pol (enforceCompleteInvariant pol p) sBefore.blocks
  | _, _, _ => true

/-- Inv3 (Multi-Turn Isolation & Terminal Store Monotonicity):
    When no turn is active, `live = none`; and no terminal store entry for a
    `plan.id` may ever be followed by a newer non-terminal entry for that same `plan.id`. -/
def noUncancel (store : List StoreRecord) : Bool :=
  let rec go (seenNonTerminal : List Nat) : List StoreRecord → Bool
    | [] => true
    | r :: rest =>
      if isTerminalPhase r.plan.phase then
        if seenNonTerminal.contains r.plan.id then false
        else go seenNonTerminal rest
      else
        go (r.plan.id :: seenNonTerminal) rest
  go [] store

def inv3_TurnIsolation (_ : SystemState) (_ : Action) (sAfter : SystemState) : Bool :=
  (sAfter.inTurn || sAfter.live.isNone) && noUncancel sAfter.store

/-- Inv4 (Bounded Termination / Liveness):
    Within any single turn, replan count is bounded by `maxReplans` and total
    end-turn reinjections are bounded by `(maxReplans + 1) * blockCap`.

    SCOPE (mini#108): the bound is PER TURN, because `startTurn` resets
    `replanCount` to 0 and `hadPlanInTurn` to false. This invariant therefore
    says nothing about replanning across turns, restores, or restarts — a
    multi-day session could replan without limit. Session-level bounds
    (lineage counters carried inside the plan, attempt counting, progress
    monotonicity) live in `PlanState` and are regression-tested in
    `src/core/plan/integration.zig` (`mini#108`). -/
def inv4_BoundedTermination (_ : SystemState) (_ : Action) (sAfter : SystemState) : Bool :=
  sAfter.replanCount <= maxReplans &&
  sAfter.blocks <= blockCap &&
  sAfter.totalReinjects <= (sAfter.replanCount + 1) * blockCap

/-- Inv5 (Admitted Plan DAG Well-Formedness):
    Every active plan in `live` must be a valid acyclic DAG with unique step IDs. -/
def inv5_ValidDAG (_ : SystemState) (_ : Action) (sAfter : SystemState) : Bool :=
  match sAfter.live with
  | none => true
  | some p => validPlanDAG p.steps

/-! ## 6. Part I — Automated BFS Counterexample Explorer (No Hardcoded Gaps!) -/

def sampleRawPlans : List RawPlan := [
  -- Standard 1-step verified plan
  { phase := .proposed, steps := [
      { id := 1, deps := [], status := .pending, hint := .canon .file_edit, hasVerif := true, verifStatus := .skipped }
  ]},
  -- 2-step DAG with alias hint & null hint
  { phase := .proposed, steps := [
      { id := 1, deps := [], status := .pending, hint := .alias_edit, hasVerif := true, verifStatus := .skipped },
      { id := 2, deps := [1], status := .pending, hint := .none, hasVerif := false, verifStatus := .skipped }
  ]},
  -- Untrusted LLM self-certified completion
  { phase := .complete, steps := [
      { id := 1, deps := [], status := .completed, hint := .canon .file_edit, hasVerif := false, verifStatus := .skipped }
  ]},
  -- Untrusted LLM skipped verified step
  { phase := .proposed, steps := [
      { id := 1, deps := [], status := .skipped, hint := .canon .file_edit, hasVerif := true, verifStatus := .skipped }
  ]},
  -- Cyclic 2-step DAG
  { phase := .proposed, steps := [
      { id := 1, deps := [2], status := .pending, hint := .canon .file_edit, hasVerif := false, verifStatus := .skipped },
      { id := 2, deps := [1], status := .pending, hint := .canon .bash, hasVerif := false, verifStatus := .skipped }
  ]},
  -- Duplicate step IDs
  { phase := .proposed, steps := [
      { id := 1, deps := [], status := .pending, hint := .canon .file_edit, hasVerif := false, verifStatus := .skipped },
      { id := 1, deps := [1], status := .pending, hint := .canon .bash, hasVerif := false, verifStatus := .skipped }
  ]}
]

def bfsActions : List Action :=
  [ .startTurn 1, .startTurn 2 ] ++
  (sampleRawPlans.map fun rp => Action.llmEmitPlan rp true) ++
  [ .llmCallTool .file_edit true true,
    .llmCallTool .file_edit false true,
    .llmCallTool .file_edit true false, -- transient PlanStore I/O save fault
    .llmCallTool .bash true true,
    .dispatchSubagent true true,
    .stepMarkedFailed true,
    .userReject true,
    .llmFinalAnswer true,
    .userCancelTurn true,
    .expireStore ]

structure Violation where
  invariantName : String
  traceLen : Nat
  trace : List Action
  deriving Repr

def stateKey (s : SystemState) : String :=
  reprStr (s.inTurn, s.reqHash, s.live, s.store.take 2, s.blocks, s.replanCount, s.totalReinjects, s.lastDecision)

/-- Automated BFS bounded model checker over the unified transition system.
    Returns `(statesExplored, violationsDiscovered)`. -/
def bfsCheck (pol : Policy) (maxDepth maxPerLevel : Nat) : Nat × List Violation :=
  let init : SystemState := {}
  let invariants : List (String × (SystemState → Action → SystemState → Bool)) := [
    ("Inv1_HonestCompletion", inv1_HonestCompletion),
    ("Inv2_StoreLiveCoherence", inv2_StoreLiveCoherence pol),
    ("Inv3_TurnIsolation", inv3_TurnIsolation),
    ("Inv4_BoundedTermination", inv4_BoundedTermination),
    ("Inv5_ValidDAG", inv5_ValidDAG)
  ]
  Id.run do
    let mut visited : Std.HashSet String := {}
    visited := visited.insert (stateKey init)
    let mut frontier : Array (SystemState × List Action) := #[(init, [])]
    let mut found : Array Violation := #[]
    let mut explored : Nat := 1
    for _ in List.range maxDepth do
      if frontier.isEmpty then break
      let mut nextFrontier : Array (SystemState × List Action) := #[]
      for (st, tr) in frontier do
        for act in bfsActions do
          match step pol st act with
          | none => pure ()
          | some st' =>
            let tr' := tr ++ [act]
            for (name, pred) in invariants do
              if !(found.any fun v => v.invariantName == name) then
                if !pred st act st' then
                  found := found.push { invariantName := name, traceLen := tr'.length, trace := tr' }
            if nextFrontier.size < maxPerLevel then
              let k := stateKey st'
              if !visited.contains k then
                visited := visited.insert k
                explored := explored + 1
                nextFrontier := nextFrontier.push (st', tr')
      frontier := nextFrontier
    return (explored, found.toList)

#eval do
  for pol in [Policy.pr105, Policy.pr106Draft, Policy.verified] do
    let (explored, vs) := bfsCheck pol 7 500
    IO.println s!"=== BFS [{reprStr pol}] explored={explored} states, violations={vs.length} ==="
    for v in vs do
      IO.println s!"  - {v.invariantName} (counterexample len={v.traceLen})"

/-! ## 7. Part II — Universal Inductive Proofs for `Policy.verified` (Unbounded Traces) -/

/-- Inductive reachability relation for `Policy.verified` over ALL arbitrary
    `RawPlan` inputs, `reqHash : Nat`, `tool`, `verifPasses`, and `saveOk : Bool`. -/
inductive Reachable : SystemState → Prop where
  | init : Reachable {}
  | step {s s' : SystemState} {a : Action} :
      Reachable s → step .verified s a = some s' → Reachable s'

/-- Store revision ordering: newer records (smaller index) for the same `plan.id`
    never have smaller `revision` than older records (larger index). -/
def StoreRevOrdered (store : List StoreRecord) : Prop :=
  ∀ i j (hi : i < store.length) (hj : j < store.length),
    i < j → store[i].plan.id = store[j].plan.id →
    store[j].plan.revision ≤ store[i].plan.revision

/-- Store terminal monotonicity: once a `plan.id` has a terminal record in `store`,
    no newer record (smaller index) for that same `plan.id` may be non-terminal. -/
def StoreTermMonotone (store : List StoreRecord) : Prop :=
  ∀ i j (hi : i < store.length) (hj : j < store.length),
    i < j → store[i].plan.id = store[j].plan.id →
    isTerminalPhase store[j].plan.phase = true →
    isTerminalPhase store[i].plan.phase = true

/-- Combined inductive state invariant over ALL reachable states of `Policy.verified`. -/
structure VerifiedInv (s : SystemState) : Prop where
  turnIso : s.inTurn = false → s.live = none
  repBound : s.replanCount ≤ maxReplans
  blkBound : s.blocks ≤ blockCap
  reinjBound : s.totalReinjects ≤ s.replanCount * blockCap + s.blocks
  noPlan : s.hadPlanInTurn = false → s.live = none ∧ s.replanCount = 0 ∧ s.blocks = 0 ∧ s.totalReinjects = 0
  freshStore : ∀ r ∈ s.store, r.plan.id < s.nextPlanId
  freshLive : ∀ p, s.live = some p → p.id < s.nextPlanId
  dagLive : ∀ p, s.live = some p → validPlanDAG p.steps = true
  honestLive : ∀ p, s.live = some p → ∀ st ∈ p.steps, stepHonest st = true
  hashLive : ∀ p, s.live = some p → p.reqHash = s.reqHash
  compLive : ∀ p, s.live = some p → p.phase = .complete → p.isFullyDoneWith true = true
  dagStore : ∀ r ∈ s.store, validPlanDAG r.plan.steps = true
  honestStore : ∀ r ∈ s.store, ∀ st ∈ r.plan.steps, stepHonest st = true
  compStore : ∀ r ∈ s.store, r.isComplete = true → planCompletedHonestly r.plan = true
  hashStoreStore : ∀ r1 ∈ s.store, ∀ r2 ∈ s.store, r1.plan.id = r2.plan.id → r1.plan.reqHash = r2.plan.reqHash
  hashLiveStore : ∀ p, s.live = some p → ∀ r ∈ s.store, r.plan.id = p.id → r.plan.reqHash = p.reqHash
  coherence : ∀ p, s.live = some p → ∀ r ∈ s.store, r.plan.id = p.id →
      r.plan.revision ≤ p.revision ∧ (r.plan.revision = p.revision → r.plan = p)
  revOrdered : StoreRevOrdered s.store
  termMonotone : StoreTermMonotone s.store
  nonTermLiveStore : ∀ p, s.live = some p → isTerminalPhase p.phase = false →
      ∀ r ∈ s.store, r.plan.id = p.id → isTerminalPhase r.plan.phase = false
  termOnlyComplete : ∀ p, s.live = some p → isTerminalPhase p.phase = true → p.phase = .complete

/-! ### Helper theorems for the inductive proof -/

private theorem planCompletedHonestly_of_isFullyDone
    {p : Plan} (hDone : p.isFullyDoneWith true = true)
    (hHon : ∀ st ∈ p.steps, stepHonest st = true) :
    planCompletedHonestly p = true := by
  simp only [Plan.isFullyDoneWith, Plan.isComplete, Plan.verificationSatisfiedStrict,
             Bool.and_eq_true, Bool.not_eq_true', List.all_eq_true] at hDone
  rcases hDone with ⟨⟨hNonEmpty, hAllComp⟩, hAllVer⟩
  simp only [planCompletedHonestly, Bool.and_eq_true, Bool.not_eq_true', List.all_eq_true]
  refine ⟨hNonEmpty, ?_⟩
  intro st hMem
  have hc := hAllComp st hMem
  have hv := hAllVer st hMem
  have hh := hHon st hMem
  simp only [stepHonest] at hh
  cases hst : st.status <;> cases hcb : st.committedByHarness <;> cases hhv : st.hasVerif <;> cases hvs : st.verifStatus <;>
    simp_all

private theorem validPlanDAG_updateStepAt_preserves_id_deps
    (steps : List Step) (idx : Nat) (f : Step → Step)
    (hId : ∀ s, (f s).id = s.id) (hDeps : ∀ s, (f s).deps = s.deps) :
    validPlanDAG (updateStepAt steps idx f) = validPlanDAG steps := by
  have hLen : (updateStepAt steps idx f).length = steps.length := by
    simp [updateStepAt]
  have hMapId : (updateStepAt steps idx f).map (·.id) = steps.map (·.id) := by
    apply List.ext_getElem
    · simp [updateStepAt]
    · intro i h1 h2
      simp only [List.getElem_map, updateStepAt, List.getElem_mapIdx]
      split <;> simp [hId]
  have hFind : ∀ cur,
      ((updateStepAt steps idx f).find? (fun s => s.id == cur)).map (fun s => (s.id, s.deps)) =
      (steps.find? (fun s => s.id == cur)).map (fun s => (s.id, s.deps)) := by
    intro cur
    have hGen : ∀ (k : Nat) (l : List Step),
        ((l.mapIdx fun i s => if i + k == idx then f s else s).find? (fun s => s.id == cur)).map (fun s => (s.id, s.deps)) =
        (l.find? (fun s => s.id == cur)).map (fun s => (s.id, s.deps)) := by
      intro k l
      induction l generalizing k with
      | nil => simp
      | cons hd tl ih =>
        simp only [List.mapIdx_cons, List.find?_cons]
        have hEqId : (if (0 + k == idx) = true then f hd else hd).id = hd.id := by
          split <;> simp [hId]
        have hEqDeps : (if (0 + k == idx) = true then f hd else hd).deps = hd.deps := by
          split <;> simp [hDeps]
        rw [hEqId]
        cases hcond : (hd.id == cur)
        · have hShift : (List.mapIdx (fun i s => if (i + 1 + k == idx) = true then f s else s) tl) =
                        (List.mapIdx (fun i s => if (i + (k + 1) == idx) = true then f s else s) tl) := by
            congr 1; funext i s
            have hArith : i + 1 + k = i + (k + 1) := by omega
            rw [hArith]
          rw [hShift]
          exact ih (k + 1)
        · simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq]
          exact ⟨hEqId, hEqDeps⟩
    simpa [updateStepAt] using hGen 0 steps
  have hDepReaches : ∀ target fuel cur,
      depReaches (updateStepAt steps idx f) target fuel cur = depReaches steps target fuel cur := by
    intro target fuel
    induction fuel with
    | zero => intro cur; rfl
    | succ fuel' ih =>
      intro cur
      simp only [depReaches]
      have hf := hFind cur
      cases h1 : (updateStepAt steps idx f).find? (fun s => s.id == cur) <;>
      cases h2 : steps.find? (fun s => s.id == cur)
      · rfl
      · rw [h1, h2] at hf; simp at hf
      · rw [h1, h2] at hf; simp at hf
      · rw [h1, h2] at hf
        simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq] at hf
        dsimp only
        rw [hf.2]
        congr 1; funext d; rw [ih d]
  simp only [validPlanDAG, hMapId, hLen]
  have hEmpty : (updateStepAt steps idx f).isEmpty = steps.isEmpty := by
    cases steps <;> simp [updateStepAt]
  rw [hEmpty]
  congr 1
  apply Bool.eq_iff_iff.mpr
  simp only [List.all_eq_true]
  constructor
  · intro h s hMem
    rcases List.mem_iff_getElem.mp hMem with ⟨i, hi, rfl⟩
    have hi' : i < (updateStepAt steps idx f).length := by simpa [hLen] using hi
    have hRes := h _ (List.getElem_mem hi')
    have hIdAt : ((updateStepAt steps idx f)[i]'hi').id = steps[i].id := by
      simp only [updateStepAt, List.getElem_mapIdx]
      split <;> simp [hId]
    rw [hIdAt, hDepReaches] at hRes
    exact hRes
  · intro h s hMem
    rcases List.mem_iff_getElem.mp hMem with ⟨i, hi, rfl⟩
    have hi' : i < steps.length := by simpa [hLen] using hi
    have hRes := h steps[i] (List.getElem_mem hi')
    have hIdAt : ((updateStepAt steps idx f)[i]'hi).id = steps[i].id := by
      simp only [updateStepAt, List.getElem_mapIdx]
      split <;> simp [hId]
    rw [hIdAt, hDepReaches]
    exact hRes

private theorem updateStepAt_getElem_eq {steps : List Step} {idx : Nat} {f : Step → Step} {st : Step}
    (h : st ∈ updateStepAt steps idx f) :
    st ∈ steps ∨ (∃ s, steps[idx]? = some s ∧ st = f s) := by
  rcases List.mem_iff_getElem.mp h with ⟨i, hi, rfl⟩
  simp only [updateStepAt, List.getElem_mapIdx]
  have hi' : i < steps.length := by simpa [updateStepAt] using hi
  by_cases hEq : i = idx
  · subst hEq
    simp only [beq_self_eq_true, ↓reduceIte]
    exact Or.inr ⟨steps[i], by simp [hi'], rfl⟩
  · have hNe : (i == idx) = false := beq_false_of_ne hEq
    simp only [hNe, Bool.false_eq_true, ↓reduceIte]
    exact Or.inl (List.getElem_mem hi')

private theorem storeSave_mem {strict : Bool} {store : List StoreRecord} {p : Plan} {saveOk : Bool} {r : StoreRecord}
    (h : r ∈ storeSave strict store p saveOk) :
    r ∈ store ∨ (r = { plan := p, isComplete := p.phase == .complete && p.isFullyDoneWith strict, ageExpired := false }) := by
  cases saveOk
  · exact Or.inl h
  · simp only [storeSave, List.mem_cons] at h
    rcases h with rfl | h'
    · exact Or.inr rfl
    · exact Or.inl h'

private theorem storeSave_revOrdered {strict : Bool} {store : List StoreRecord} {p : Plan} {saveOk : Bool}
    (hOrd : StoreRevOrdered store)
    (hGe : ∀ r ∈ store, r.plan.id = p.id → r.plan.revision ≤ p.revision) :
    StoreRevOrdered (storeSave strict store p saveOk) := by
  cases saveOk
  · exact hOrd
  · intro i j hi hj hij hIdEq
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ j' =>
        have hj' : j' < store.length := Nat.lt_of_succ_lt_succ hj
        simp only [storeSave, List.getElem_cons_zero, List.getElem_cons_succ] at hIdEq ⊢
        exact hGe (store[j']'hj') (List.getElem_mem hj') hIdEq.symm
    | succ i' =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [storeSave, List.getElem_cons_succ] at hIdEq ⊢
        exact hOrd i' j' (Nat.lt_of_succ_lt_succ hi) (Nat.lt_of_succ_lt_succ hj) (Nat.lt_of_succ_lt_succ hij) hIdEq

private theorem storeSave_termMonotone {strict : Bool} {store : List StoreRecord} {p : Plan} {saveOk : Bool}
    (hMono : StoreTermMonotone store)
    (hSafe : isTerminalPhase p.phase = false → ∀ r ∈ store, r.plan.id = p.id → isTerminalPhase r.plan.phase = false) :
    StoreTermMonotone (storeSave strict store p saveOk) := by
  cases saveOk
  · exact hMono
  · intro i j hi hj hij hIdEq hTermJ
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ j' =>
        have hj' : j' < store.length := Nat.lt_of_succ_lt_succ hj
        simp only [storeSave, List.getElem_cons_zero, List.getElem_cons_succ] at hIdEq hTermJ ⊢
        cases hp : isTerminalPhase p.phase
        · have hNotTerm := hSafe hp (store[j']'hj') (List.getElem_mem hj') hIdEq.symm
          rw [hNotTerm] at hTermJ
          contradiction
        · rfl
    | succ i' =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [storeSave, List.getElem_cons_succ] at hIdEq hTermJ ⊢
        exact hMono i' j' (Nat.lt_of_succ_lt_succ hi) (Nat.lt_of_succ_lt_succ hj) (Nat.lt_of_succ_lt_succ hij) hIdEq hTermJ

private theorem resolveTruth_verified_eq_live
    {s : SystemState} {p : Plan}
    (hCoh : ∀ r ∈ s.store, r.plan.id = p.id → r.plan.revision ≤ p.revision ∧ (r.plan.revision = p.revision → r.plan = p)) :
    resolveTruth .verified s.store s.reqHash p = enforceCompleteInvariant .verified p := by
  simp only [resolveTruth, storeRestore]
  cases hFind : s.store.find? (fun r => r.plan.reqHash == s.reqHash) with
  | none => rfl
  | some r =>
    have hMem : r ∈ s.store := List.mem_of_find?_eq_some hFind
    by_cases hCond : (r.plan.id == p.id && decide (r.plan.revision >= p.revision)) = true
    · simp only [hCond, ↓reduceIte]
      simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hCond
      rcases hCond with ⟨hIdEq, hGe⟩
      have ⟨hLe, hEq⟩ := hCoh r hMem hIdEq
      have hRevEq : r.plan.revision = p.revision := Nat.le_antisymm hLe hGe
      rw [hEq hRevEq]
    · simp [hCond]

private theorem find?_eq_some_index {α : Type} {l : List α} {p : α → Bool} {x : α}
    (h : l.find? p = some x) :
    ∃ (k : Nat) (hk : k < l.length), l[k] = x ∧ p x = true ∧
      ∀ (j : Nat) (hj : j < k), p (l[j]'(Nat.lt_trans hj hk)) = false := by
  induction l with
  | nil => simp at h
  | cons hd tl ih =>
    simp only [List.find?_cons] at h
    cases hhd : p hd
    · simp only [hhd] at h
      rcases ih h with ⟨k, hk, hEq, hPx, hPrev⟩
      refine ⟨k + 1, Nat.succ_lt_succ hk, hEq, hPx, ?_⟩
      intro j hj
      cases j with
      | zero => exact hhd
      | succ j' => exact hPrev j' (Nat.lt_of_succ_lt_succ hj)
    · simp only [hhd, Option.some.injEq] at h
      subst h
      refine ⟨0, Nat.zero_lt_succ _, rfl, hhd, ?_⟩
      intro j hj; omega

private theorem enforceCompleteInvariant_preserves_fields (p : Plan) :
    (enforceCompleteInvariant .verified p).id = p.id ∧
    (enforceCompleteInvariant .verified p).revision = p.revision ∧
    (enforceCompleteInvariant .verified p).reqHash = p.reqHash ∧
    (enforceCompleteInvariant .verified p).steps = p.steps := by
  simp only [enforceCompleteInvariant]
  split <;> simp
  split <;> simp

private theorem enforceCompleteInvariant_complete_honest (p : Plan) :
    (enforceCompleteInvariant .verified p).phase = .complete →
    (enforceCompleteInvariant .verified p).isFullyDoneWith true = true := by
  simp only [enforceCompleteInvariant, beq_self_eq_true]
  split
  · intro h; simp at h
  · split
    · rename_i h1 h2
      intro _
      simp only [Bool.and_eq_true] at h2
      simpa [Plan.isFullyDoneWith, Plan.isComplete, Plan.verificationSatisfiedStrict] using h2.1
    · rename_i h1 h2
      intro hPh
      cases hDone : p.isFullyDoneWith true
      · simp [hPh, hDone] at h1
      · rfl

private theorem enforceCompleteInvariant_term_only_complete (p : Plan)
    (hTerm : isTerminalPhase p.phase = true → p.phase = .complete) :
    isTerminalPhase (enforceCompleteInvariant .verified p).phase = true →
    (enforceCompleteInvariant .verified p).phase = .complete := by
  simp only [enforceCompleteInvariant]
  split
  · simp [isTerminalPhase]
  · split
    · intro _; rfl
    · exact hTerm

/-- `noUncancel` follows directly from `StoreTermMonotone`. -/
theorem noUncancel_of_storeTermMonotone {store : List StoreRecord} (hMono : StoreTermMonotone store) :
    noUncancel store = true := by
  have hGo : ∀ (seen : List Nat) (rest : List StoreRecord),
      StoreTermMonotone rest →
      (∀ id ∈ seen, ∀ r ∈ rest, r.plan.id = id → isTerminalPhase r.plan.phase = false) →
      noUncancel.go seen rest = true := by
    intro seen rest
    induction rest generalizing seen with
    | nil => intros; rfl
    | cons hd tl ih =>
      intro hM hSeen
      simp only [noUncancel.go]
      cases hTermHd : isTerminalPhase hd.plan.phase
      · apply ih (hd.plan.id :: seen)
        · intro i j hi hj hij hEq hT
          exact hM (i + 1) (j + 1) (Nat.succ_lt_succ hi) (Nat.succ_lt_succ hj) (Nat.succ_lt_succ hij) hEq hT
        · intro id hIdMem r hRMem hRId
          simp only [List.mem_cons] at hIdMem
          rcases hIdMem with rfl | hOld
          · rcases List.mem_iff_getElem.mp hRMem with ⟨j, hj, rfl⟩
            cases hTr : isTerminalPhase tl[j].plan.phase
            · rfl
            · have hHdT := hM 0 (j + 1) (Nat.zero_lt_succ _) (Nat.succ_lt_succ hj) (Nat.zero_lt_succ _) hRId.symm hTr
              simp [hTermHd] at hHdT
          · exact hSeen id hOld r (List.mem_cons_of_mem hd hRMem) hRId
      · have hNotIn : seen.contains hd.plan.id = false := by
          cases hc : seen.contains hd.plan.id
          · rfl
          · have hMem : hd.plan.id ∈ seen := List.contains_iff_mem.mp hc
            have hFalse := hSeen hd.plan.id hMem hd List.mem_cons_self rfl
            rw [hFalse] at hTermHd; contradiction
        simp only [hNotIn, Bool.false_eq_true, ↓reduceIte]
        apply ih seen
        · intro i j hi hj hij hEq hT
          exact hM (i + 1) (j + 1) (Nat.succ_lt_succ hi) (Nat.succ_lt_succ hj) (Nat.succ_lt_succ hij) hEq hT
        · intro id hIdMem r hRMem hRId
          exact hSeen id hIdMem r (List.mem_cons_of_mem hd hRMem) hRId
  exact hGo [] store hMono (by intro id h; simp at h)

/-! ### Helper: `storeSave` preserves store-level invariants -/

private structure StoreInv (store : List StoreRecord) (nextId : Nat) : Prop where
  fresh : ∀ r ∈ store, r.plan.id < nextId
  dag : ∀ r ∈ store, validPlanDAG r.plan.steps = true
  honest : ∀ r ∈ store, ∀ st ∈ r.plan.steps, stepHonest st = true
  comp : ∀ r ∈ store, r.isComplete = true → planCompletedHonestly r.plan = true
  hashEq : ∀ r1 ∈ store, ∀ r2 ∈ store, r1.plan.id = r2.plan.id → r1.plan.reqHash = r2.plan.reqHash
  revOrd : StoreRevOrdered store
  termMono : StoreTermMonotone store

private theorem storeInv_save
    {store : List StoreRecord} {nextId : Nat} {p : Plan} {saveOk : Bool}
    (hS : StoreInv store nextId)
    (hFreshP : p.id < nextId)
    (hDagP : validPlanDAG p.steps = true)
    (hHonP : ∀ st ∈ p.steps, stepHonest st = true)
    (hHashPS : ∀ r ∈ store, r.plan.id = p.id → r.plan.reqHash = p.reqHash)
    (hRevGe : ∀ r ∈ store, r.plan.id = p.id → r.plan.revision ≤ p.revision)
    (hTermSafe : isTerminalPhase p.phase = false → ∀ r ∈ store, r.plan.id = p.id → isTerminalPhase r.plan.phase = false) :
    StoreInv (storeSave true store p saveOk) nextId := by
  refine {
    fresh := fun r hr => by rcases storeSave_mem hr with h | rfl; exact hS.fresh r h; exact hFreshP
    dag := fun r hr => by rcases storeSave_mem hr with h | rfl; exact hS.dag r h; exact hDagP
    honest := fun r hr st hst => by rcases storeSave_mem hr with h | rfl; exact hS.honest r h st hst; exact hHonP st hst
    comp := fun r hr hc => by
      rcases storeSave_mem hr with h | rfl
      · exact hS.comp r h hc
      · simp only [Bool.and_eq_true] at hc; exact planCompletedHonestly_of_isFullyDone hc.2 hHonP
    hashEq := fun r1 hr1 r2 hr2 hId => by
      rcases storeSave_mem hr1 with h1 | rfl <;> rcases storeSave_mem hr2 with h2 | rfl
      · exact hS.hashEq r1 h1 r2 h2 hId
      · exact hHashPS r1 h1 hId
      · exact (hHashPS r2 h2 hId.symm).symm
      · rfl
    revOrd := storeSave_revOrdered hS.revOrd hRevGe
    termMono := storeSave_termMonotone hS.termMono hTermSafe
  }

private theorem mk_verified_inv_closed {nextId : Nat} {reqHash : Nat} {store : List StoreRecord} {ld : Option LooperDecision}
    (hS : StoreInv store nextId) :
    VerifiedInv { inTurn := false, reqHash := reqHash, nextPlanId := nextId, live := none,
                  store := store, blocks := 0, hadPlanInTurn := false, replanCount := 0,
                  totalReinjects := 0, lastDecision := ld } := {
  turnIso := fun _ => rfl
  repBound := Nat.zero_le _
  blkBound := Nat.zero_le _
  reinjBound := by simp
  noPlan := fun _ => ⟨rfl, rfl, rfl, rfl⟩
  freshStore := hS.fresh
  freshLive := fun _ h => by simp at h
  dagLive := fun _ h => by simp at h
  honestLive := fun _ h => by simp at h
  hashLive := fun _ h => by simp at h
  compLive := fun _ h => by simp at h
  dagStore := hS.dag
  honestStore := hS.honest
  compStore := hS.comp
  hashStoreStore := hS.hashEq
  hashLiveStore := fun _ h => by simp at h
  coherence := fun _ h => by simp at h
  revOrdered := hS.revOrd
  termMonotone := hS.termMono
  nonTermLiveStore := fun _ h => by simp at h
  termOnlyComplete := fun _ h => by simp at h
}

private theorem storeInv_of_verifiedInv {s : SystemState} (hInv : VerifiedInv s) :
    StoreInv s.store s.nextPlanId := {
  fresh := hInv.freshStore
  dag := hInv.dagStore
  honest := hInv.honestStore
  comp := hInv.compStore
  hashEq := hInv.hashStoreStore
  revOrd := hInv.revOrdered
  termMono := hInv.termMonotone
}

/-! ### Helper: `settleOnTurnEnd .verified` preserves `VerifiedInv` -/

private theorem inv_pres_settle
    {s : SystemState} {outcome : TurnOutcome} {saveOk : Bool}
    (hInv : VerifiedInv s) :
    VerifiedInv (settleOnTurnEnd .verified s outcome saveOk) := by
  have hS := storeInv_of_verifiedInv hInv
  simp only [settleOnTurnEnd]
  cases hLive : s.live with
  | none =>
    exact mk_verified_inv_closed hS
  | some live =>
    dsimp only
    have hTruthEq : resolveTruth .verified s.store s.reqHash live = enforceCompleteInvariant .verified live :=
      resolveTruth_verified_eq_live (hInv.coherence live hLive)
    rw [hTruthEq]
    let truth := enforceCompleteInvariant .verified live
    have ⟨hTId, hTRev, hTHash, hTSteps⟩ := enforceCompleteInvariant_preserves_fields live
    split
    · exact mk_verified_inv_closed hS
    · rename_i hNotAlreadyComp
      let target := if truth.isFullyDoneWith true then PlanPhase.complete else terminalPhaseForOutcome outcome
      let settled0 : Plan := { truth with phase := target, revision := truth.revision + 1 }
      let settled := enforceCompleteInvariant .verified settled0
      have ⟨hSId, hSRev, hSHash, hSSteps⟩ := enforceCompleteInvariant_preserves_fields settled0
      have hIdEq : settled.id = live.id := by rw [hSId, hTId]
      have hStepsEq : settled.steps = live.steps := by rw [hSSteps, hTSteps]
      have hHashEq : settled.reqHash = live.reqHash := by rw [hSHash, hTHash]
      have hRevEq : settled.revision = live.revision + 1 := by
        rw [hSRev]; dsimp only [settled0, truth]; rw [hTRev]
      have hS' : StoreInv (storeSave true s.store settled saveOk) s.nextPlanId :=
        storeInv_save hS
          (by rw [hIdEq]; exact hInv.freshLive live hLive)
          (by rw [hStepsEq]; exact hInv.dagLive live hLive)
          (by rw [hStepsEq]; exact hInv.honestLive live hLive)
          (fun r hr hEq => by rw [hHashEq]; exact hInv.hashLiveStore live hLive r hr (by rw [← hIdEq]; exact hEq))
          (fun r hr hEq => by have hLe := (hInv.coherence live hLive r hr (by rw [← hIdEq]; exact hEq)).1; omega)
          (fun _ r hr hEq => by
            have hLiveNT : isTerminalPhase live.phase = false := by
              cases hLTerm : isTerminalPhase live.phase
              · rfl
              · have hLComp : live.phase = .complete := hInv.termOnlyComplete live hLive hLTerm
                have hLDone : live.isFullyDoneWith true = true := hInv.compLive live hLive hLComp
                have hNonEmpty : live.steps.isEmpty = false := by
                  simp only [Plan.isFullyDoneWith, Plan.isComplete, Bool.and_eq_true, Bool.not_eq_true'] at hLDone
                  exact hLDone.1.1
                have hTPhase : truth.phase = .complete := by
                  simp only [truth, enforceCompleteInvariant, beq_self_eq_true, hLComp, hLDone, hNonEmpty,
                             Bool.not_true, Bool.not_false, Bool.and_false, Bool.and_true, Bool.false_eq_true, ↓reduceIte]
                have hTDone : truth.isFullyDoneWith true = true := by
                  simp only [Plan.isFullyDoneWith, Plan.isComplete, Plan.verificationSatisfiedStrict, truth, hTSteps]
                  exact hLDone
                simp [truth, hTPhase, hTDone] at hNotAlreadyComp
            exact hInv.nonTermLiveStore live hLive hLiveNT r hr (by rw [← hIdEq]; exact hEq))
      exact mk_verified_inv_closed hS'

/-! ### Helper: `findReadyStepIndex` and `proposalFromTool` return a pending/active step -/

private theorem findReadyStepIndex_status {p : Plan} {idx : Nat} {st : Step}
    (hFind : p.findReadyStepIndex = some idx) (hAt : p.steps[idx]? = some st) :
    st.status = .pending ∨ st.status = .active := by
  have hAux : ∀ (all l : List Step) (base idx' : Nat),
      findReadyIdxAux all l base = some idx' →
      ∃ s, l[idx' - base]? = some s ∧ base ≤ idx' ∧ (s.status = .pending ∨ s.status = .active) := by
    intro all l
    induction l with
    | nil => intro base idx' h; simp [findReadyIdxAux] at h
    | cons hd tl ih =>
      intro base idx' h
      simp only [findReadyIdxAux] at h
      split at h
      · rename_i hCond
        simp only [Option.some.injEq] at h; subst h
        simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hCond
        exact ⟨hd, by simp, Nat.le_refl _, hCond.1⟩
      · rcases ih (base + 1) idx' h with ⟨s, hS, hLe, hSt⟩
        have hSub : idx' - base = (idx' - (base + 1)) + 1 := by omega
        refine ⟨s, ?_, by omega, hSt⟩
        simpa [hSub] using hS
  rcases hAux p.steps p.steps 0 idx hFind with ⟨s, hS, _, hSt⟩
  simp only [Nat.sub_zero] at hS
  rw [hAt, Option.some.injEq] at hS
  subst hS
  exact hSt

private theorem proposalFromTool_status {p : Plan} {t : Tool} {idx : Nat} {st : Step}
    (hProp : proposalFromTool .verified p (routingChoose .verified p) t = some idx)
    (hAt : p.steps[idx]? = some st) :
    st.status = .pending ∨ st.status = .active := by
  cases hDone : p.isFullyDoneWith true
  · cases hFind : p.findReadyStepIndex with
    | none =>
      simp [routingChoose, hDone, hFind, proposalFromTool] at hProp
    | some ridx =>
      cases hGet : p.steps[ridx]? with
      | none =>
        simp [routingChoose, hDone, hFind, hGet, proposalFromTool] at hProp
      | some rs =>
        have hRoute : routingChoose .verified p = .active_step ridx rs.id := by
          simp [routingChoose, hDone, hFind, hGet]
        rw [hRoute] at hProp
        dsimp only [proposalFromTool] at hProp
        rw [hGet] at hProp
        dsimp only at hProp
        cases hNorm : normalizeHint rs.hint with
        | none =>
          rw [hNorm] at hProp
          simp only [Option.some.injEq] at hProp; subst hProp
          exact findReadyStepIndex_status hFind hAt
        | some expected =>
          rw [hNorm] at hProp
          dsimp only at hProp
          split at hProp
          · simp only [Option.some.injEq] at hProp; subst hProp
            exact findReadyStepIndex_status hFind hAt
          · simp at hProp
  · simp [routingChoose, hDone, proposalFromTool] at hProp

/-! ### Helper: Plan-level invariant struct for active plan `p0` -/

private structure PlanInv (s : SystemState) (p : Plan) : Prop where
  fresh : p.id < s.nextPlanId
  dag : validPlanDAG p.steps = true
  honest : ∀ x ∈ p.steps, stepHonest x = true
  hash : p.reqHash = s.reqHash
  comp : p.phase = .complete → p.isFullyDoneWith true = true
  hashS : ∀ r ∈ s.store, r.plan.id = p.id → r.plan.reqHash = p.reqHash
  coh : ∀ r ∈ s.store, r.plan.id = p.id → r.plan.revision ≤ p.revision ∧ (r.plan.revision = p.revision → r.plan = p)
  nonTermS : isTerminalPhase p.phase = false → ∀ r ∈ s.store, r.plan.id = p.id → isTerminalPhase r.plan.phase = false
  termOnlyComp : isTerminalPhase p.phase = true → p.phase = .complete

private theorem adoptPlan_preserves_planInv
    {s : SystemState} {p : Plan} (hInv : VerifiedInv s) (hLive : s.live = some p) :
    PlanInv s (adoptPlan .verified p) := by
  have hBase : PlanInv s p := {
    fresh := hInv.freshLive p hLive
    dag := hInv.dagLive p hLive
    honest := hInv.honestLive p hLive
    hash := hInv.hashLive p hLive
    comp := hInv.compLive p hLive
    hashS := hInv.hashLiveStore p hLive
    coh := hInv.coherence p hLive
    nonTermS := hInv.nonTermLiveStore p hLive
    termOnlyComp := hInv.termOnlyComplete p hLive
  }
  have hAdopt : p.phase = .proposed ∨ p.phase = .approved →
      PlanInv s { p with phase := .executing, revision := p.revision + 1 } := by
    intro hPh
    have hNT : isTerminalPhase p.phase = false := by rcases hPh with h | h <;> simp [h, isTerminalPhase]
    exact {
      fresh := hBase.fresh
      dag := hBase.dag
      honest := hBase.honest
      hash := hBase.hash
      comp := fun hc => by simp at hc
      hashS := hBase.hashS
      coh := fun r hr hId => by
        have hLe := (hBase.coh r hr hId).1
        exact ⟨Nat.le_succ_of_le hLe, fun hEq => by dsimp only at hEq; omega⟩
      nonTermS := fun _ r hr hId => hBase.nonTermS hNT r hr hId
      termOnlyComp := fun hT => by simp [isTerminalPhase] at hT
    }
  cases hPh : p.phase
  · simp only [adoptPlan, hPh]; exact hAdopt (Or.inl hPh)
  · simp only [adoptPlan, hPh]; exact hAdopt (Or.inr hPh)
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase
  · simp only [adoptPlan, hPh]; exact hBase

private theorem verifiedInv_setLastDecision {s : SystemState} {ld : Option LooperDecision}
    (hInv : VerifiedInv s) : VerifiedInv { s with lastDecision := ld } := {
  turnIso := hInv.turnIso
  repBound := hInv.repBound
  blkBound := hInv.blkBound
  reinjBound := hInv.reinjBound
  noPlan := hInv.noPlan
  freshStore := hInv.freshStore
  freshLive := hInv.freshLive
  dagLive := hInv.dagLive
  honestLive := hInv.honestLive
  hashLive := hInv.hashLive
  compLive := hInv.compLive
  dagStore := hInv.dagStore
  honestStore := hInv.honestStore
  compStore := hInv.compStore
  hashStoreStore := hInv.hashStoreStore
  hashLiveStore := hInv.hashLiveStore
  coherence := hInv.coherence
  revOrdered := hInv.revOrdered
  termMonotone := hInv.termMonotone
  nonTermLiveStore := hInv.nonTermLiveStore
  termOnlyComplete := hInv.termOnlyComplete
}

/-! ### Helper: Tool / Subagent Verification + Commit preserves `VerifiedInv` -/

private theorem inv_pres_step_verif_commit
    {s : SystemState} {p0 : Plan} {idx : Nat} {st : Step} {verifPasses saveOk : Bool}
    (hInv : VerifiedInv s)
    (hInTurn : s.inTurn = true)
    (hHadPlan : s.hadPlanInTurn = true)
    (hIdx : p0.steps[idx]? = some st)
    (hStNotDone : st.status = .pending ∨ st.status = .active)
    (hP0 : PlanInv s p0) :
    let (vStat, passed) :=
      if !st.hasVerif then (VerifStatus.skipped, true)
      else if verifPasses then (VerifStatus.passed, true)
      else (VerifStatus.failed, false)
    let pV : Plan := { p0 with
      revision := p0.revision + 1
      steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat })
    }
    let storeV := storeSave true s.store pV saveOk
    if !passed then
      VerifiedInv { s with live := some pV, store := storeV, lastDecision := none }
    else
      let pC := enforceCompleteInvariant .verified {
        pV with
        revision := pV.revision + 1
        steps := updateStepAt pV.steps idx (fun x => { x with status := .completed, committedByHarness := true })
      }
      let storeC := storeSave true storeV pC saveOk
      VerifiedInv { s with live := some pC, store := storeC, lastDecision := none } := by
  have hS := storeInv_of_verifiedInv hInv
  have hP0NotDone : p0.isFullyDoneWith true = false := by
    cases hd : p0.isFullyDoneWith true
    · rfl
    · simp only [Plan.isFullyDoneWith, Plan.isComplete, Bool.and_eq_true, List.all_eq_true] at hd
      have hDoneSt := hd.1.2 st (List.mem_of_getElem? hIdx)
      rcases hStNotDone with hP | hA
      · simp [hP] at hDoneSt
      · simp [hA] at hDoneSt
  have hP0NotComp : p0.phase ≠ .complete := fun hc => by
    have := hP0.comp hc; rw [hP0NotDone] at this; contradiction
  have hP0NonTerm : isTerminalPhase p0.phase = false := by
    cases ht : isTerminalPhase p0.phase
    · rfl
    · exact absurd (hP0.termOnlyComp ht) hP0NotComp
  -- Helper proving `StoreInv` and `PlanInv` after verification write `vStat`
  have hAfterV : ∀ (vStat : VerifStatus),
      let pV : Plan := { p0 with revision := p0.revision + 1, steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat }) }
      let storeV := storeSave true s.store pV saveOk
      let sV : SystemState := { s with live := some pV, store := storeV, lastDecision := none }
      VerifiedInv sV ∧
      (∀ r ∈ storeV, r.plan.id = pV.id → isTerminalPhase r.plan.phase = false) := by
    intro vStat
    let pV : Plan := { p0 with revision := p0.revision + 1, steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat }) }
    have hDagV : validPlanDAG pV.steps = true := by
      simpa [pV, validPlanDAG_updateStepAt_preserves_id_deps] using hP0.dag
    have hHonV : ∀ x ∈ pV.steps, stepHonest x = true := by
      intro x hx
      rcases updateStepAt_getElem_eq hx with hOld | ⟨s0, hAt, rfl⟩
      · exact hP0.honest x hOld
      · rw [hIdx, Option.some.injEq] at hAt; subst hAt
        rcases hStNotDone with hP | hA
        · simp [stepHonest, hP]
        · simp [stepHonest, hA]
    have hSV : StoreInv (storeSave true s.store pV saveOk) s.nextPlanId :=
      storeInv_save hS hP0.fresh hDagV hHonV hP0.hashS
        (fun r hr hId => Nat.le_succ_of_le (hP0.coh r hr hId).1)
        (fun _ r hr hId => hP0.nonTermS hP0NonTerm r hr hId)
    have hNTV : ∀ r ∈ storeSave true s.store pV saveOk, r.plan.id = pV.id → isTerminalPhase r.plan.phase = false := by
      intro r hr hId
      rcases storeSave_mem hr with hOld | rfl
      · exact hP0.nonTermS hP0NonTerm r hOld hId
      · exact hP0NonTerm
    refine ⟨{
      turnIso := fun hf => by rw [hInTurn] at hf; contradiction
      repBound := hInv.repBound
      blkBound := hInv.blkBound
      reinjBound := hInv.reinjBound
      noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
      freshStore := hSV.fresh
      freshLive := fun q hq => by simp at hq; subst hq; exact hP0.fresh
      dagLive := fun q hq => by simp at hq; subst hq; exact hDagV
      honestLive := fun q hq => by simp at hq; subst hq; exact hHonV
      hashLive := fun q hq => by simp at hq; subst hq; exact hP0.hash
      compLive := fun q hq hc => by simp at hq; subst hq; exact absurd hc hP0NotComp
      dagStore := hSV.dag
      honestStore := hSV.honest
      compStore := hSV.comp
      hashStoreStore := hSV.hashEq
      hashLiveStore := fun q hq r hr hId => by
        simp at hq; subst hq
        rcases storeSave_mem hr with hOld | rfl
        · exact hP0.hashS r hOld hId
        · rfl
      coherence := fun q hq r hr hId => by
        simp at hq; subst hq
        rcases storeSave_mem hr with hOld | rfl
        · have hLe := (hP0.coh r hOld hId).1
          exact ⟨Nat.le_succ_of_le hLe, fun hEq => by dsimp only [pV] at hEq; omega⟩
        · exact ⟨Nat.le_refl _, fun _ => rfl⟩
      revOrdered := hSV.revOrd
      termMonotone := hSV.termMono
      nonTermLiveStore := fun q hq _ => by simp at hq; subst hq; exact hNTV
      termOnlyComplete := fun q hq hT => by simp at hq; subst hq; exact hP0.termOnlyComp hT
    }, hNTV⟩
  -- Helper proving `VerifiedInv` after commit step when `vStat` is valid for `st.hasVerif`
  have hAfterC : ∀ (vStat : VerifStatus), (st.hasVerif = false ∨ vStat = .passed) →
      let pV : Plan := { p0 with revision := p0.revision + 1, steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat }) }
      let storeV := storeSave true s.store pV saveOk
      let pC := enforceCompleteInvariant .verified {
        pV with
        revision := pV.revision + 1
        steps := updateStepAt pV.steps idx (fun x => { x with status := .completed, committedByHarness := true })
      }
      VerifiedInv { s with live := some pC, store := storeSave true storeV pC saveOk, lastDecision := none } := by
    intro vStat hVerOk
    have ⟨hInvV, hNTV⟩ := hAfterV vStat
    have hSV := storeInv_of_verifiedInv hInvV
    let pV : Plan := { p0 with revision := p0.revision + 1, steps := updateStepAt p0.steps idx (fun x => { x with verifStatus := vStat }) }
    let storeV := storeSave true s.store pV saveOk
    let pC0 : Plan := { pV with revision := pV.revision + 1, steps := updateStepAt pV.steps idx (fun x => { x with status := .completed, committedByHarness := true }) }
    let pC := enforceCompleteInvariant .verified pC0
    have ⟨hCId, hCRev, hCHash, hCSteps⟩ := enforceCompleteInvariant_preserves_fields pC0
    have hDagV : validPlanDAG pV.steps = true := hInvV.dagLive pV rfl
    have hHonV : ∀ x ∈ pV.steps, stepHonest x = true := hInvV.honestLive pV rfl
    have hDagC : validPlanDAG pC.steps = true := by
      rw [hCSteps]; simpa [pC0, validPlanDAG_updateStepAt_preserves_id_deps] using hDagV
    have hHonC : ∀ x ∈ pC.steps, stepHonest x = true := by
      rw [hCSteps]; intro x hx
      rcases updateStepAt_getElem_eq hx with hOld | ⟨s0, hAt, rfl⟩
      · exact hHonV x hOld
      · have hAtV : pV.steps[idx]? = some { st with verifStatus := vStat } := by
          simp only [pV, updateStepAt, List.getElem?_mapIdx, hIdx, beq_self_eq_true, ↓reduceIte, Option.map_some]
        rw [hAtV, Option.some.injEq] at hAt; subst hAt
        rcases hVerOk with hNoV | rfl
        · simp [stepHonest, hNoV]
        · simp [stepHonest]
    have hHashVC : ∀ r ∈ storeV, r.plan.id = pC.id → r.plan.reqHash = pC.reqHash := fun r hr hId => by
      rw [hCHash]; exact hInvV.hashLiveStore pV rfl r hr (by rw [← hCId]; exact hId)
    have hRevVC : ∀ r ∈ storeV, r.plan.id = pC.id → r.plan.revision < pC.revision := fun r hr hId => by
      have hLe := (hInvV.coherence pV rfl r hr (by rw [← hCId]; exact hId)).1
      rw [hCRev]; simp only [pC0]; omega
    have hNTVC : ∀ r ∈ storeV, r.plan.id = pC.id → isTerminalPhase r.plan.phase = false := fun r hr hId =>
      hNTV r hr (by rw [← hCId]; exact hId)
    have hSC : StoreInv (storeSave true storeV pC saveOk) s.nextPlanId :=
      storeInv_save hSV (by rw [hCId]; exact hP0.fresh) hDagC hHonC hHashVC
        (fun r hr hId => Nat.le_of_lt (hRevVC r hr hId))
        (fun _ r hr hId => hNTVC r hr hId)
    exact {
      turnIso := fun hf => by rw [hInTurn] at hf; contradiction
      repBound := hInv.repBound
      blkBound := hInv.blkBound
      reinjBound := hInv.reinjBound
      noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
      freshStore := hSC.fresh
      freshLive := fun q hq => by simp at hq; subst hq; rw [hCId]; exact hP0.fresh
      dagLive := fun q hq => by simp at hq; subst hq; exact hDagC
      honestLive := fun q hq => by simp at hq; subst hq; exact hHonC
      hashLive := fun q hq => by simp at hq; subst hq; rw [hCHash]; exact hP0.hash
      compLive := fun q hq => by simp at hq; subst hq; exact enforceCompleteInvariant_complete_honest pC0
      dagStore := hSC.dag
      honestStore := hSC.honest
      compStore := hSC.comp
      hashStoreStore := hSC.hashEq
      hashLiveStore := fun q hq r hr hId => by
        simp at hq; subst hq
        rcases storeSave_mem hr with hOld | rfl
        · exact hHashVC r hOld hId
        · rfl
      coherence := fun q hq r hr hId => by
        simp at hq; subst hq
        rcases storeSave_mem hr with hOld | rfl
        · have hLt : r.plan.revision < pC.revision := hRevVC r hOld hId
          exact ⟨Nat.le_of_lt hLt, fun hEq => by
            have hEq' : r.plan.revision = pC.revision := hEq
            omega⟩
        · exact ⟨Nat.le_refl _, fun _ => rfl⟩
      revOrdered := hSC.revOrd
      termMonotone := hSC.termMono
      nonTermLiveStore := fun q hq hNT r hr hId => by
        simp at hq; subst hq
        rcases storeSave_mem hr with hOld | rfl
        · exact hNTVC r hOld hId
        · exact hNT
      termOnlyComplete := fun q hq => by
        simp at hq; subst hq
        exact enforceCompleteInvariant_term_only_complete pC0 (fun hT => by simp [pC0, pV, hP0NonTerm] at hT)
    }
  -- Dispatch the 4 cases of `(st.hasVerif, verifPasses)`
  cases hHasV : st.hasVerif <;> cases verifPasses
  · exact hAfterC .skipped (Or.inl hHasV)
  · exact hAfterC .skipped (Or.inl hHasV)
  · exact (hAfterV .failed).1
  · exact hAfterC .passed (Or.inr rfl)

/-! ### Master Inductive Theorem: `VerifiedInv` holds for ALL reachable states -/

theorem verified_inv_step {s s' : SystemState} {a : Action}
    (hInv : VerifiedInv s) (hStep : step .verified s a = some s') :
    VerifiedInv s' := by
  have hS := storeInv_of_verifiedInv hInv
  cases a with
  | startTurn h =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep
      have hLiveNone : s.live = none := hInv.turnIso hInT
      simp only [Bool.false_eq_true, ↓reduceIte, hLiveNone, Option.isSome_none] at hStep
      cases hRes : storeRestoreRunning .verified s.store h with
      | none =>
        rw [hRes] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
        exact {
          turnIso := fun hf => by simp at hf
          repBound := Nat.zero_le _
          blkBound := Nat.zero_le _
          reinjBound := by simp
          noPlan := fun _ => ⟨rfl, rfl, rfl, rfl⟩
          freshStore := hS.fresh
          freshLive := fun _ hp => by simp at hp
          dagLive := fun _ hp => by simp at hp
          honestLive := fun _ hp => by simp at hp
          hashLive := fun _ hp => by simp at hp
          compLive := fun _ hp => by simp at hp
          dagStore := hS.dag
          honestStore := hS.honest
          compStore := hS.comp
          hashStoreStore := hS.hashEq
          hashLiveStore := fun _ hp => by simp at hp
          coherence := fun _ hp => by simp at hp
          revOrdered := hS.revOrd
          termMonotone := hS.termMono
          nonTermLiveStore := fun _ hp => by simp at hp
          termOnlyComplete := fun _ hp => by simp at hp
        }
      | some restored =>
        rw [hRes] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
        simp only [storeRestoreRunning] at hRes
        cases hFind : s.store.find? (fun r => r.plan.reqHash == h) with
        | none => rw [hFind] at hRes; simp at hRes
        | some rec0 =>
          rw [hFind] at hRes
          dsimp only at hRes
          split at hRes
          · simp at hRes
          · rename_i hNotTermExp
            simp only [Option.some.injEq] at hRes
            rcases find?_eq_some_index hFind with ⟨k, hk, hGetK, hReqK, hPrevK⟩
            have hRecMem : rec0 ∈ s.store := by rw [← hGetK]; exact List.getElem_mem hk
            have hRecHash : rec0.plan.reqHash = h := beq_iff_eq.mp hReqK
            have hRecNotTerm : isTerminalPhase rec0.plan.phase = false := by
              cases ht : isTerminalPhase rec0.plan.phase
              · rfl
              · simp [ht] at hNotTermExp
            have hRecLatest : ∀ r ∈ s.store, r.plan.id = rec0.plan.id →
                r.plan.revision ≤ rec0.plan.revision ∧ isTerminalPhase r.plan.phase = false := by
              intro r hr hIdEq
              rcases List.mem_iff_getElem.mp hr with ⟨j, hj, rfl⟩
              have hJHash : s.store[j].plan.reqHash = h := by
                have := hInv.hashStoreStore s.store[j] (List.getElem_mem hj) rec0 hRecMem hIdEq
                rw [this, hRecHash]
              have hGeK : k ≤ j := match Nat.lt_or_ge j k with
                | .inl hLt => by
                  have hPrev := hPrevK j hLt
                  simp [hJHash] at hPrev
                | .inr hGe => hGe
              by_cases hEqKJ : k = j
              · subst hEqKJ; rw [hGetK]; exact ⟨Nat.le_refl _, hRecNotTerm⟩
              · have hLtKJ : k < j := Nat.lt_of_le_of_ne hGeK hEqKJ
                have hRev := hInv.revOrdered k j hk hj hLtKJ (by rw [hGetK]; exact hIdEq.symm)
                rw [hGetK] at hRev
                have hNT : isTerminalPhase s.store[j].plan.phase = false := by
                  cases ht : isTerminalPhase s.store[j].plan.phase
                  · rfl
                  · have hKT := hInv.termMonotone k j hk hj hLtKJ (by rw [hGetK]; exact hIdEq.symm) ht
                    rw [hGetK, hRecNotTerm] at hKT; contradiction
                exact ⟨hRev, hNT⟩
            have hRestId : restored.id = rec0.plan.id := by rw [← hRes]; cases rec0.plan.phase <;> rfl
            have hRestSteps : restored.steps = rec0.plan.steps := by rw [← hRes]; cases rec0.plan.phase <;> rfl
            have hRestRevGe : rec0.plan.revision ≤ restored.revision := by rw [← hRes]; cases rec0.plan.phase <;> simp
            have hRestNonTerm : isTerminalPhase restored.phase = false := by
              rw [← hRes]; cases hph : rec0.plan.phase <;> simp_all [isTerminalPhase]
            let p0 : Plan := { restored with id := restored.id, revision := restored.revision + 1, reqHash := h }
            let p1 : Plan := adoptPlan .verified p0
            have hP1Id : p1.id = rec0.plan.id := by simp only [p1, p0]; cases restored.phase <;> simp [adoptPlan, hRestId]
            have hP1Steps : p1.steps = rec0.plan.steps := by simp only [p1, p0]; cases restored.phase <;> simp [adoptPlan, hRestSteps]
            have hP1Hash : p1.reqHash = h := by simp only [p1, p0]; cases restored.phase <;> simp [adoptPlan]
            have hP1RevGt : rec0.plan.revision < p1.revision := by simp only [p1, p0]; cases restored.phase <;> simp [adoptPlan] <;> omega
            have hP1NonTerm : isTerminalPhase p1.phase = false := by
              simp only [p1, p0]; cases hph : restored.phase <;> simp_all [adoptPlan, isTerminalPhase]
            have hP1NotComp : p1.phase ≠ .complete := fun hc => by rw [hc] at hP1NonTerm; simp [isTerminalPhase] at hP1NonTerm
            let nextId := max s.nextPlanId (restored.id + 1)
            have hRecIdLt : rec0.plan.id < s.nextPlanId := hInv.freshStore rec0 hRecMem
            have hSNext : StoreInv s.store nextId := {
              hS with fresh := fun r hr => Nat.lt_of_lt_of_le (hS.fresh r hr) (Nat.le_max_left _ _)
            }
            have hS' : StoreInv (storeSave true s.store p1 true) nextId :=
              storeInv_save hSNext
                (by rw [hP1Id]; exact Nat.lt_of_lt_of_le hRecIdLt (Nat.le_max_left _ _))
                (by rw [hP1Steps]; exact hS.dag rec0 hRecMem)
                (by rw [hP1Steps]; exact hS.honest rec0 hRecMem)
                (fun r hr hId => by rw [hP1Hash, ← hRecHash]; exact hS.hashEq r hr rec0 hRecMem (by rw [← hP1Id]; exact hId))
                (fun r hr hId => by have hLe := (hRecLatest r hr (by rw [← hP1Id]; exact hId)).1; omega)
                (fun _ r hr hId => (hRecLatest r hr (by rw [← hP1Id]; exact hId)).2)
            unfold setStructuredPlan
            dsimp only
            simp only [↓reduceIte]
            exact {
              turnIso := fun hf => by simp at hf
              repBound := Nat.zero_le _
              blkBound := Nat.zero_le _
              reinjBound := by simp
              noPlan := fun hf => by simp at hf
              freshStore := hS'.fresh
              freshLive := fun q hq => by simp at hq; subst hq; rw [hP1Id]; exact Nat.lt_of_lt_of_le hRecIdLt (Nat.le_max_left _ _)
              dagLive := fun q hq => by simp at hq; subst hq; rw [hP1Steps]; exact hS.dag rec0 hRecMem
              honestLive := fun q hq => by simp at hq; subst hq; rw [hP1Steps]; exact hS.honest rec0 hRecMem
              hashLive := fun q hq => by simp at hq; subst hq; exact hP1Hash
              compLive := fun q hq hc => by simp at hq; subst hq; exact absurd hc hP1NotComp
              dagStore := hS'.dag
              honestStore := hS'.honest
              compStore := hS'.comp
              hashStoreStore := hS'.hashEq
              hashLiveStore := fun q hq r hr hId => by
                simp at hq; subst hq; dsimp only at hr
                rcases storeSave_mem hr with hOld | rfl
                · rw [hP1Hash, ← hRecHash]; exact hS.hashEq r hOld rec0 hRecMem (by rw [← hP1Id]; exact hId)
                · rfl
              coherence := fun q hq r hr hId => by
                simp at hq; subst hq; dsimp only at hr
                rcases storeSave_mem hr with hOld | rfl
                · have hLe := (hRecLatest r hOld (by rw [← hP1Id]; exact hId)).1
                  have hLt : r.plan.revision < p1.revision := Nat.lt_of_le_of_lt hLe hP1RevGt
                  exact ⟨Nat.le_of_lt hLt, fun hEq => by
                    have hEq' : r.plan.revision = p1.revision := hEq
                    omega⟩
                · exact ⟨Nat.le_refl _, fun _ => rfl⟩
              revOrdered := hS'.revOrd
              termMonotone := hS'.termMono
              nonTermLiveStore := fun q hq _ r hr hId => by
                simp at hq; subst hq; dsimp only at hr
                rcases storeSave_mem hr with hOld | rfl
                · exact (hRecLatest r hOld (by rw [← hP1Id]; exact hId)).2
                · exact hP1NonTerm
              termOnlyComplete := fun q hq hT => by simp at hq; subst hq; rw [hP1NonTerm] at hT; contradiction
            }
    · rw [hInT] at hStep; simp at hStep

  | expireStore =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · simp only [hInT, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
      exact {
        turnIso := fun _ => hInv.turnIso hInT
        repBound := hInv.repBound
        blkBound := hInv.blkBound
        reinjBound := hInv.reinjBound
        noPlan := hInv.noPlan
        freshStore := fun r hr => by rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.freshStore r0 hr0
        freshLive := hInv.freshLive
        dagLive := hInv.dagLive
        honestLive := hInv.honestLive
        hashLive := hInv.hashLive
        compLive := hInv.compLive
        dagStore := fun r hr => by rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.dagStore r0 hr0
        honestStore := fun r hr => by rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.honestStore r0 hr0
        compStore := fun r hr => by rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.compStore r0 hr0
        hashStoreStore := fun r1 hr1 r2 hr2 hId => by
          rcases List.mem_map.mp hr1 with ⟨a1, ha1, rfl⟩
          rcases List.mem_map.mp hr2 with ⟨a2, ha2, rfl⟩
          exact hInv.hashStoreStore a1 ha1 a2 ha2 hId
        hashLiveStore := fun p hp r hr hId => by
          rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.hashLiveStore p hp r0 hr0 hId
        coherence := fun p hp r hr hId => by
          rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.coherence p hp r0 hr0 hId
        revOrdered := fun i j hi hj hij hId => by
          simp only [List.length_map] at hi hj; simp only [List.getElem_map] at hId ⊢
          exact hInv.revOrdered i j hi hj hij hId
        termMonotone := fun i j hi hj hij hId hT => by
          simp only [List.length_map] at hi hj; simp only [List.getElem_map] at hId hT ⊢
          exact hInv.termMonotone i j hi hj hij hId hT
        nonTermLiveStore := fun p hp hNT r hr hId => by
          rcases List.mem_map.mp hr with ⟨r0, hr0, rfl⟩; exact hInv.nonTermLiveStore p hp hNT r0 hr0 hId
        termOnlyComplete := hInv.termOnlyComplete
      }
    · rw [hInT] at hStep; simp at hStep

  | llmEmitPlan raw saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      have hAdmit : ∀ (parsed : Plan) (repInc : Nat),
          buildPlanFromRaw .verified raw s.nextPlanId s.reqHash = some parsed →
          s.replanCount + repInc ≤ maxReplans →
          s.totalReinjects ≤ (s.replanCount + repInc) * blockCap →
          VerifiedInv { (setStructuredPlan .verified s parsed false saveOk) with
                        replanCount := s.replanCount + repInc, lastDecision := none } := by
        intro parsed repInc hBuild hRepBound hReinjBound
        simp only [buildPlanFromRaw] at hBuild
        split at hBuild
        · simp at hBuild
        · split at hBuild
          · simp at hBuild
          · rename_i hNonEmpty hNotBadDag
            have hDagParsed : validPlanDAG parsed.steps = true := by
              simp only [Option.some.injEq] at hBuild; subst hBuild
              cases hd : validPlanDAG (raw.steps.map fun rs =>
                { id := rs.id, deps := rs.deps, status := .pending, hint := rs.hint,
                  hasVerif := rs.hasVerif, verifStatus := .skipped, committedByHarness := false })
              · simp [hd] at hNotBadDag
              · rfl
            have hHonParsed : ∀ st ∈ parsed.steps, stepHonest st = true := by
              simp only [Option.some.injEq] at hBuild; subst hBuild
              intro st hst; rcases List.mem_map.mp hst with ⟨rs, _, rfl⟩; simp [stepHonest]
            have hPhaseParsed : parsed.phase = .proposed := by simp only [Option.some.injEq] at hBuild; subst hBuild; rfl
            have hIdParsed : parsed.id = s.nextPlanId := by simp only [Option.some.injEq] at hBuild; subst hBuild; rfl
            unfold setStructuredPlan
            dsimp only
            rw [hIdParsed, Nat.max_self, hPhaseParsed]
            dsimp only [adoptPlan]
            have hFreshNew : ∀ r ∈ s.store, r.plan.id ≠ s.nextPlanId := fun r hr hEq => by have := hS.fresh r hr; omega
            have hLtNext : s.nextPlanId < max s.nextPlanId (s.nextPlanId + 1) :=
              Nat.lt_of_lt_of_le (Nat.lt_succ_self _) (Nat.le_max_right _ _)
            have hSNext : StoreInv s.store (max s.nextPlanId (s.nextPlanId + 1)) := {
              hS with fresh := fun r hr => Nat.lt_of_lt_of_le (hS.fresh r hr) (Nat.le_max_left _ _)
            }
            let pNew : Plan := { id := s.nextPlanId, revision := 2, reqHash := s.reqHash, phase := .executing, steps := parsed.steps }
            have hS' : StoreInv (storeSave true s.store pNew saveOk) (max s.nextPlanId (s.nextPlanId + 1)) :=
              storeInv_save hSNext hLtNext hDagParsed hHonParsed
                (fun r hr hId => absurd hId (hFreshNew r hr))
                (fun r hr hId => absurd hId (hFreshNew r hr))
                (fun _ r hr hId => absurd hId (hFreshNew r hr))
            exact {
              turnIso := fun hf => by rw [hInT] at hf; contradiction
              repBound := hRepBound
              blkBound := Nat.zero_le _
              reinjBound := by simpa using hReinjBound
              noPlan := fun hf => by simp at hf
              freshStore := hS'.fresh
              freshLive := fun p hp => by simp at hp; subst hp; exact hLtNext
              dagLive := fun p hp => by simp at hp; subst hp; exact hDagParsed
              honestLive := fun p hp => by simp at hp; subst hp; exact hHonParsed
              hashLive := fun p hp => by simp at hp; subst hp; rfl
              compLive := fun p hp hc => by simp at hp; subst hp; simp at hc
              dagStore := hS'.dag
              honestStore := hS'.honest
              compStore := hS'.comp
              hashStoreStore := hS'.hashEq
              hashLiveStore := fun p hp r hr hId => by
                simp at hp; subst hp; rcases storeSave_mem hr with hOld | rfl
                · exact absurd hId (hFreshNew r hOld)
                · rfl
              coherence := fun p hp r hr hId => by
                simp at hp; subst hp; rcases storeSave_mem hr with hOld | rfl
                · exact absurd hId (hFreshNew r hOld)
                · exact ⟨Nat.le_refl _, fun _ => rfl⟩
              revOrdered := hS'.revOrd
              termMonotone := hS'.termMono
              nonTermLiveStore := fun p hp _ r hr hId => by
                simp at hp; subst hp; rcases storeSave_mem hr with hOld | rfl
                · exact absurd hId (hFreshNew r hOld)
                · rfl
              termOnlyComplete := fun p hp hT => by simp at hp; subst hp; simp [isTerminalPhase] at hT
            }
      split at hStep
      · simp only [Option.some.injEq] at hStep; subst hStep; exact verifiedInv_setLastDecision hInv
      · rename_i hNotCapped
        cases hBuild : buildPlanFromRaw .verified raw s.nextPlanId s.reqHash with
        | none => rw [hBuild] at hStep; simp only [Option.some.injEq] at hStep; subst hStep; exact verifiedInv_setLastDecision hInv
        | some parsed =>
          rw [hBuild] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
          cases hHad : s.hadPlanInTurn
          · simp only [Bool.false_eq_true, ↓reduceIte]
            have ⟨_, hR0, _, hT0⟩ := hInv.noPlan hHad
            exact hAdmit parsed 0 hBuild (by omega) (by simp [hR0, hT0])
          · simp only [↓reduceIte]
            have hRepLt : s.replanCount < maxReplans := by
              simp only [hHad, Bool.true_and, decide_eq_true_eq] at hNotCapped; omega
            have hReinjB : s.totalReinjects ≤ (s.replanCount + 1) * blockCap := by
              have hBlk := hInv.blkBound
              have hReinj := hInv.reinjBound
              have : (s.replanCount + 1) * blockCap = s.replanCount * blockCap + blockCap := by
                rw [Nat.add_mul, Nat.one_mul]
              omega
            exact hAdmit parsed 1 hBuild (by omega) hReinjB

  | llmCallTool tool verifPasses saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      split at hStep
      · simp at hStep
      · rename_i p hLive
        have hHadPlan : s.hadPlanInTurn = true := by
          cases hh : s.hadPlanInTurn
          · have hNone := (hInv.noPlan hh).1; rw [hLive] at hNone; contradiction
          · rfl
        split at hStep
        · simp only [Option.some.injEq] at hStep; subst hStep; exact verifiedInv_setLastDecision hInv
        · have hP0 := adoptPlan_preserves_planInv hInv hLive
          let p0 := adoptPlan .verified p
          cases hProp : proposalFromTool .verified p0 (routingChoose .verified p0) tool with
          | none =>
            rw [hProp] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
            have hS' := storeInv_save (saveOk := saveOk) hS hP0.fresh hP0.dag hP0.honest hP0.hashS
              (fun r hr hId => (hP0.coh r hr hId).1) hP0.nonTermS
            exact {
              turnIso := fun hf => by rw [hInT] at hf; contradiction
              repBound := hInv.repBound
              blkBound := hInv.blkBound
              reinjBound := hInv.reinjBound
              noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
              freshStore := hS'.fresh
              freshLive := fun q hq => by simp at hq; subst hq; exact hP0.fresh
              dagLive := fun q hq => by simp at hq; subst hq; exact hP0.dag
              honestLive := fun q hq => by simp at hq; subst hq; exact hP0.honest
              hashLive := fun q hq => by simp at hq; subst hq; exact hP0.hash
              compLive := fun q hq => by simp at hq; subst hq; exact hP0.comp
              dagStore := hS'.dag
              honestStore := hS'.honest
              compStore := hS'.comp
              hashStoreStore := hS'.hashEq
              hashLiveStore := fun q hq r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · exact hP0.hashS r hOld hId
                · rfl
              coherence := fun q hq r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · exact hP0.coh r hOld hId
                · exact ⟨Nat.le_refl _, fun _ => rfl⟩
              revOrdered := hS'.revOrd
              termMonotone := hS'.termMono
              nonTermLiveStore := fun q hq hNT r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · exact hP0.nonTermS hNT r hOld hId
                · exact hNT
              termOnlyComplete := fun q hq => by simp at hq; subst hq; exact hP0.termOnlyComp
            }
          | some idx =>
            rw [hProp] at hStep
            dsimp only at hStep
            cases hAt : p0.steps[idx]? with
            | none => rw [hAt] at hStep; simp at hStep
            | some st =>
              rw [hAt] at hStep
              have hStNotDone := proposalFromTool_status hProp hAt
              have hRes := inv_pres_step_verif_commit (verifPasses := verifPasses) (saveOk := saveOk)
                hInv hInT hHadPlan hAt hStNotDone hP0
              dsimp only [Policy.isStrict] at hStep hRes
              cases hHv : st.hasVerif <;> cases verifPasses <;>
                (simp only [hHv, Bool.not_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep;
                 simp only [hHv, Bool.not_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hRes;
                 subst hStep; exact hRes)

  | dispatchSubagent verifPasses saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      split at hStep
      · simp at hStep
      · rename_i p hLive
        have hHadPlan : s.hadPlanInTurn = true := by
          cases hh : s.hadPlanInTurn
          · have hNone := (hInv.noPlan hh).1; rw [hLive] at hNone; contradiction
          · rfl
        split at hStep
        · simp only [Option.some.injEq] at hStep; subst hStep; exact verifiedInv_setLastDecision hInv
        · have hP0 := adoptPlan_preserves_planInv hInv hLive
          let p0 := adoptPlan .verified p
          cases hFind : p0.findReadyStepIndex with
          | none =>
            rw [hFind] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
            exact {
              turnIso := fun hf => by rw [hInT] at hf; contradiction
              repBound := hInv.repBound
              blkBound := hInv.blkBound
              reinjBound := hInv.reinjBound
              noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
              freshStore := hS.fresh
              freshLive := fun q hq => by simp at hq; subst hq; exact hP0.fresh
              dagLive := fun q hq => by simp at hq; subst hq; exact hP0.dag
              honestLive := fun q hq => by simp at hq; subst hq; exact hP0.honest
              hashLive := fun q hq => by simp at hq; subst hq; exact hP0.hash
              compLive := fun q hq => by simp at hq; subst hq; exact hP0.comp
              dagStore := hS.dag
              honestStore := hS.honest
              compStore := hS.comp
              hashStoreStore := hS.hashEq
              hashLiveStore := fun q hq => by simp at hq; subst hq; exact hP0.hashS
              coherence := fun q hq => by simp at hq; subst hq; exact hP0.coh
              revOrdered := hS.revOrd
              termMonotone := hS.termMono
              nonTermLiveStore := fun q hq => by simp at hq; subst hq; exact hP0.nonTermS
              termOnlyComplete := fun q hq => by simp at hq; subst hq; exact hP0.termOnlyComp
            }
          | some idx =>
            rw [hFind] at hStep
            dsimp only at hStep
            cases hAt : p0.steps[idx]? with
            | none => rw [hAt] at hStep; simp at hStep
            | some st =>
              rw [hAt] at hStep
              have hStNotDone := findReadyStepIndex_status hFind hAt
              have hRes := inv_pres_step_verif_commit (verifPasses := verifPasses) (saveOk := saveOk)
                hInv hInT hHadPlan hAt hStNotDone hP0
              dsimp only [Policy.isStrict] at hStep hRes
              cases hHv : st.hasVerif <;> cases verifPasses <;>
                (simp only [hHv, Bool.not_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep;
                 simp only [hHv, Bool.not_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hRes;
                 subst hStep; exact hRes)

  | stepMarkedFailed saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      split at hStep
      · simp at hStep
      · rename_i p hLive
        have hHadPlan : s.hadPlanInTurn = true := by
          cases hh : s.hadPlanInTurn
          · have hNone := (hInv.noPlan hh).1; rw [hLive] at hNone; contradiction
          · rfl
        split at hStep
        · simp at hStep
        · rename_i hNotRejComp
          cases hFind : p.findReadyStepIndex with
          | none => rw [hFind] at hStep; simp at hStep
          | some idx =>
            rw [hFind] at hStep; simp only [Policy.isStrict, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
            have hPNotTerm : isTerminalPhase p.phase = false := by
              cases ht : isTerminalPhase p.phase
              · rfl
              · have hc := hInv.termOnlyComplete p hLive ht; simp [hc] at hNotRejComp
            let pF0 : Plan := { p with revision := p.revision + 1, steps := updateStepAt p.steps idx (fun x => { x with status := .failed }) }
            let pF := enforceCompleteInvariant .verified pF0
            have ⟨hFId, hFRev, hFHash, hFSteps⟩ := enforceCompleteInvariant_preserves_fields pF0
            have hDagF : validPlanDAG pF.steps = true := by
              rw [hFSteps]; simpa [pF0, validPlanDAG_updateStepAt_preserves_id_deps] using hInv.dagLive p hLive
            have hHonF : ∀ x ∈ pF.steps, stepHonest x = true := by
              rw [hFSteps]; intro x hx
              rcases updateStepAt_getElem_eq hx with hOld | ⟨_, _, rfl⟩
              · exact hInv.honestLive p hLive x hOld
              · simp [stepHonest]
            have hS' := storeInv_save (saveOk := saveOk) hS (by rw [hFId]; exact hInv.freshLive p hLive) hDagF hHonF
              (fun r hr hId => by rw [hFHash]; exact hInv.hashLiveStore p hLive r hr (by rw [← hFId]; exact hId))
              (fun r hr hId => by have := (hInv.coherence p hLive r hr (by rw [← hFId]; exact hId)).1; rw [hFRev]; simp [pF0]; omega)
              (fun _ r hr hId => hInv.nonTermLiveStore p hLive hPNotTerm r hr (by rw [← hFId]; exact hId))
            exact {
              turnIso := fun hf => by rw [hInT] at hf; contradiction
              repBound := hInv.repBound
              blkBound := hInv.blkBound
              reinjBound := hInv.reinjBound
              noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
              freshStore := hS'.fresh
              freshLive := fun q hq => by simp at hq; subst hq; rw [hFId]; exact hInv.freshLive p hLive
              dagLive := fun q hq => by simp at hq; subst hq; exact hDagF
              honestLive := fun q hq => by simp at hq; subst hq; exact hHonF
              hashLive := fun q hq => by simp at hq; subst hq; rw [hFHash]; exact hInv.hashLive p hLive
              compLive := fun q hq => by simp at hq; subst hq; exact enforceCompleteInvariant_complete_honest pF0
              dagStore := hS'.dag
              honestStore := hS'.honest
              compStore := hS'.comp
              hashStoreStore := hS'.hashEq
              hashLiveStore := fun q hq r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · rw [hFHash]; exact hInv.hashLiveStore p hLive r hOld (by rw [← hFId]; exact hId)
                · rfl
              coherence := fun q hq r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · have hLe := (hInv.coherence p hLive r hOld (by rw [← hFId]; exact hId)).1
                  have hRevP : pF.revision = p.revision + 1 := by rw [hFRev]
                  have hLt : r.plan.revision < pF.revision := by omega
                  exact ⟨Nat.le_of_lt hLt, fun hEq => by
                    have hEq' : r.plan.revision = pF.revision := hEq
                    omega⟩
                · exact ⟨Nat.le_refl _, fun _ => rfl⟩
              revOrdered := hS'.revOrd
              termMonotone := hS'.termMono
              nonTermLiveStore := fun q hq hNT r hr hId => by
                simp at hq; subst hq; rcases storeSave_mem hr with hOld | rfl
                · exact hInv.nonTermLiveStore p hLive hPNotTerm r hOld (by rw [← hFId]; exact hId)
                · exact hNT
              termOnlyComplete := fun q hq => by
                simp at hq; subst hq
                exact enforceCompleteInvariant_term_only_complete pF0 (fun hT => by simp [pF0, hPNotTerm] at hT)
            }

  | userReject saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      split at hStep
      · simp at hStep
      · rename_i p hLive
        have hHadPlan : s.hadPlanInTurn = true := by
          cases hh : s.hadPlanInTurn
          · have hNone := (hInv.noPlan hh).1; rw [hLive] at hNone; contradiction
          · rfl
        split at hStep
        · simp at hStep
        · simp only [Option.some.injEq] at hStep; subst hStep
          let pR : Plan := { p with phase := .rejected, revision := p.revision + 1 }
          have hS' : StoreInv (storeSave true s.store pR saveOk) s.nextPlanId :=
            storeInv_save (p := pR) hS (hInv.freshLive p hLive) (hInv.dagLive p hLive) (hInv.honestLive p hLive)
              (hInv.hashLiveStore p hLive)
              (fun r hr hId => Nat.le_succ_of_le (hInv.coherence p hLive r hr hId).1)
              (fun hNT => by simp [pR, isTerminalPhase] at hNT)
          exact {
            turnIso := fun _ => rfl
            repBound := hInv.repBound
            blkBound := hInv.blkBound
            reinjBound := hInv.reinjBound
            noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
            freshStore := hS'.fresh
            freshLive := fun _ h => by simp at h
            dagLive := fun _ h => by simp at h
            honestLive := fun _ h => by simp at h
            hashLive := fun _ h => by simp at h
            compLive := fun _ h => by simp at h
            dagStore := hS'.dag
            honestStore := hS'.honest
            compStore := hS'.comp
            hashStoreStore := hS'.hashEq
            hashLiveStore := fun _ h => by simp at h
            coherence := fun _ h => by simp at h
            revOrdered := hS'.revOrd
            termMonotone := hS'.termMono
            nonTermLiveStore := fun _ h => by simp at h
            termOnlyComplete := fun _ h => by simp at h
          }

  | llmFinalAnswer saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
      split at hStep
      · simp only [Option.some.injEq] at hStep; subst hStep
        exact inv_pres_settle (s := { s with lastDecision := some .allow_final }) (verifiedInv_setLastDecision hInv)
      · rename_i live hLive
        have hHadPlan : s.hadPlanInTurn = true := by
          cases hh : s.hadPlanInTurn
          · have hNone := (hInv.noPlan hh).1; rw [hLive] at hNone; contradiction
          · rfl
        cases hDec : looperDecision .verified (resolveTruth .verified s.store s.reqHash live) s.blocks with
        | allow_final =>
          rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
          exact inv_pres_settle (s := { s with lastDecision := some .allow_final }) (verifiedInv_setLastDecision hInv)
        | reinject sid =>
          rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
          have hBlkLt : s.blocks < blockCap := by
            simp only [looperDecision] at hDec
            split at hDec
            · simp at hDec
            · split at hDec
              · simp at hDec
              · omega
          exact {
            turnIso := hInv.turnIso
            repBound := hInv.repBound
            blkBound := by dsimp only; omega
            reinjBound := by dsimp only; have := hInv.reinjBound; omega
            noPlan := fun hf => by rw [hHadPlan] at hf; contradiction
            freshStore := hInv.freshStore
            freshLive := hInv.freshLive
            dagLive := hInv.dagLive
            honestLive := hInv.honestLive
            hashLive := hInv.hashLive
            compLive := hInv.compLive
            dagStore := hInv.dagStore
            honestStore := hInv.honestStore
            compStore := hInv.compStore
            hashStoreStore := hInv.hashStoreStore
            hashLiveStore := hInv.hashLiveStore
            coherence := hInv.coherence
            revOrdered := hInv.revOrdered
            termMonotone := hInv.termMonotone
            nonTermLiveStore := hInv.nonTermLiveStore
            termOnlyComplete := hInv.termOnlyComplete
          }
        | none_ready n =>
          rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
          exact inv_pres_settle (s := { s with lastDecision := some (.none_ready n) }) (verifiedInv_setLastDecision hInv)
        | stall =>
          rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
          exact inv_pres_settle (s := { s with lastDecision := some .stall }) (verifiedInv_setLastDecision hInv)

  | userCancelTurn saveOk =>
    simp only [step] at hStep
    cases hInT : s.inTurn
    · rw [hInT] at hStep; simp at hStep
    · have hInF : (!s.inTurn) = false := by simp [hInT]
      simp only [hInF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep
      subst hStep
      exact inv_pres_settle (s := { s with lastDecision := none }) (verifiedInv_setLastDecision hInv)

/-- Master Inductive Theorem: EVERY state reachable under `Policy.verified`
    across arbitrarily many turns, arbitrary untrusted `RawPlan` payloads,
    arbitrary `reqHash : Nat`, and arbitrary `saveOk : Bool` satisfies `VerifiedInv`. -/
theorem reachable_verified_inv {s : SystemState} (hReach : Reachable s) : VerifiedInv s := by
  induction hReach with
  | init =>
    exact mk_verified_inv_closed {
      fresh := fun _ h => by simp at h
      dag := fun _ h => by simp at h
      honest := fun _ h => by simp at h
      comp := fun _ h => by simp at h
      hashEq := fun _ h => by simp at h
      revOrd := fun _ _ hi => by simp at hi
      termMono := fun _ _ hi => by simp at hi
    }
  | step _ hStep ih =>
    exact verified_inv_step ih hStep

/-! ## 8. Universal Architectural Safety & Liveness Corollaries -/

/-- Corollary 1 (Honest Completion & Untrusted Input Isolation):
    On ANY reachable state, `llmFinalAnswer` can return `.allow_final` for an active
    plan `p` ONLY IF every step of `p` was genuinely committed by `CommitMiddleware`
    and passed any declared verification. Every `isComplete = true` store record
    satisfies the same guarantee. -/
theorem verified_honest_completion
    {s s' : SystemState} {saveOk : Bool} {p : Plan}
    (hReach : Reachable s)
    (hStep : step .verified s (.llmFinalAnswer saveOk) = some s')
    (hLive : s.live = some p)
    (hAllow : s'.lastDecision = some .allow_final) :
    planCompletedHonestly p = true ∧
    (∀ r ∈ s'.store, r.isComplete = true → planCompletedHonestly r.plan = true) := by
  have hInv := reachable_verified_inv hReach
  have hInv' := verified_inv_step hInv hStep
  have hTruthEq := resolveTruth_verified_eq_live (hInv.coherence p hLive)
  have ⟨_, _, _, hEnfSteps⟩ := enforceCompleteInvariant_preserves_fields p
  simp only [step] at hStep
  cases hInT : s.inTurn
  · rw [hInT] at hStep; simp at hStep
  · have hInF : (!s.inTurn) = false := by simp [hInT]
    simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
    rw [hLive] at hStep
    dsimp only at hStep
    rw [hTruthEq] at hStep
    cases hDec : looperDecision .verified (enforceCompleteInvariant .verified p) s.blocks with
    | allow_final =>
      simp only [looperDecision] at hDec
      split at hDec
      · rename_i hEmptyOrDone
        simp only [Bool.or_eq_true, Bool.not_eq_true'] at hEmptyOrDone
        rcases hEmptyOrDone with hEmpty | hNotPend
        · have hDag := hInv.dagLive p hLive
          simp only [validPlanDAG, Bool.and_eq_true, Bool.not_eq_true'] at hDag
          rw [hEnfSteps, hDag.1.1] at hEmpty; contradiction
        · simp only [Plan.hasPendingWorkWith, Bool.and_eq_false_iff, Bool.not_eq_false'] at hNotPend
          rcases hNotPend with hEmpty | hDone
          · have hDag := hInv.dagLive p hLive
            simp only [validPlanDAG, Bool.and_eq_true, Bool.not_eq_true'] at hDag
            rw [hEnfSteps, hDag.1.1] at hEmpty; contradiction
          · have hDoneP : p.isFullyDoneWith true = true := by
              simpa [Plan.isFullyDoneWith, Plan.isComplete, Plan.verificationSatisfiedStrict, hEnfSteps] using hDone
            exact ⟨planCompletedHonestly_of_isFullyDone hDoneP (hInv.honestLive p hLive), hInv'.compStore⟩
      · split at hDec
        · simp at hDec
        · cases hR : routingChoose .verified (enforceCompleteInvariant .verified p) with
          | active_step _ _ => rw [hR] at hDec; simp at hDec
          | none_ready _ => rw [hR] at hDec; simp at hDec
          | all_done =>
            simp only [routingChoose] at hR
            split at hR
            · rename_i hDone
              have hDoneP : p.isFullyDoneWith true = true := by
                simpa [Plan.isFullyDoneWith, Plan.isComplete, Plan.verificationSatisfiedStrict, hEnfSteps] using hDone
              exact ⟨planCompletedHonestly_of_isFullyDone hDoneP (hInv.honestLive p hLive), hInv'.compStore⟩
            · cases hF : (enforceCompleteInvariant .verified p).findReadyStepIndex with
              | none => rw [hF] at hR; simp at hR
              | some idx =>
                rw [hF] at hR; dsimp only at hR
                cases hG : (enforceCompleteInvariant .verified p).steps[idx]? with
                | none => rw [hG] at hR; simp at hR
                | some _ => rw [hG] at hR; simp at hR
    | reinject _ =>
      rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep; simp at hAllow
    | none_ready _ =>
      rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
      simp [settleOnTurnEnd] at hAllow
    | stall =>
      rw [hDec] at hStep; simp only [Option.some.injEq] at hStep; subst hStep
      simp [settleOnTurnEnd] at hAllow

/-- Corollary 2 (Store–Live Coherence under Arbitrary Save Faults):
    On ANY reachable state (even after arbitrary `saveOk = false` I/O failures),
    `llmFinalAnswer` ALWAYS agrees with the pure live plan decision. -/
theorem verified_store_live_coherence
    {s s' : SystemState} {saveOk : Bool}
    (hReach : Reachable s)
    (hStep : step .verified s (.llmFinalAnswer saveOk) = some s') :
    inv2_StoreLiveCoherence .verified s (.llmFinalAnswer saveOk) s' = true := by
  have hInv := reachable_verified_inv hReach
  simp only [step] at hStep
  cases hInT : s.inTurn
  · rw [hInT] at hStep; simp at hStep
  · have hInF : (!s.inTurn) = false := by simp [hInT]
    simp only [hInF, Bool.false_eq_true, ↓reduceIte] at hStep
    cases hLive : s.live with
    | none =>
      rw [hLive] at hStep; dsimp only at hStep; simp only [Option.some.injEq] at hStep; subst hStep
      simp [inv2_StoreLiveCoherence, settleOnTurnEnd, hLive]
    | some p =>
      rw [hLive] at hStep; dsimp only at hStep
      have hTruthEq := resolveTruth_verified_eq_live (hInv.coherence p hLive)
      rw [hTruthEq] at hStep
      cases hDec : looperDecision .verified (enforceCompleteInvariant .verified p) s.blocks <;>
        rw [hDec] at hStep <;> simp only [Option.some.injEq] at hStep <;> subst hStep <;>
        simp [inv2_StoreLiveCoherence, settleOnTurnEnd, hLive, hDec]

/-- Corollary 3 (Multi-Turn Isolation & Terminal Store Monotonicity):
    When no turn is active, `live = none`, and no terminal store entry is ever
    un-cancelled by a newer non-terminal record for the same `plan.id`. -/
theorem verified_turn_isolation {s : SystemState} (hReach : Reachable s) :
    (s.inTurn = false → s.live = none) ∧ noUncancel s.store = true := by
  have hInv := reachable_verified_inv hReach
  exact ⟨hInv.turnIso, noUncancel_of_storeTermMonotone hInv.termMonotone⟩

/-- Corollary 4 (Bounded Termination / Liveness, PER TURN ONLY):
    Across ANY reachable state in ANY turn, replans are capped at `maxReplans = 3`,
    per-plan blocks at `blockCap = 2`, and total end-turn reinjections at
    `(maxReplans + 1) * blockCap = 8`. Unbounded replan/reinject loops are impossible
    WITHIN A TURN.

    Honest scope (mini#108): this is not a session bound. `startTurn` zeroes
    `replanCount`/`hadPlanInTurn`, so an N-turn session admits up to 4·N replans
    by construction. The production fixes for that (per-lineage replan counter
    persisted in the plan, attempt counting, per-step progress monotonicity,
    resume cap) are documented in `docs/verification/README.md` and covered by
    the `mini#108` tests in `src/core/plan/integration.zig`; re-proving this
    corollary at session scope needs the model extensions listed there. -/
theorem verified_bounded_termination {s : SystemState} (hReach : Reachable s) :
    s.replanCount ≤ maxReplans ∧
    s.blocks ≤ blockCap ∧
    s.totalReinjects ≤ (maxReplans + 1) * blockCap := by
  have hInv := reachable_verified_inv hReach
  have hRep := hInv.repBound
  have hBlk := hInv.blkBound
  have hReinj := hInv.reinjBound
  refine ⟨hRep, hBlk, ?_⟩
  have hMul : s.replanCount * blockCap ≤ maxReplans * blockCap :=
    Nat.mul_le_mul_right blockCap hRep
  have hExp : (maxReplans + 1) * blockCap = maxReplans * blockCap + blockCap := by
    rw [Nat.add_mul, Nat.one_mul]
  omega

/-- Corollary 5 (Admitted Plan DAG Well-Formedness):
    Every active plan in `live` (and every persisted plan in `store`) is a valid
    acyclic DAG with unique step IDs. -/
theorem verified_valid_dag {s : SystemState} (hReach : Reachable s) :
    (∀ p, s.live = some p → validPlanDAG p.steps = true) ∧
    (∀ r ∈ s.store, validPlanDAG r.plan.steps = true) := by
  have hInv := reachable_verified_inv hReach
  exact ⟨hInv.dagLive, hInv.dagStore⟩

/-- Corollary 6 (Constructive Progress / Convergence):
    A valid 2-step DAG (alias hint + required verification on step 1, null hint on
    step 2) converges through failed verification (422) → retry (pass) → step 2
    execution → `llmFinalAnswer` (`.allow_final`) → clean turn exit (`live = none`),
    even when intermediate `store.save()` calls fail (`saveOk = false`). -/
theorem verified_progress_converges_under_save_fault :
    let raw2 : RawPlan := {
      phase := .proposed
      steps := [
        { id := 1, deps := [], status := .pending, hint := .alias_edit, hasVerif := true, verifStatus := .skipped },
        { id := 2, deps := [1], status := .pending, hint := .none, hasVerif := false, verifStatus := .skipped }
      ]
    }
    let trace : List Action := [
      .startTurn 42,
      .llmEmitPlan raw2 true,
      .llmCallTool .file_edit false true,  -- step 1 fails verification (422)
      .llmCallTool .file_edit true false,  -- step 1 passes verification, save FAILS!
      .llmCallTool .bash true false,       -- step 2 (null hint) passes, save FAILS!
      .llmFinalAnswer true                 -- looper STILL allows final & settles cleanly!
    ]
    let finalState := trace.foldl (fun acc act => acc.bind (fun st => step .verified st act)) (some {})
    (match finalState with
     | some s => !s.inTurn && s.live.isNone && (s.lastDecision == some .allow_final)
     | none => false) = true := by
  decide

/-! ## 9. Axiom Audit (Only standard core Lean axioms; zero `sorryAx`, zero `Lean.ofReduceBool`) -/

#print axioms reachable_verified_inv
#print axioms verified_honest_completion
#print axioms verified_store_live_coherence
#print axioms verified_turn_isolation
#print axioms verified_bounded_termination
#print axioms verified_valid_dag
#print axioms verified_progress_converges_under_save_fault

end PlanLooperModel





