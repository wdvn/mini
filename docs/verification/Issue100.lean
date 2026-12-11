/-
  Issue #100 (wdvn/mini) — exhaustive miss-case scan + fixed-gate verification.

  Modelled on the REAL Zig state space (see `gateFinalAnswer` in
  src/core/plan/integration.zig): `enable_structured_planning`,
  `plan_approval_gate`, `Option current_plan x Phase x pending`, committed
  signals (`plan_execution_pending`, `plan_active`+summary), `promptEnf`
  (watchdog flag gate), mutation-verified bypass, planOnly, budget.

  Method: finite enumeration (55,296 states) with `#eval!` counts and
  `native_decide` theorems (axiom `Lean.ofReduceBool` disclosed — kernel
  `decide` on the full enumeration is prohibitively slow); every named
  witness theorem below is plain kernel `decide` ([propext] only).

  Findings on the pre-fix gate (`gateOld`):
    * 7,248 states violate spec (turn reaches `.completed` with committed
      pending work), via: proposed-auto, proposed-manual, claimed-terminal
      (complete/rejected/failed/cancelled with pending steps), no-plan with
      `pep`, no-plan with `plan_active`+summary, watchdog mutation bypass.
  Fixed gate (`gateNew`, mirrors the merged Zig):
    * 0 violating states. Opt-out (!structured), fully-done and pure-chat
      branches still allow (no over-blocking regressions).
-/
inductive Phase where
  | proposed | approved | executing | incomplete | stalled
  | complete | rejected | failed | cancelled
  deriving DecidableEq, Repr
inductive Gate where | allow | reinject | stall deriving DecidableEq, Repr
inductive Outcome where | completed | stalled deriving DecidableEq, Repr
inductive WD where | noAction | continueLoop | exitLoop deriving DecidableEq, Repr

structure St where
  structured : Bool
  approvalGate : Bool
  promptEnf : Bool
  hasPlan : Bool
  phase : Phase
  pending : Bool
  pep : Bool
  planActive : Bool
  planSummary : Bool
  planOnly : Bool
  mutation : Bool
  subagent : Bool
  blocks : Nat
  deriving DecidableEq, Repr

def committingSignal (s : St) : Bool :=
  s.hasPlan || s.pep || (s.planActive && s.planSummary)

def signalCommittedPending (s : St) : Bool :=
  s.structured && committingSignal s && s.pending

def budgetGate (s : St) : Gate :=
  if s.blocks < 2 then .reinject else .stall

/-- Pre-fix Zig `gateFinalAnswer` (early `.allow` on null / non-actionable). -/
def gateOld (s : St) : Gate :=
  if !s.structured then .allow
  else if !s.hasPlan then .allow
  else match s.phase with
  | .approved | .executing | .incomplete | .stalled =>
      if !s.pending then .allow else budgetGate s
  | _ => .allow

def enforceableOld (s : St) : Bool :=
  s.pep || s.hasPlan || (!s.structured && s.planActive)

def watchdogOld (s : St) : WD :=
  if enforceableOld s && !s.mutation && !s.planOnly then
    if s.blocks + 1 >= 2 then .exitLoop else .continueLoop
  else .noAction

def verdictOld (s : St) : Outcome :=
  match gateOld s with
  | .allow =>
      if s.promptEnf then
        match watchdogOld s with
        | .noAction => .completed
        | _ => .stalled
      else .completed
  | _ => .stalled

def oldViolates (s : St) : Bool :=
  verdictOld s == .completed && signalCommittedPending s

/-- Fixed gate (merged Zig): identical allow branches for opt-out /
    fully-done; every committed-pending signal blocks. -/
def gateNew (s : St) : Gate :=
  if !s.structured then .allow
  else if s.hasPlan && !s.pending then .allow
  else if signalCommittedPending s then budgetGate s
  else .allow

def verdictNew (s : St) : Outcome :=
  match gateNew s with | .allow => .completed | _ => .stalled

def newViolates (s : St) : Bool :=
  verdictNew s == .completed && signalCommittedPending s

def mk (structured approvalGate promptEnf hasPlan : Bool) (phase : Phase)
    (pending pep planActive planSummary planOnly mutation subagent : Bool) (blocks : Nat) : St :=
  ⟨structured, approvalGate, promptEnf, hasPlan, phase, pending, pep, planActive, planSummary, planOnly, mutation, subagent, blocks⟩

def bools : List Bool := [true, false]
def phases : List Phase := [.proposed, .approved, .executing, .incomplete, .stalled, .complete, .rejected, .failed, .cancelled]

def allStates : List St :=
  bools.flatMap fun a => bools.flatMap fun b => bools.flatMap fun c => bools.flatMap fun d =>
  bools.flatMap fun e => bools.flatMap fun f => bools.flatMap fun g =>
  bools.flatMap fun h => bools.flatMap fun i => bools.flatMap fun j =>
  [0, 1, 2].flatMap fun blocks =>
  phases.flatMap fun phase =>
  bools.map fun pending => mk a b c d phase pending e f g h i j blocks

def oldBad : List St := allStates.filter oldViolates
def newBad : List St := allStates.filter newViolates

#eval! ("total states", allStates.length)
#eval! ("OLD violating states", oldBad.length)
#eval! ("NEW violating states", newBad.length)

theorem old_has_violations : oldBad.length > 0 := by native_decide
theorem new_has_no_violations : newBad.length = 0 := by native_decide

theorem wit_proposed_auto :
    oldViolates (mk true false false true .proposed true false true true false false false 0) = true := by decide

theorem wit_noplan_pep :
    oldViolates (mk true false false false .proposed true true false false false false false 0) = true := by decide

theorem wit_noplan_active_summary :
    oldViolates (mk true false false false .proposed true false true true false false false 0) = true := by decide

theorem wit_watchdog_mutation_bypass :
    oldViolates (mk true false true false .proposed true false true true false true false 0) = true := by decide

theorem wit_complete_phony :
    oldViolates (mk true false false true .complete true false true true false false false 0) = true := by decide

theorem wit_rejected_pending :
    oldViolates (mk true false false true .rejected true false true true false false false 0) = true := by decide

theorem wit_proposed_manual_gate :
    oldViolates (mk true true false true .proposed true false true true false false false 0) = true := by decide

theorem executing_pending_blocks_new :
    gateNew (mk true false false true .executing true false true true false false false 0) = .reinject := by decide

theorem proposed_pending_blocks_new :
    gateNew (mk true false false true .proposed true false true true false false false 0) = .reinject := by decide

theorem proposed_manual_stalls_new :
    gateNew (mk true true false true .proposed true false true true false false false 2) = .stall := by decide

theorem noplan_signal_blocks_new :
    gateNew (mk true false false false .proposed true true false false false false false 0) = .reinject := by decide

theorem fully_done_allows_new :
    gateNew (mk true false false true .executing false false true true false false false 0) = .allow := by decide

theorem pure_chat_allows_new :
    gateNew (mk true false false false .proposed false false false false false false false 0) = .allow := by decide

theorem structured_off_allows_new :
    gateNew (mk false false false true .executing true true true true false false false 0) = .allow := by decide

theorem empty_plan_allows_new :
    gateNew (mk true false false true .proposed false false true true false false false 0) = .allow := by decide

#print axioms old_has_violations
#print axioms new_has_no_violations
#print axioms wit_proposed_auto
#print axioms wit_noplan_pep
#print axioms wit_noplan_active_summary
#print axioms wit_watchdog_mutation_bypass
#print axioms wit_complete_phony
#print axioms wit_rejected_pending
#print axioms executing_pending_blocks_new
#print axioms fully_done_allows_new
