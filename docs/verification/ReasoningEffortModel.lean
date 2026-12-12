/-
  Formal Verification Model for mini's `reasoning_effort` Control Pipeline
  (`src/core/config/{types,dotenv,resolvers}.zig`,
   `src/core/agent/{loop,turn,step,execution}.zig`,
   `src/runtime/js_bindings.zig`,
   `src/backends/{adaptive,capabilities,provider}.zig`,
   `src/backends/protocols/{chat_completions,responses,messages}.zig`,
   `src/ui/repl.zig`).

  Methodology (zero hardcoded bug witnesses, zero `sorry`, zero `Lean.ofReduceBool`):
    1. Faithfully model the entire `reasoning_effort` control system inside ONE
       unified multi-turn + concurrent state machine (`SystemState`, `Action`, `step`),
       spanning:
         - Config resolution & backend init / `/backend` switching
         - Runtime slash commands (`/config reasoning`, `/config thinking`)
         - Dynamic effort modulation (`selectReasoningEffort`, `capEffortAndBudget`)
         - CodeAct JS override (`mini.setThinking` / global `g_pending_thinking`)
         - Model capability clipping & normalization (`clipEffort`, `normalizeEffortForModel`,
           `guardReasoningMaxTokens`, `capThinkingBudget`)
         - Wire protocol serialization (`chat_completions`, `responses`, `messages`, `decisions`)
         - Act-outcome feedback (`executeTools`, `handleCodeActSuccess/ScriptError`,
           `retry_same_act`, continuation `next_act`)
         - Async background memory extraction (`runMemoryExtraction` worker thread)
         - UI truthfulness (`getReasoningInfo`, `chat_stream.active_effort`)
    2. Define 8 general, bug-agnostic architectural invariants:
         - Inv1_DisabledHardOff          (MINI_REASONING_EFFORT_DISABLED strips all wire params)
         - Inv2_CeilingAndStaticRespect  (MINI_REASONING_MAX_EFFORT & dynamic_thinking=false respected)
         - Inv3_NoneMeansOmitted         (explicit "none" omits reasoning unless mandatory)
         - Inv4_RuntimeCommandHonesty    (/config reasoning <val> persists onto the next Act)
         - Inv5_ModelProtocolConformance (wire payload conforms to protocol, model, capability, max_tokens)
         - Inv6_NoStickyEscalation       (ISSUE-01: 1-act error escalation never stays sticky)
         - Inv7_IsolationAndAtomicity    (cross-turn, retry, and async-extraction non-interference)
         - Inv8_ObservabilityCoherence   (UI/status & wire truthfulness; /models never shadows dynamic effort)
    3. Part I — Automated Bug Discovery (`#eval`):
         - Layer A: Exhaustive pipeline/wire enumeration across config × protocol × provider × model × capability
         - Layer B: Bounded BFS model checker across multi-turn, retry, runtime command, and
                    async extraction interleavings
       Both layers run on the EXACT same transition system under `Policy.current` (faithful
       model of current Zig code) and `Policy.verified` (hardened design), automatically
       printing shortest counterexamples on `Policy.current` and confirming 0 violations on
       `Policy.verified`.
    4. Part II — Universal Inductive Proofs (`Policy.verified`, Unbounded Traces):
       Prove all 8 architectural invariants universally over ALL unbounded reachable traces
       (`Reachable`) and ALL arbitrary configs, capabilities, models, `maxTokens`, and
       arbitrary interleavings of turns, retries, tool outcomes, and async memory extraction.

  Run:
    lean docs/verification/ReasoningEffortModel.lean
-/

import Std.Data.HashSet

namespace ReasoningEffortModel

/-! ## 1. Core Domain Types -/

inductive Effort where
  | none | minimal | low | medium | high | xhigh | max
  deriving DecidableEq, Repr

def Effort.rank : Effort → Nat
  | .none    => 0
  | .minimal => 1
  | .low     => 2
  | .medium  => 3
  | .high    => 4
  | .xhigh   => 5
  | .max     => 6

def Effort.nonNone : List Effort :=
  [.minimal, .low, .medium, .high, .xhigh, .max]

inductive LastActKind where
  | none | exploratory | mutation | verification_passed | failed
  deriving DecidableEq, Repr

inductive WireProtocol where
  | chat_completions | responses | messages | decisions
  deriving DecidableEq, Repr

inductive ReasoningParamFormat where
  | top_level_effort | nested_reasoning_object | unsupported
  deriving DecidableEq, Repr

inductive ModelKind where
  | generic | deepseekV4
  deriving DecidableEq, Repr

structure ModelCapability where
  supportsReasoning : Bool := true
  mandatory : Bool := false
  supportedEfforts : List Effort := []
  reasoningMaxTokens : Option Nat := none
  deriving DecidableEq, Repr

structure ThinkingOverride where
  effort : Option Effort := none
  budgetTokens : Option Nat := none
  deriving DecidableEq, Repr

/-- Exact reasoning payload serialized onto the HTTP wire. -/
inductive WireReasoning where
  | omitted
  | topLevelEffort (e : Effort)
  | nestedEffort (e : Effort)
  | nestedMaxTokens (n : Nat)
  | claudeThinking (budget : Nat) (effMaxTokens : Nat)
  deriving DecidableEq, Repr

/-- Simplified UI status reported by `repl.zig::getReasoningInfo`. -/
inductive UiStatus where
  | disabled
  | autoActive (e : Effort)
  | staticActive (e : Effort)
  | autoConfigured (e : Effort)
  | autoDynamic
  | budgetOnly (b : Nat)
  | none
  deriving DecidableEq, Repr

/-- Session configuration mirroring `Config` + active backend profile/capability. -/
structure SessionConfig where
  cfgEffort : Option Effort := none
  cfgMaxEffort : Option Effort := none
  cfgDisabled : Bool := false
  cfgReasoningMaxTokens : Option Nat := none
  cfgThinkingBudget : Option Nat := none
  cfgMaxTokens : Nat := 4096
  initDynamicThinking : Bool := true
  protocol : WireProtocol := .responses
  reasoningParam : ReasoningParamFormat := .top_level_effort
  model : ModelKind := .generic
  cap : Option ModelCapability := none
  deriving DecidableEq, Repr

inductive Policy where
  | current   -- Faithful model of current Zig code
  | verified  -- Hardened design closing all discovered logic flaws
  deriving DecidableEq, Repr

inductive ActPhase where
  | ready
  | prepared
  | awaitingOutcome
  deriving DecidableEq, Repr

inductive ExtractionPhase where
  | idle
  | spawned
  | inFlight (savedEffort : Option Effort) (savedBudget : Option Nat) (savedMax : Option Nat)
  deriving DecidableEq, Repr

inductive UserReasoningCmd where
  | auto
  | fixed (e : Effort)
  deriving DecidableEq, Repr

inductive NativeToolOutcome where
  | exploratory
  | mutation
  | verificationPassed
  | toolError
  deriving DecidableEq, Repr

inductive ActOutcome where
  | nativeTools (kind : NativeToolOutcome)
  | codeActSuccess (setThinking : Option ThinkingOverride)
  | codeActScriptError (setThinkingBeforeThrow : Option ThinkingOverride)
  | retrySameAct
  | continuationNextAct
  deriving DecidableEq, Repr

structure ClientSnapshot where
  effort : Option Effort
  budget : Option Nat
  reasoningMax : Option Nat
  disableEffort : Bool
  deriving DecidableEq, Repr

/-- Unified state of AgentLoop + Adaptive Client + JS Global Override + Async Extraction. -/
structure SystemState where
  -- Static / switchable session configuration
  cfgEffort : Option Effort := none
  cfgMaxEffort : Option Effort := none
  cfgDisabled : Bool := false
  cfgReasoningMaxTokens : Option Nat := none
  cfgThinkingBudget : Option Nat := none
  cfgMaxTokens : Nat := 4096
  protocol : WireProtocol := .responses
  reasoningParam : ReasoningParamFormat := .top_level_effort
  model : ModelKind := .generic
  cap : Option ModelCapability := none

  -- Runtime governor state (`AgentLoop`)
  dynamicThinking : Bool := true
  runtimeEffortOverride : Option Effort := none  -- used by `Policy.verified` for `/config reasoning`
  inTurn : Bool := false
  actId : Nat := 0
  actPhase : ActPhase := .ready
  planExecuting : Bool := false
  lastActFailed : Bool := false
  lastActKind : LastActKind := .none
  consecutiveMutations : Nat := 0
  jsRetryCount : Nat := 0
  lastEffort : Option Effort := none
  lastBudget : Option Nat := none

  -- Global JS override (`js_bindings.g_pending_thinking`) + retry slot (`Policy.verified`)
  pendingJsOverride : Option ThinkingOverride := none
  actRetryOverride : Option ThinkingOverride := none

  -- Shared mutable `Adaptive.Client` fields
  clientEffort : Option Effort := none
  clientBudget : Option Nat := none
  clientReasoningMax : Option Nat := none
  clientDisableEffort : Bool := false

  -- UI global (`chat_stream.active_effort`)
  uiActiveEffort : Option Effort := none

  -- Background `extraction_thread` state (`loop.zig:1414-1485`)
  extraction : ExtractionPhase := .idle

  -- Observation / specification ghost fields (NEVER alter `Policy.current` transitions!)
  userForcedEffort : Option Effort := none       -- most recent `/config reasoning <e>` (none if auto/unset)
  prevActFailedGhost : Bool := false             -- whether the immediately preceding act actually failed
  lastPreparedClient : Option ClientSnapshot := none
  lastPreparedUsedJsOverride : Bool := false
  lastSelectedRawEffort : Option Effort := none  -- pre-capability selection for non-sticky check
  lastSelectedEffectiveEffort : Option Effort := none
  lastWire : Option WireReasoning := none
  lastUiStatus : Option UiStatus := none
  firstAttemptSnapshot : Option (Option Effort × Option Nat) := none
  retryingSameAct : Bool := false
  deriving DecidableEq, Repr

/-! ## 2. Pure Helper Functions (Model, Capability, Budget, Wire) -/

def modelAllowsEffort (model : ModelKind) (e : Effort) : Bool :=
  e != .none && !(model == .deepseekV4 && (e == .medium || e == .minimal))

def normalizeEffortForModel (model : ModelKind) (effort : Option Effort) : Option Effort :=
  match effort with
  | none => none
  | some e =>
    if model == .deepseekV4 && (e == .medium || e == .minimal) then some .low
    else some e

def defaultBudgetForEffort : Policy → Option Effort → Nat
  | .current, none => 2048
  | .current, some e =>
    if e.rank ≤ 2 then 1024
    else if e.rank == 3 then 2048
    else 4096
  | .verified, none => 2048
  | .verified, some .none => 0
  | .verified, some .minimal => 1024
  | .verified, some .low => 1024
  | .verified, some .medium => 2048
  | .verified, some _ => 4096

def capThinkingBudget (maxTokens : Nat) (budget : Option Nat) : Option Nat :=
  match budget with
  | none => none
  | some b => some (min b (maxTokens * 85 / 100))

def guardReasoningMaxTokens (pol : Policy) (rmt maxTokens : Nat) (isAnthropic : Bool) : Nat :=
  if isAnthropic then
    if rmt ≥ maxTokens then
      if maxTokens > 1024 then maxTokens - 1024
      else match pol with
      | .current => if maxTokens > 1 then maxTokens - 1 else 1
      | .verified => maxTokens - 1
    else rmt
  else
    min rmt maxTokens

def validEfforts (model : ModelKind) (capOpt : Option ModelCapability) : List Effort :=
  let base := match capOpt with
    | some cap => if cap.supportedEfforts.isEmpty then Effort.nonNone else cap.supportedEfforts
    | none => Effort.nonNone
  base.filter (modelAllowsEffort model)

def minRankEffortAux (cur : Effort) : List Effort → Effort
  | [] => cur
  | e :: rest =>
    if e.rank < cur.rank then minRankEffortAux e rest else minRankEffortAux cur rest

def minRankEffort : List Effort → Option Effort
  | [] => none
  | e :: rest => some (minRankEffortAux e rest)

def maxRankEffortAux (cur : Effort) : List Effort → Effort
  | [] => cur
  | e :: rest =>
    if e.rank > cur.rank then maxRankEffortAux e rest else maxRankEffortAux cur rest

def maxRankLeEffort (es : List Effort) (target : Effort) : Option Effort :=
  match es.filter (fun e => e.rank ≤ target.rank) with
  | [] => none
  | e :: rest => some (maxRankEffortAux e rest)

def capSupportsReasoning (capOpt : Option ModelCapability) : Bool :=
  match capOpt with
  | some cap => cap.supportsReasoning
  | none => true

def capIsMandatory (capOpt : Option ModelCapability) : Bool :=
  match capOpt with
  | some cap => cap.supportsReasoning && cap.mandatory
  | none => false

/-- True when a ceiling `maxEff` can be satisfied given model/capability constraints
    (always true when reasoning is optional, or when at least one valid effort is ≤ `maxEff`). -/
def ceilingSatisfiable (model : ModelKind) (capOpt : Option ModelCapability) (maxEff : Effort) : Bool :=
  !capIsMandatory capOpt || (validEfforts model capOpt).any (fun e => e.rank ≤ maxEff.rank)

/-- `capabilities.zig:82-108` (`ModelCapability.clipEffort` in `Policy.current`). -/
def clipEffortCurrent (cap : ModelCapability) (requested : Option Effort) : Option Effort :=
  match requested with
  | some .none =>
    if cap.mandatory then some (cap.supportedEfforts.head?.getD .low)
    else some .none
  | some e =>
    if !cap.supportedEfforts.isEmpty then
      if cap.supportedEfforts.contains e then some e
      else cap.supportedEfforts.head?
    else some e
  | none =>
    if cap.mandatory then some (cap.supportedEfforts.head?.getD .low)
    else none

/-- `step.zig:161-176` (`capEffortAndBudget`). -/
def capEffortAndBudget : Policy → Option Effort → Option Nat → Option Effort → (Option Effort × Option Nat)
  | .current, effort, budget, none => (effort, budget)
  | .current, effort, budget, some maxE =>
    match effort with
    | none => (some maxE, some (min (budget.getD 2048) (defaultBudgetForEffort .current (some maxE))))
    | some curE =>
      if curE.rank ≤ maxE.rank then (some curE, budget)
      else
        let maxBud := defaultBudgetForEffort .current (some maxE)
        (some maxE, some (match budget with | some b => min b maxBud | none => maxBud))
  | .verified, effort, budget, none =>
    match effort with
    | some .none => (some .none, some 0)
    | _ => (effort, budget)
  | .verified, effort, budget, some maxE =>
    let maxBud := defaultBudgetForEffort .verified (some maxE)
    match effort with
    | none =>
      if maxE == .none then (some .none, some 0)
      else (none, budget.map (fun b => min b maxBud))
    | some curE =>
      if curE == .none || maxE == .none then (some .none, some 0)
      else if curE.rank ≤ maxE.rank then
        (some curE, budget.map (fun b => min b maxBud))
      else
        (some maxE, some (match budget with | some b => min b maxBud | none => maxBud))

/-- Budget synchronization when `Policy.verified` adjusts effort for capability/ceiling. -/
def syncBudgetVerified (best : Effort) (bud : Option Nat) (maxEff : Option Effort) : Option Nat :=
  let b1 := match bud with
    | some 0 => some (defaultBudgetForEffort .verified (some best))
    | other => other
  match maxEff with
  | none => b1
  | some m =>
    if best.rank ≤ m.rank then
      b1.map (fun x => min x (defaultBudgetForEffort .verified (some m)))
    else b1

/-- Hardened capability + model + ceiling constraint solver (`Policy.verified`). -/
def constrainEffortVerified
    (model : ModelKind)
    (capOpt : Option ModelCapability)
    (maxEff : Option Effort)
    (eff : Option Effort)
    (bud : Option Nat) : (Option Effort × Option Nat) :=
  if !capSupportsReasoning capOpt then
    (some .none, some 0)
  else
    let (e1, b1) := capEffortAndBudget .verified eff bud maxEff
    let allowed := validEfforts model capOpt
    let withinCap := match maxEff with
      | none => allowed
      | some m => allowed.filter (fun e => e.rank ≤ m.rank)
    let mandatory := capIsMandatory capOpt
    match e1 with
    | none =>
      if mandatory then
        match minRankEffort withinCap |>.orElse (fun _ => minRankEffort allowed) with
        | some best => (some best, syncBudgetVerified best b1 maxEff)
        | none => (some .none, some 0)
      else
        (none, b1)
    | some .none =>
      if mandatory then
        match minRankEffort withinCap |>.orElse (fun _ => minRankEffort allowed) with
        | some best => (some best, syncBudgetVerified best b1 maxEff)
        | none => (some .none, some 0)
      else
        (some .none, some 0)
    | some e =>
      let target := (normalizeEffortForModel model (some e)).getD e
      match maxRankLeEffort withinCap target |>.orElse (fun _ => minRankEffort withinCap) with
      | some best => (some best, syncBudgetVerified best b1 maxEff)
      | none =>
        if mandatory then
          match minRankEffort allowed with
          | some best => (some best, syncBudgetVerified best b1 maxEff)
          | none => (some .none, some 0)
        else
          (some .none, some 0)

/-- `step.zig:191-223` (`selectReasoningEffort`). -/
def selectReasoningEffort (pol : Policy) (s : SystemState) : (Option Effort × Option Nat) :=
  let raw : (Option Effort × Option Nat) :=
    match pol with
    | .current =>
      if s.lastActFailed || s.jsRetryCount > 0 || s.lastActKind == .failed then
        (some .high, some 4096)
      else if s.lastActKind == .verification_passed then
        (some .low, some 1024)
      else if s.planExecuting then
        if s.cfgEffort == some .low then
          (some .low, some (s.cfgThinkingBudget.getD 1024))
        else
          (some .low, some 1024)
      else if s.lastActKind == .exploratory then
        (some .low, some 1024)
      else if s.lastActKind == .mutation then
        if s.consecutiveMutations ≥ 2 then (some .low, some 1024)
        else (some .medium, some 2048)
      else
        let eff := s.cfgEffort.getD .medium
        (some eff, some (s.cfgThinkingBudget.getD (defaultBudgetForEffort .current (some eff))))
    | .verified =>
      -- Explicit `cfgEffort = some .none` opts out of dynamic escalation.
      if s.cfgEffort == some .none then
        (some .none, some 0)
      else if s.lastActFailed || s.jsRetryCount > 0 || s.lastActKind == .failed then
        (some .high, some 4096)
      else if s.lastActKind == .verification_passed || s.planExecuting || s.lastActKind == .exploratory ||
              (s.lastActKind == .mutation && s.consecutiveMutations ≥ 2) then
        let downEff := if s.cfgEffort == some .minimal then Effort.minimal else Effort.low
        let downBud := if s.cfgEffort == some .low || s.cfgEffort == some .minimal
                       then s.cfgThinkingBudget.getD 1024 else 1024
        (some downEff, some downBud)
      else if s.lastActKind == .mutation then
        match s.cfgEffort with
        | some .minimal => (some .minimal, some (s.cfgThinkingBudget.getD 1024))
        | some .low => (some .low, some (s.cfgThinkingBudget.getD 1024))
        | _ => (some .medium, some 2048)
      else
        let eff := s.cfgEffort.getD .medium
        (some eff, some (s.cfgThinkingBudget.getD (defaultBudgetForEffort .verified (some eff))))
  capEffortAndBudget pol raw.1 raw.2 s.cfgMaxEffort

/-- Exact wire serialization mirroring `adaptive.zig:251-297` & `protocols/{chat_completions,responses,messages}.zig`. -/
def buildWireReasoning
    (pol : Policy)
    (proto : WireProtocol)
    (param : ReasoningParamFormat)
    (model : ModelKind)
    (maxTokens : Nat)
    (disableEffort : Bool)
    (activeEffort : Option Effort)
    (activeBudget : Option Nat)
    (activeReasoningMax : Option Nat) : WireReasoning :=
  match pol with
  | .current =>
    match proto with
    | .decisions => .omitted
    | .chat_completions =>
      if disableEffort || param == .unsupported then .omitted
      else match activeReasoningMax with
      | some rmt => .nestedMaxTokens (min rmt maxTokens)
      | none =>
        match activeEffort with
        | none => .omitted
        | some .none => .omitted
        | some e =>
          match param with
          | .top_level_effort => .topLevelEffort e
          | .nested_reasoning_object => .nestedEffort e
          | .unsupported => .omitted
    | .responses =>
      let normEff := (normalizeEffortForModel model activeEffort).orElse
        (fun _ => if model == .deepseekV4 then some .low else none)
      if disableEffort || param == .unsupported then .omitted
      else match activeReasoningMax with
      | some rmt => .nestedMaxTokens (min rmt maxTokens)
      | none =>
        match normEff with
        | some .none => .omitted
        | some e => .nestedEffort e
        | none => .nestedEffort .medium   -- `responses.zig:36` fabricates "medium"!
    | .messages =>
      -- `adaptive.zig:277` & `messages.zig:116-123` (ignores `disableEffort` and `param`!)
      match activeBudget.orElse (fun _ => activeReasoningMax) with
      | some b =>
        if b ≥ 1024 then
          let effMax := if maxTokens ≤ b then b + 4096 else maxTokens
          .claudeThinking b effMax
        else .omitted
      | none => .omitted
  | .verified =>
    if disableEffort || param == .unsupported then .omitted
    else match proto with
    | .decisions => .omitted
    | .chat_completions =>
      if activeEffort == some .none then .omitted
      else match activeReasoningMax, param with
      | some rmt, .nested_reasoning_object => .nestedMaxTokens (min rmt maxTokens)
      | _, _ =>
        match activeEffort with
        | none => .omitted
        | some .none => .omitted
        | some e =>
          match param with
          | .top_level_effort => .topLevelEffort e
          | .nested_reasoning_object => .nestedEffort e
          | .unsupported => .omitted
    | .responses =>
      if activeEffort == some .none then .omitted
      else match activeReasoningMax with
      | some rmt => .nestedMaxTokens (min rmt maxTokens)
      | none =>
        match activeEffort with
        | none => .omitted
        | some .none => .omitted
        | some e => .nestedEffort e
    | .messages =>
      if activeEffort == some .none then .omitted
      else match activeBudget.orElse (fun _ => activeReasoningMax) with
      | some b =>
        let b' := min b (maxTokens * 85 / 100)
        if b' ≥ 1024 && b' < maxTokens then
          .claudeThinking b' maxTokens
        else .omitted
      | none => .omitted

/-- Models `src/ui/repl.zig:637-662` (`getReasoningInfo`). -/
def getUiStatus (pol : Policy) (s : SystemState) : UiStatus :=
  match pol with
  | .current =>
    if s.cfgDisabled then .disabled
    else if s.clientDisableEffort then .disabled
    else match s.lastEffort with
    | some e => if s.dynamicThinking then .autoActive e else .staticActive e
    | none =>
      if s.dynamicThinking then
        match s.cfgEffort with
        | some e => .autoConfigured e
        | none => .autoDynamic
      else match s.cfgEffort with
      | some e => .staticActive e
      | none =>
        match s.clientBudget.orElse (fun _ => s.cfgThinkingBudget) with
        | some b => .budgetOnly b
        | none => .none
  | .verified =>
    if s.cfgDisabled || s.clientDisableEffort || s.reasoningParam == .unsupported || !capSupportsReasoning s.cap then
      .disabled
    else match s.uiActiveEffort with
    | some e => if s.dynamicThinking then .autoActive e else .staticActive e
    | none =>
      match s.lastWire with
      | some (.claudeThinking b _) => .budgetOnly b
      | some (.nestedMaxTokens n) => .budgetOnly n
      | _ => .none

/-! ## 3. Unified Multi-Turn & Concurrent State Machine -/

def initState (pol : Policy) (cfg : SessionConfig) : SystemState :=
  let base : SystemState := {
    cfgEffort := cfg.cfgEffort
    cfgMaxEffort := cfg.cfgMaxEffort
    cfgDisabled := cfg.cfgDisabled
    cfgReasoningMaxTokens := cfg.cfgReasoningMaxTokens
    cfgThinkingBudget := cfg.cfgThinkingBudget
    cfgMaxTokens := cfg.cfgMaxTokens
    protocol := cfg.protocol
    reasoningParam := cfg.reasoningParam
    model := cfg.model
    cap := cfg.cap
    dynamicThinking := cfg.initDynamicThinking
  }
  match pol with
  | .current =>
    -- `loop.zig:532-535`: never sets `clientDisableEffort := cfg.cfgDisabled` or `clientReasoningMax`!
    if !cfg.cfgDisabled then
      { base with
        clientEffort := cfg.cfgEffort
        clientBudget := cfg.cfgThinkingBudget }
    else base
  | .verified =>
    if cfg.cfgDisabled || cfg.reasoningParam == .unsupported || !capSupportsReasoning cfg.cap then
      { base with clientDisableEffort := true }
    else
      { base with
        clientEffort := cfg.cfgEffort
        clientBudget := cfg.cfgThinkingBudget
        clientReasoningMax := cfg.cfgReasoningMaxTokens
        clientDisableEffort := false }

inductive Action where
  | startTurn
  | endTurn (spawnAsyncExtract : Bool)
  | setPlanExecuting (b : Bool)
  | userSetReasoning (cmd : UserReasoningCmd)
  | userSetDynamicThinking (enabled : Bool)
  | userSwitchBackend (proto : WireProtocol) (param : ReasoningParamFormat) (model : ModelKind) (cap : Option ModelCapability)
  | prepareAct
  | sendActRequest
  | actOutcome (out : ActOutcome)
  | extractionBegin
  | extractionFinish
  deriving DecidableEq, Repr

def finalizeBudgetVerified (s : SystemState) (bud2 : Option Nat) : Option Nat :=
  let bud3 := match bud2, s.cap.bind (·.reasoningMaxTokens) with
    | some b, some c => some (min b c)
    | b, _ => b
  capThinkingBudget s.cfgMaxTokens bud3

def finalizeRmtVerified (s : SystemState) (eff2 : Option Effort) : Option Nat :=
  let rmt0 :=
    if eff2 == some Effort.none then none
    else if s.protocol == WireProtocol.chat_completions && s.reasoningParam == ReasoningParamFormat.top_level_effort then none
    else match s.cfgReasoningMaxTokens, s.cap.bind (·.reasoningMaxTokens) with
    | some u, some c => some (min u c)
    | some u, none => some u
    | none, _ => none
  let rmtCapped := match rmt0, s.cfgMaxEffort with
    | some r, some m =>
      if s.protocol == WireProtocol.messages && ceilingSatisfiable s.model s.cap m then
        some (min r (defaultBudgetForEffort .verified (some m)))
      else some r
    | r, _ => r
  rmtCapped.map (fun r => guardReasoningMaxTokens .verified r s.cfgMaxTokens (s.protocol == WireProtocol.messages))

/-- `step.zig:289-364` (`modulateReasoningEffort`). -/
def runModulate (pol : Policy) (s : SystemState) : SystemState :=
  match pol with
  | .current =>
    if s.cfgDisabled then
      -- Early return without updating `client.*` or `uiActiveEffort`!
      { s with
        actPhase := .prepared
        lastPreparedClient := some {
          effort := s.clientEffort
          budget := s.clientBudget
          reasoningMax := s.clientReasoningMax
          disableEffort := s.clientDisableEffort
        }
        lastPreparedUsedJsOverride := false
        lastSelectedRawEffort := none
        lastSelectedEffectiveEffort := s.clientEffort }
    else
      let eff0 := s.cfgEffort
      let bud0 := s.cfgThinkingBudget
      let rmt0 := s.cfgReasoningMaxTokens
      let (eff1, bud1, pending', usedJs, rawSelected) :=
        match s.pendingJsOverride with
        | some ov =>
          (ov.effort.orElse (fun _ => eff0), ov.budgetTokens.orElse (fun _ => bud0), none, true, ov.effort)
        | none =>
          if s.dynamicThinking then
            let (de, db) := selectReasoningEffort .current s
            (de, db, none, false, de)
          else
            (eff0, bud0, none, false, eff0)
      let (eff2, rmt1) :=
        match s.cap with
        | some cap =>
          let ce := clipEffortCurrent cap eff1
          let r' := match cap.reasoningMaxTokens with
            | some crmt =>
              if rmt0.isNone || rmt0.getD 0 > crmt then some crmt else rmt0
            | none => rmt0
          (ce, r')
        | none => (eff1, rmt0)
      let eff3 := normalizeEffortForModel s.model eff2
      let rmt2 := rmt1.map (fun r => guardReasoningMaxTokens .current r s.cfgMaxTokens (s.protocol == WireProtocol.messages))
      let bud2 := capThinkingBudget s.cfgMaxTokens bud1
      let snap : ClientSnapshot := {
        effort := eff3
        budget := bud2
        reasoningMax := rmt2
        disableEffort := s.clientDisableEffort
      }
      { s with
        actPhase := .prepared
        pendingJsOverride := pending'
        lastEffort := eff3
        lastBudget := bud2
        clientEffort := eff3
        clientBudget := bud2
        clientReasoningMax := rmt2
        uiActiveEffort := eff3
        lastPreparedClient := some snap
        lastPreparedUsedJsOverride := usedJs
        lastSelectedRawEffort := rawSelected
        lastSelectedEffectiveEffort := eff3
        firstAttemptSnapshot := if !s.retryingSameAct then some (eff3, bud2) else s.firstAttemptSnapshot }
  | .verified =>
    if s.cfgDisabled || s.reasoningParam == .unsupported || !capSupportsReasoning s.cap then
      let snap : ClientSnapshot := {
        effort := none
        budget := none
        reasoningMax := none
        disableEffort := true
      }
      { s with
        actPhase := .prepared
        pendingJsOverride := none
        actRetryOverride := none
        lastEffort := none
        lastBudget := none
        clientEffort := none
        clientBudget := none
        clientReasoningMax := none
        clientDisableEffort := true
        uiActiveEffort := none
        lastPreparedClient := some snap
        lastPreparedUsedJsOverride := false
        lastSelectedRawEffort := none
        lastSelectedEffectiveEffort := some .none
        firstAttemptSnapshot := if !s.retryingSameAct then some (none, none) else s.firstAttemptSnapshot }
    else
      -- Determine retry-safe JS override (only when `dynamicThinking = true`)
      let (ovOpt, pending', retryOv') :=
        if s.retryingSameAct then
          (s.actRetryOverride, s.pendingJsOverride, s.actRetryOverride)
        else if s.dynamicThinking then
          match s.pendingJsOverride with
          | some ov => (some ov, none, some ov)
          | none => (none, none, none)
        else
          (none, none, none)
      let (eff1, bud1, usedJs, rawSelected) :=
        match ovOpt with
        | some ov =>
          let e := ov.effort.orElse (fun _ => s.cfgEffort)
          let b := ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget)
          (e, b, true, ov.effort)
        | none =>
          if s.dynamicThinking then
            let (de, db) := selectReasoningEffort .verified s
            (de, db, false, de)
          else
            match s.runtimeEffortOverride with
            | some re =>
              let rb := if re == Effort.none then some 0 else some (defaultBudgetForEffort .verified (some re))
              (some re, rb, false, some re)
            | none =>
              (s.cfgEffort, s.cfgThinkingBudget, false, s.cfgEffort)
      let (eff2, bud2) := constrainEffortVerified s.model s.cap s.cfgMaxEffort eff1 bud1
      -- Apply capability `reasoningMaxTokens` as an upper clamp ONLY (never shadows effort!).
      -- Also clamp `rmt` by `cfgMaxEffort` budget ceiling when targeting `.messages` so fallback
      -- `activeBudget.orElse activeReasoningMax` can never exceed `MINI_REASONING_MAX_EFFORT`.
      let rmt1 := finalizeRmtVerified s eff2
      let bud4 := finalizeBudgetVerified s bud2
      let wirePreview := buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens false eff2 bud4 rmt1
      let uiEff := match wirePreview with
        | .omitted => none
        | .topLevelEffort e | .nestedEffort e => some e
        | .nestedMaxTokens _ | .claudeThinking _ _ =>
          match eff2 with
          | some .none => none
          | other => other
      let snap : ClientSnapshot := {
        effort := eff2
        budget := bud4
        reasoningMax := rmt1
        disableEffort := false
      }
      { s with
        actPhase := .prepared
        pendingJsOverride := pending'
        actRetryOverride := retryOv'
        lastEffort := eff2
        lastBudget := bud4
        clientEffort := eff2
        clientBudget := bud4
        clientReasoningMax := rmt1
        clientDisableEffort := false
        uiActiveEffort := uiEff
        lastPreparedClient := some snap
        lastPreparedUsedJsOverride := usedJs
        lastSelectedRawEffort := rawSelected
        lastSelectedEffectiveEffort := eff2
        firstAttemptSnapshot := if !s.retryingSameAct then some (eff2, bud4) else s.firstAttemptSnapshot }

def step (pol : Policy) (s : SystemState) (a : Action) : Option SystemState :=
  match a with
  | .startTurn =>
    if s.inTurn then none
    else
      let base : SystemState := {
        s with
        inTurn := true
        actId := 1
        actPhase := .ready
        lastActFailed := false
        lastActKind := .none
        consecutiveMutations := 0
        jsRetryCount := 0
        prevActFailedGhost := false
        retryingSameAct := false
        firstAttemptSnapshot := none
        lastPreparedClient := none
      }
      match pol with
      | .current => some base  -- `turn.zig:70-103` does NOT clear `pendingJsOverride`!
      | .verified => some { base with pendingJsOverride := none, actRetryOverride := none }

  | .endTurn spawnAsyncExtract =>
    if !s.inTurn || s.actPhase != .ready then none
    else
      -- `loop.zig:1417`: spawning a new extraction thread joins any previous one first.
      let ext' := if spawnAsyncExtract then ExtractionPhase.spawned else s.extraction
      some { s with
        inTurn := false
        actPhase := .ready
        retryingSameAct := false
        firstAttemptSnapshot := none
        actRetryOverride := none
        extraction := ext' }

  | .setPlanExecuting b =>
    if !s.inTurn || s.actPhase != .ready || s.retryingSameAct then none
    else some { s with planExecuting := b }

  | .userSetReasoning cmd =>
    if s.inTurn then none
    else match pol, cmd with
    | .current, .auto =>
      some { s with
        dynamicThinking := true
        lastEffort := none
        clientEffort := none
        userForcedEffort := none }
    | .current, .fixed e =>
      -- `loop.zig:1198-1213`: does NOT check `cfgDisabled`, does NOT disable `dynamicThinking`,
      -- does NOT persist override into config or budget!
      some { s with
        lastEffort := some e
        clientEffort := some e
        userForcedEffort := some e }
    | .verified, .auto =>
      some { s with
        dynamicThinking := true
        runtimeEffortOverride := none
        lastEffort := none
        clientEffort := if s.cfgDisabled then none else s.cfgEffort
        userForcedEffort := none }
    | .verified, .fixed e =>
      if s.cfgDisabled then some s  -- Hard off-switch cannot be bypassed
      else
        let bud := if e == .none then some 0 else some (defaultBudgetForEffort .verified (some e))
        some { s with
          dynamicThinking := false
          runtimeEffortOverride := some e
          lastEffort := some e
          clientEffort := some e
          clientBudget := bud
          userForcedEffort := some e }

  | .userSetDynamicThinking enabled =>
    if s.inTurn then none
    else match pol with
    | .current =>
      some { s with
        dynamicThinking := enabled
        userForcedEffort := if enabled then none else s.userForcedEffort }
    | .verified =>
      some { s with
        dynamicThinking := enabled
        runtimeEffortOverride := if enabled then none else s.runtimeEffortOverride
        userForcedEffort := if enabled then none else s.userForcedEffort }

  | .userSwitchBackend proto param model cap =>
    if s.inTurn then none
    else match pol with
    | .current =>
      -- `loop.zig:1123-1175`: resets client fields (incl. `disable_reasoning_effort := false`),
      -- leaves `lastEffort` and `uiActiveEffort` stale!
      some { s with
        protocol := proto
        reasoningParam := param
        model := model
        cap := cap
        clientEffort := none
        clientBudget := none
        clientReasoningMax := none
        clientDisableEffort := false }
    | .verified =>
      let dis := s.cfgDisabled || param == .unsupported || !capSupportsReasoning cap
      some { s with
        protocol := proto
        reasoningParam := param
        model := model
        cap := cap
        lastEffort := none
        lastBudget := none
        uiActiveEffort := none
        clientEffort := if dis then none else s.runtimeEffortOverride.orElse (fun _ => s.cfgEffort)
        clientBudget := if dis then none else s.cfgThinkingBudget
        clientReasoningMax := if dis then none else s.cfgReasoningMaxTokens
        clientDisableEffort := dis }

  | .prepareAct =>
    if !s.inTurn || s.actPhase != .ready then none
    else some (runModulate pol s)

  | .sendActRequest =>
    if !s.inTurn || s.actPhase != .prepared then none
    else
      let w := buildWireReasoning pol s.protocol s.reasoningParam s.model s.cfgMaxTokens
                 s.clientDisableEffort s.clientEffort s.clientBudget s.clientReasoningMax
      let s1 := { s with actPhase := .awaitingOutcome, lastWire := some w }
      let ui := getUiStatus pol s1
      some { s1 with lastUiStatus := some ui }

  | .actOutcome out =>
    if !s.inTurn || s.actPhase != .awaitingOutcome then none
    else match out with
    | .nativeTools kind =>
      let (failed, actKind, muts) := match kind with
        | .exploratory        => (false, LastActKind.exploratory, 0)
        | .mutation           => (false, LastActKind.mutation, s.consecutiveMutations + 1)
        | .verificationPassed => (false, LastActKind.verification_passed, 0)
        | .toolError          => (true,  LastActKind.failed, 0)
      let jsRetry' := match pol with
        | .current => s.jsRetryCount               -- `execution.zig:606` NEVER resets `js_retry_count`!
        | .verified => if failed then s.jsRetryCount else 0
      some { s with
        actPhase := .ready
        actId := s.actId + 1
        lastActFailed := failed
        lastActKind := actKind
        consecutiveMutations := muts
        jsRetryCount := jsRetry'
        prevActFailedGhost := failed
        retryingSameAct := false
        firstAttemptSnapshot := none
        actRetryOverride := none }
    | .codeActSuccess ovOpt =>
      let pending' := match pol, ovOpt with
        | .current, some ov => some ov
        | .current, none => s.pendingJsOverride
        | .verified, some ov => if s.dynamicThinking && !s.cfgDisabled then some ov else none
        | .verified, none => none
      some { s with
        actPhase := .ready
        actId := s.actId + 1
        lastActFailed := false
        lastActKind := .none
        consecutiveMutations := 0
        jsRetryCount := 0
        pendingJsOverride := pending'
        prevActFailedGhost := false
        retryingSameAct := false
        firstAttemptSnapshot := none
        actRetryOverride := none }
    | .codeActScriptError ovBeforeThrow =>
      let pending' := match pol, ovBeforeThrow with
        | .current, some ov => some ov             -- `js_bindings.zig`: override survives script exception!
        | .current, none => s.pendingJsOverride
        | .verified, _ => none                     -- discard pending override from crashed script
      some { s with
        actPhase := .ready
        actId := s.actId + 1
        lastActFailed := true
        lastActKind := .failed
        consecutiveMutations := 0
        jsRetryCount := s.jsRetryCount + 1
        pendingJsOverride := pending'
        prevActFailedGhost := true
        retryingSameAct := false
        firstAttemptSnapshot := none
        actRetryOverride := none }
    | .retrySameAct =>
      some { s with
        actPhase := .ready
        retryingSameAct := true }
    | .continuationNextAct =>
      match pol with
      | .current =>
        -- `step.zig:1037, 1522`: does NOT clear `lastActFailed` or `lastActKind`!
        some { s with
          actPhase := .ready
          actId := s.actId + 1
          prevActFailedGhost := false
          retryingSameAct := false
          firstAttemptSnapshot := none
          actRetryOverride := none }
      | .verified =>
        some { s with
          actPhase := .ready
          actId := s.actId + 1
          lastActFailed := false
          lastActKind := .none
          jsRetryCount := 0
          prevActFailedGhost := false
          retryingSameAct := false
          firstAttemptSnapshot := none
          actRetryOverride := none }

  | .extractionBegin =>
    match s.extraction with
    | .spawned =>
      match pol with
      | .current =>
        -- `loop.zig:1471-1476`: mutates shared `self.backend.client` from background thread!
        let saved := ExtractionPhase.inFlight s.clientEffort s.clientBudget s.clientReasoningMax
        if !s.cfgDisabled then
          some { s with
            extraction := saved
            clientEffort := some .low
            clientBudget := some 1024 }
        else
          some { s with extraction := saved }
      | .verified =>
        -- Uses request-local override; NEVER mutates shared `self.backend.client`!
        some { s with extraction := .inFlight none none none }
    | _ => none

  | .extractionFinish =>
    match s.extraction with
    | .inFlight savedEff savedBud _ =>
      match pol with
      | .current =>
        -- `loop.zig:1477-1480`: `defer` restores stale `prev_effort` / `prev_budget`!
        some { s with
          extraction := .idle
          clientEffort := savedEff
          clientBudget := savedBud }
      | .verified =>
        some { s with extraction := .idle }
    | _ => none

/-! ## 4. Eight General, Bug-Agnostic Architectural Invariants -/

/-- Inv1: `MINI_REASONING_EFFORT_DISABLED=1` must strip ALL reasoning parameters on the wire. -/
def inv1_DisabledHardOff (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .sendActRequest =>
    if s'.cfgDisabled then s'.lastWire == some .omitted else true
  | _ => true

/-- Inv2: Operator ceiling (`MINI_REASONING_MAX_EFFORT`) and static mode (`dynamic_thinking=false`)
    must be respected on every dispatched request. -/
def wireRespectsCeiling (s : SystemState) (w : WireReasoning) : Bool :=
  match s.cfgMaxEffort with
  | none => true
  | some maxE =>
    if !ceilingSatisfiable s.model s.cap maxE then true
    else match w with
    | .omitted => true
    | .topLevelEffort e | .nestedEffort e => e.rank ≤ maxE.rank
    | .nestedMaxTokens _ => maxE != .none
    | .claudeThinking b _ =>
      maxE != .none && b ≤ defaultBudgetForEffort .verified (some maxE)

def inv2_CeilingAndStaticRespect (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .sendActRequest =>
    let ceilOk := match s'.lastWire with
      | some w => wireRespectsCeiling s' w
      | none => true
    let staticOk := if !s'.dynamicThinking then !s'.lastPreparedUsedJsOverride else true
    ceilOk && staticOk
  | _ => true

/-- Inv3: Whenever the effective requested effort is explicit `.none` (and model does not
    mandate reasoning), the wire MUST omit all reasoning/thinking fields. -/
def inv3_NoneMeansOmitted (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .sendActRequest =>
    let explicitNone :=
      (s'.lastSelectedEffectiveEffort == some .none) ||
      (!s'.dynamicThinking && !s'.cfgDisabled && s'.userForcedEffort == none && s'.cfgEffort == some .none)
    if explicitNone && !capIsMandatory s'.cap then
      s'.lastWire == some .omitted
    else true
  | _ => true

/-- Inv4: Runtime `/config reasoning <e>` command must actually take effect on the next Act
    (modulo ceiling and capability/model constraints), never silently clobbered back. -/
def inv4_RuntimeCommandHonesty (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .prepareAct =>
    match s'.userForcedEffort with
    | none => true
    | some forced =>
      if s'.cfgDisabled || s'.reasoningParam == .unsupported || !capSupportsReasoning s'.cap then true
      else if s'.lastPreparedUsedJsOverride then true
      else
        let (expectedEff, expectedBud) :=
          constrainEffortVerified s'.model s'.cap s'.cfgMaxEffort (some forced)
            (if forced == .none then some 0 else some (defaultBudgetForEffort .verified (some forced)))
        let effMatch := s'.clientEffort == expectedEff
        let budMatch :=
          if s'.protocol == .messages then
            if forced == .none && !capIsMandatory s'.cap then
              (s'.clientBudget.getD 0) < 1024
            else
              s'.clientBudget == capThinkingBudget s'.cfgMaxTokens
                (match expectedBud, s'.cap.bind (·.reasoningMaxTokens) with
                 | some b, some c => some (min b c)
                 | b, _ => b)
          else true
        effMatch && budMatch
  | _ => true

/-- Inv5: Every emitted wire payload must conform to protocol format, provider support,
    model-specific effort constraints, capability `supported_efforts`, and `max_tokens`. -/
def capAllowsEffort (capOpt : Option ModelCapability) (e : Effort) : Bool :=
  match capOpt with
  | some c => c.supportedEfforts.isEmpty || c.supportedEfforts.contains e
  | none => true

def wireConforms (s : SystemState) (w : WireReasoning) : Bool :=
  match w with
  | .omitted => true
  | .topLevelEffort e =>
    s.protocol == .chat_completions &&
    s.reasoningParam == .top_level_effort &&
    capSupportsReasoning s.cap &&
    modelAllowsEffort s.model e &&
    capAllowsEffort s.cap e
  | .nestedEffort e =>
    (s.protocol == .responses || (s.protocol == .chat_completions && s.reasoningParam == .nested_reasoning_object)) &&
    s.reasoningParam != .unsupported &&
    capSupportsReasoning s.cap &&
    modelAllowsEffort s.model e &&
    capAllowsEffort s.cap e
  | .nestedMaxTokens n =>
    (s.protocol == .responses || (s.protocol == .chat_completions && s.reasoningParam == .nested_reasoning_object)) &&
    s.reasoningParam != .unsupported &&
    capSupportsReasoning s.cap &&
    n ≤ s.cfgMaxTokens
  | .claudeThinking b effMax =>
    s.protocol == .messages &&
    s.reasoningParam != .unsupported &&
    capSupportsReasoning s.cap &&
    b ≥ 1024 && b < effMax && effMax ≤ s.cfgMaxTokens

def inv5_ModelProtocolConformance (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .sendActRequest =>
    match s'.lastWire with
    | some w => wireConforms s' w
    | none => true
  | _ => true

/-- Inv6 (ISSUE-01): Error escalation to `high` lasts 1 act only — when the immediately
    preceding act did NOT fail (`!prevActFailedGhost`), dynamic selection without JS/user/config
    high override must NOT stay stuck at `high`. -/
def inv6_NoStickyEscalation (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .prepareAct =>
    let cfgRank := (s'.cfgEffort.map Effort.rank).getD 3
    if s'.dynamicThinking && !s'.cfgDisabled && !s'.prevActFailedGhost &&
       !s'.lastPreparedUsedJsOverride && s'.userForcedEffort.isNone && cfgRank < Effort.high.rank then
      match s'.lastSelectedRawEffort with
      | some e => e.rank < Effort.high.rank
      | none => true
    else true
  | _ => true

/-- Inv7: Turn, retry, and concurrent async-extraction isolation:
    (a) Fresh turns never inherit a stale `pendingJsOverride` from a previous turn;
    (b) `sendActRequest` dispatches the exact `ClientSnapshot` written by `prepareAct`
        (no async `extraction_thread` clobbering);
    (c) Retrying the same Act (`retrySameAct`) preserves the attempt-1 effort/budget. -/
def inv7_IsolationAndAtomicity (s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .startTurn =>
    s'.pendingJsOverride.isNone
  | .sendActRequest =>
    match s'.lastPreparedClient with
    | some snap =>
      s'.clientEffort == snap.effort &&
      s'.clientBudget == snap.budget &&
      s'.clientReasoningMax == snap.reasoningMax &&
      s'.clientDisableEffort == snap.disableEffort
    | none => true
  | .prepareAct =>
    if s.retryingSameAct then
      match s.firstAttemptSnapshot with
      | some (e0, b0) => s'.clientEffort == e0 && s'.clientBudget == b0
      | none => true
    else true
  | _ => true

/-- Inv8: Observability coherence & non-shadowing:
    (a) Wire emitted ≠ `.omitted` implies UI status ≠ `.disabled`;
    (b) Wire emitted == `.omitted` implies `uiActiveEffort == none`;
    (c) In dynamic mode with `cfgReasoningMaxTokens == none`, `/models` capability
        `reasoning_max_tokens` must NOT shadow a dynamic effort into a fixed `.nestedMaxTokens`. -/
def inv8_ObservabilityCoherence (_s : SystemState) (a : Action) (s' : SystemState) : Bool :=
  match a with
  | .sendActRequest =>
    match s'.lastWire, s'.lastUiStatus with
    | some w, some ui =>
      let disOk := if w != .omitted then ui != .disabled else true
      let uiEffOk := if w == .omitted then s'.uiActiveEffort.isNone else true
      let noShadowOk :=
        if s'.dynamicThinking && s'.cfgReasoningMaxTokens.isNone then
          match w with
          | .nestedMaxTokens _ => false
          | _ => true
        else true
      disOk && uiEffOk && noShadowOk
    | _, _ => true
  | _ => true

def allInvariants : List (String × (SystemState → Action → SystemState → Bool)) := [
  ("Inv1_DisabledHardOff",          inv1_DisabledHardOff),
  ("Inv2_CeilingAndStaticRespect",  inv2_CeilingAndStaticRespect),
  ("Inv3_NoneMeansOmitted",         inv3_NoneMeansOmitted),
  ("Inv4_RuntimeCommandHonesty",    inv4_RuntimeCommandHonesty),
  ("Inv5_ModelProtocolConformance", inv5_ModelProtocolConformance),
  ("Inv6_NoStickyEscalation",       inv6_NoStickyEscalation),
  ("Inv7_IsolationAndAtomicity",    inv7_IsolationAndAtomicity),
  ("Inv8_ObservabilityCoherence",   inv8_ObservabilityCoherence)
]

/-! ## 5. Part I — Automated Discovery (Exhaustive Pipeline Scan + Multi-Turn BFS) -/

/-! ### Layer A: Exhaustive Single-Act Config × Protocol × Model × Capability Scan -/

def scanCaps : List (Option ModelCapability) := [
  none,
  some { supportsReasoning := false, mandatory := false, supportedEfforts := [], reasoningMaxTokens := none },
  some { supportsReasoning := true,  mandatory := false, supportedEfforts := [.low, .medium, .high], reasoningMaxTokens := none },
  some { supportsReasoning := true,  mandatory := false, supportedEfforts := [.high, .low], reasoningMaxTokens := none },
  some { supportsReasoning := true,  mandatory := false, supportedEfforts := [.medium, .high], reasoningMaxTokens := none },
  some { supportsReasoning := true,  mandatory := true,  supportedEfforts := [.low, .medium, .high], reasoningMaxTokens := some 4096 },
  some { supportsReasoning := true,  mandatory := false, supportedEfforts := [.low, .high], reasoningMaxTokens := some 4096 }
]

def scanConfigs : List SessionConfig :=
  let effs : List (Option Effort) := [none, some .none, some .low, some .high]
  let maxEffs : List (Option Effort) := [none, some .none, some .low, some .medium]
  let disVals : List Bool := [false, true]
  let rmts : List (Option Nat) := [none, some 4096]
  let dynVals : List Bool := [true, false]
  let protos : List (WireProtocol × ReasoningParamFormat) := [
    (.chat_completions, .top_level_effort),
    (.chat_completions, .nested_reasoning_object),
    (.chat_completions, .unsupported),
    (.responses, .top_level_effort),
    (.responses, .unsupported),
    (.messages, .top_level_effort),
    (.messages, .unsupported)
  ]
  let models : List ModelKind := [.generic, .deepseekV4]
  effs.flatMap fun ce =>
  maxEffs.flatMap fun me =>
  disVals.flatMap fun dis =>
  rmts.flatMap fun rmt =>
  dynVals.flatMap fun dyn =>
  protos.flatMap fun (proto, param) =>
  models.flatMap fun mdl =>
  scanCaps.map fun cap => {
    cfgEffort := ce
    cfgMaxEffort := me
    cfgDisabled := dis
    cfgReasoningMaxTokens := rmt
    cfgThinkingBudget := none
    cfgMaxTokens := 4096
    initDynamicThinking := dyn
    protocol := proto
    reasoningParam := param
    model := mdl
    cap := cap
  }

structure ScanSummary where
  totalConfigs : Nat
  violatedByInv : List (String × Nat × Option SessionConfig)
  deriving Repr

def runExhaustiveScan (pol : Policy) : ScanSummary := Id.run do
  let mut counts : Array (String × Nat × Option SessionConfig) :=
    allInvariants.toArray.map fun (n, _) => (n, 0, none)
  for cfg in scanConfigs do
    let s0 := initState pol cfg
    match step pol s0 .startTurn with
    | none => pure ()
    | some s1 =>
      match step pol s1 .prepareAct with
      | none => pure ()
      | some s2 =>
        match step pol s2 .sendActRequest with
        | none => pure ()
        | some s3 =>
          for idx in List.range allInvariants.length do
            let (name, pred) := allInvariants[idx]!
            let ok := pred s0 .startTurn s1 && pred s1 .prepareAct s2 && pred s2 .sendActRequest s3
            if !ok then
              let (_, c, ex) := counts[idx]!
              counts := counts.set! idx (name, c + 1, ex.orElse (fun _ => some cfg))
  return { totalConfigs := scanConfigs.length, violatedByInv := counts.toList }

/-! ### Layer B: Unified Multi-Turn & Concurrent BFS Model Checker -/

def bfsActions : List Action := [
  .prepareAct,
  .sendActRequest,
  .actOutcome (.nativeTools .exploratory),
  .actOutcome (.nativeTools .mutation),
  .actOutcome (.nativeTools .verificationPassed),
  .actOutcome (.nativeTools .toolError),
  .actOutcome (.codeActSuccess (some { effort := some .high, budgetTokens := some 8192 })),
  .actOutcome (.codeActSuccess (some { effort := some .none, budgetTokens := some 0 })),
  .actOutcome (.codeActScriptError (some { effort := some .low, budgetTokens := some 1024 })),
  .actOutcome .retrySameAct,
  .actOutcome .continuationNextAct,
  .startTurn,
  .endTurn true,
  .endTurn false,
  .extractionBegin,
  .extractionFinish,
  .userSetReasoning (.fixed .low),
  .userSetReasoning (.fixed .high),
  .userSetReasoning (.fixed .none),
  .userSetReasoning .auto,
  .userSetDynamicThinking false,
  .userSetDynamicThinking true,
  .setPlanExecuting true,
  .setPlanExecuting false
]

/-- Representative session seeds for stateful multi-turn + concurrent BFS. -/
def bfsSeeds : List (String × SessionConfig) := [
  ("default-responses", {
    cfgEffort := none, cfgMaxEffort := none, cfgDisabled := false,
    initDynamicThinking := true, protocol := .responses, reasoningParam := .top_level_effort
  }),
  ("ceiling-low-chat", {
    cfgEffort := none, cfgMaxEffort := some .low, cfgDisabled := false,
    initDynamicThinking := true, protocol := .chat_completions, reasoningParam := .top_level_effort
  }),
  ("disabled-responses", {
    cfgEffort := none, cfgMaxEffort := none, cfgDisabled := true,
    initDynamicThinking := true, protocol := .responses, reasoningParam := .top_level_effort
  }),
  ("static-claude-none", {
    cfgEffort := some .none, cfgMaxEffort := none, cfgDisabled := false,
    initDynamicThinking := false, protocol := .messages, reasoningParam := .top_level_effort,
    cap := some { supportsReasoning := true, mandatory := false, supportedEfforts := [.low, .high], reasoningMaxTokens := some 4096 }
  }),
  ("o3-cap-rmt", {
    cfgEffort := none, cfgMaxEffort := none, cfgDisabled := false,
    initDynamicThinking := true, protocol := .chat_completions, reasoningParam := .top_level_effort,
    cap := some { supportsReasoning := true, mandatory := true, supportedEfforts := [.low, .medium, .high], reasoningMaxTokens := some 4096 }
  }),
  ("deepseek-v4-unord", {
    cfgEffort := none, cfgMaxEffort := some .medium, cfgDisabled := false,
    initDynamicThinking := true, protocol := .responses, reasoningParam := .top_level_effort,
    model := .deepseekV4,
    cap := some { supportsReasoning := true, mandatory := false, supportedEfforts := [.medium, .high] }
  }),
  ("gpt4o-non-reasoning", {
    cfgEffort := none, cfgMaxEffort := none, cfgDisabled := false,
    initDynamicThinking := true, protocol := .chat_completions, reasoningParam := .top_level_effort,
    cap := some { supportsReasoning := false, mandatory := false, supportedEfforts := [] }
  }),
  ("disabled-chat", {
    cfgEffort := none, cfgMaxEffort := none, cfgDisabled := true,
    initDynamicThinking := true, protocol := .chat_completions, reasoningParam := .top_level_effort
  })
]

def stateKey (s : SystemState) : String :=
  reprStr { s with actId := min s.actId 3, consecutiveMutations := min s.consecutiveMutations 2, jsRetryCount := min s.jsRetryCount 2 }

structure BfsViolation where
  invariantName : String
  seedName : String
  traceLen : Nat
  trace : List Action
  deriving Repr

def bfsCheck (pol : Policy) (maxDepth : Nat) (maxPerLevel : Nat) : Nat × List BfsViolation := Id.run do
  let mut bestByInv : Array (Option BfsViolation) := allInvariants.toArray.map (fun _ => none)
  let mut totalExplored : Nat := 0
  for (seedName, cfg) in bfsSeeds do
    let sInit := initState pol cfg
    let mut visited : Std.HashSet String := {}
    visited := visited.insert (stateKey sInit)
    let mut frontier : Array (SystemState × List Action) := #[(sInit, [])]
    totalExplored := totalExplored + 1
    for _ in List.range maxDepth do
      if frontier.isEmpty then break
      let mut nextFrontier : Array (SystemState × List Action) := #[]
      for (st, tr) in frontier do
        for act in bfsActions do
          match step pol st act with
          | none => pure ()
          | some st' =>
            let tr' := tr ++ [act]
            for idx in List.range allInvariants.length do
              let (name, pred) := allInvariants[idx]!
              if !pred st act st' then
                let better := match bestByInv[idx]! with
                  | none => true
                  | some prev => tr'.length < prev.traceLen
                if better then
                  bestByInv := bestByInv.set! idx (some {
                    invariantName := name
                    seedName := seedName
                    traceLen := tr'.length
                    trace := tr'
                  })
            if nextFrontier.size < maxPerLevel then
              let k := stateKey st'
              if !visited.contains k then
                visited := visited.insert k
                totalExplored := totalExplored + 1
                nextFrontier := nextFrontier.push (st', tr')
      frontier := nextFrontier
  let mut out : Array BfsViolation := #[]
  for opt in bestByInv do
    if let some v := opt then out := out.push v
  return (totalExplored, out.toList)

#eval do
  for pol in [Policy.current, Policy.verified] do
    let scan := runExhaustiveScan pol
    let bad := scan.violatedByInv.filter fun (entry : String × Nat × Option SessionConfig) => entry.2.1 > 0
    IO.println s!"=== Exhaustive Pipeline Scan [{reprStr pol}] configs={scan.totalConfigs}, violated_invariants={bad.length} ==="
    for (name, cnt, _) in bad do
      IO.println s!"  - {name}: {cnt}/{scan.totalConfigs} configs violated"
    let (explored, vs) := bfsCheck pol 9 250
    IO.println s!"=== Stateful BFS [{reprStr pol}] explored={explored} states, violations={vs.length} ==="
    for v in vs do
      IO.println s!"  - {v.invariantName} [seed={v.seedName}, len={v.traceLen}]: {reprStr v.trace}"

/-! ## 6. Part II — Universal Inductive Proofs (`Policy.verified`, Unbounded Traces) -/

/-- Inductive reachability for `Policy.verified` starting from ANY arbitrary `SessionConfig`
    (arbitrary `cfgMaxTokens`, arbitrary `ModelCapability`, arbitrary `supportedEfforts`,
    arbitrary protocol/provider/model) and ANY unbounded sequence of `Action`s. -/
inductive Reachable (cfg : SessionConfig) : SystemState → Prop where
  | init : Reachable cfg (initState .verified cfg)
  | step {s s' : SystemState} {a : Action} :
      Reachable cfg s → step .verified s a = some s' → Reachable cfg s'

/-! ### Pure helper lemmas for `minRankEffort`, `maxRankLeEffort`, `capThinkingBudget`, `constrainEffortVerified` -/

private theorem minRankEffortAux_mem (cur : Effort) (es : List Effort) :
    minRankEffortAux cur es = cur ∨ minRankEffortAux cur es ∈ es := by
  induction es generalizing cur with
  | nil => exact Or.inl rfl
  | cons hd tl ih =>
    simp only [minRankEffortAux]
    split
    · rcases ih hd with h | h
      · exact Or.inr (by simp [h])
      · exact Or.inr (List.mem_cons_of_mem hd h)
    · rcases ih cur with h | h
      · exact Or.inl h
      · exact Or.inr (List.mem_cons_of_mem hd h)

private theorem minRankEffort_mem {es : List Effort} {e : Effort}
    (h : minRankEffort es = some e) : e ∈ es := by
  cases es with
  | nil => simp [minRankEffort] at h
  | cons hd tl =>
    simp only [minRankEffort, Option.some.injEq] at h
    subst h
    rcases minRankEffortAux_mem hd tl with h0 | h0
    · rw [h0]; exact List.mem_cons_self
    · exact List.mem_cons_of_mem hd h0

private theorem maxRankEffortAux_mem (cur : Effort) (es : List Effort) :
    maxRankEffortAux cur es = cur ∨ maxRankEffortAux cur es ∈ es := by
  induction es generalizing cur with
  | nil => exact Or.inl rfl
  | cons hd tl ih =>
    simp only [maxRankEffortAux]
    split
    · rcases ih hd with h | h
      · exact Or.inr (by simp [h])
      · exact Or.inr (List.mem_cons_of_mem hd h)
    · rcases ih cur with h | h
      · exact Or.inl h
      · exact Or.inr (List.mem_cons_of_mem hd h)

private theorem maxRankLeEffort_mem {es : List Effort} {target e : Effort}
    (h : maxRankLeEffort es target = some e) : e ∈ es ∧ e.rank ≤ target.rank := by
  simp only [maxRankLeEffort] at h
  cases hf : es.filter (fun x => decide (x.rank ≤ target.rank)) with
  | nil => rw [hf] at h; simp at h
  | cons hd tl =>
    rw [hf] at h
    simp only [Option.some.injEq] at h
    subst h
    have hInF : maxRankEffortAux hd tl ∈ hd :: tl := by
      rcases maxRankEffortAux_mem hd tl with h0 | h0
      · rw [h0]; exact List.mem_cons_self
      · exact List.mem_cons_of_mem hd h0
    rw [← hf] at hInF
    have hMem := List.mem_filter.mp hInF
    exact ⟨hMem.1, of_decide_eq_true hMem.2⟩


private theorem validEfforts_mem {model : ModelKind} {capOpt : Option ModelCapability} {e : Effort}
    (h : e ∈ validEfforts model capOpt) :
    modelAllowsEffort model e = true ∧ capAllowsEffort capOpt e = true := by
  simp only [validEfforts, List.mem_filter] at h
  refine ⟨h.2, ?_⟩
  cases capOpt with
  | none => rfl
  | some c =>
    dsimp only [capAllowsEffort] at h ⊢
    cases hEmpty : c.supportedEfforts.isEmpty
    · simp only [hEmpty, Bool.false_eq_true, ↓reduceIte] at h
      simp [h.1]
    · simp

private theorem capEffortAndBudget_verified_bounds
    (eff : Option Effort) (bud : Option Nat) (maxEff : Option Effort) :
    let res := capEffortAndBudget .verified eff bud maxEff
    (res.1 = some .none → res.2 = some 0) ∧
    (∀ m, maxEff = some m → m = .none → res = (some .none, some 0)) ∧
    (∀ m e, maxEff = some m → res.1 = some e → e.rank ≤ m.rank) ∧
    (∀ m b, maxEff = some m → res.2 = some b → b ≤ defaultBudgetForEffort .verified (some m)) := by
  cases maxEff with
  | none =>
    cases eff with
    | none => simp [capEffortAndBudget]
    | some e => cases e <;> simp [capEffortAndBudget]
  | some m =>
    cases eff with
    | none =>
      cases m <;> cases bud <;> simp [capEffortAndBudget, defaultBudgetForEffort] <;>
        exact Nat.min_le_right _ _
    | some e =>
      simp only [capEffortAndBudget]
      by_cases hN : (e == Effort.none || m == Effort.none) = true
      · simp only [hN, ↓reduceIte]
        refine ⟨fun _ => trivial, fun _ _ _ => trivial, ?_, ?_⟩
        · intro m' e' _ he
          injection he with he; subst he; simp [Effort.rank]
        · intro m' b _ hb
          injection hb with hb; subst hb; exact Nat.zero_le _
      · have hNf : (e == Effort.none || m == Effort.none) = false := Bool.eq_false_iff.mpr hN
        simp only [hNf, Bool.false_eq_true, ↓reduceIte]
        have hmNe : m ≠ .none := by intro hm; subst hm; simp at hNf
        have heNe : e ≠ .none := by intro he; subst he; simp at hNf
        by_cases hLe : e.rank ≤ m.rank
        · simp only [hLe, ↓reduceIte]
          refine ⟨fun h => by injection h with h; exact absurd h heNe,
                  fun _ hm hmN => by injection hm with hm; exact absurd (hm ▸ hmN) hmNe,
                  fun _ e' hm he => by injection hm with hm; injection he with he; subst hm; subst he; exact hLe,
                  fun _ b hm hb => ?_⟩
          injection hm with hm; subst hm
          cases bud with
          | none => simp at hb
          | some x =>
            simp only [Option.map_some, Option.some.injEq] at hb; subst hb
            exact Nat.min_le_right _ _
        · simp only [hLe, ↓reduceIte]
          refine ⟨fun h => by injection h with h; exact absurd h hmNe,
                  fun _ hm hmN => by injection hm with hm; exact absurd (hm ▸ hmN) hmNe,
                  fun _ e' hm he => by injection hm with hm; injection he with he; subst hm; subst he; exact Nat.le_refl _,
                  fun _ b hm hb => ?_⟩
          injection hm with hm; subst hm
          cases bud with
          | none =>
            simp only [Option.some.injEq] at hb; subst hb; exact Nat.le_refl _
          | some x =>
            simp only [Option.some.injEq] at hb; subst hb; exact Nat.min_le_right _ _

private theorem syncBudgetVerified_le_max
    (best : Effort) (bud : Option Nat) (m : Effort)
    (hLe : best.rank ≤ m.rank) :
    ∀ b, syncBudgetVerified best bud (some m) = some b →
      b ≤ defaultBudgetForEffort .verified (some m) := by
  intro b hb
  simp only [syncBudgetVerified, hLe, ↓reduceIte] at hb
  cases bud with
  | none => simp at hb
  | some x =>
    cases x with
    | zero =>
      simp only [Option.map_some, Option.some.injEq] at hb; subst hb
      exact Nat.min_le_right _ _
    | succ x' =>
      simp only [Option.map_some, Option.some.injEq] at hb; subst hb
      exact Nat.min_le_right _ _

private theorem minRankEffort_eq_none_iff {es : List Effort} :
    minRankEffort es = none ↔ es = [] := by
  cases es <;> simp [minRankEffort]

private def ConstrainPost (model : ModelKind) (capOpt : Option ModelCapability)
    (maxEff : Option Effort) (res : Option Effort × Option Nat) : Prop :=
  (capSupportsReasoning capOpt = false → res = (some Effort.none, some 0)) ∧
  (∀ e, res.1 = some e → e ≠ Effort.none →
    modelAllowsEffort model e = true ∧ capAllowsEffort capOpt e = true) ∧
  (res.1 = some Effort.none → res.2 = some 0) ∧
  (∀ m, maxEff = some m → ceilingSatisfiable model capOpt m = true →
    (m = Effort.none → res = (some Effort.none, some 0)) ∧
    (∀ e, res.1 = some e → e.rank ≤ m.rank) ∧
    (∀ b, res.2 = some b → b ≤ defaultBudgetForEffort .verified (some m)))

private theorem constrainEffortVerified_props
    (model : ModelKind) (capOpt : Option ModelCapability)
    (maxEff : Option Effort) (eff : Option Effort) (bud : Option Nat) :
    ConstrainPost model capOpt maxEff (constrainEffortVerified model capOpt maxEff eff bud) := by
  unfold constrainEffortVerified
  by_cases hSupF : capSupportsReasoning capOpt = false
  · simp only [hSupF, Bool.not_false, ↓reduceIte, ConstrainPost]
    refine ⟨fun _ => trivial, fun e he hne => by injection he with he; exact absurd he.symm hne, fun _ => trivial, ?_⟩
    intro m _ _
    refine ⟨fun _ => trivial, fun e he => by injection he with he; subst he; simp [Effort.rank],
            fun b hb => by injection hb with hb; subst hb; exact Nat.zero_le _⟩
  · have hSupT : capSupportsReasoning capOpt = true := by
      cases h : capSupportsReasoning capOpt
      · exact absurd h hSupF
      · rfl
    simp only [hSupT, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    have hCap := capEffortAndBudget_verified_bounds eff bud maxEff
    generalize hAB : capEffortAndBudget .verified eff bud maxEff = ab at hCap ⊢
    rcases ab with ⟨e1, b1⟩
    dsimp only at hCap ⊢
    generalize hWC : (match maxEff with | none => validEfforts model capOpt | some m => (validEfforts model capOpt).filter (fun e => decide (e.rank ≤ m.rank))) = withinCap
    have hFromWithin : ∀ best, best ∈ withinCap →
        ConstrainPost model capOpt maxEff (some best, syncBudgetVerified best b1 maxEff) := by
      intro best hMem
      rw [← hWC] at hMem
      have hVal : best ∈ validEfforts model capOpt := by
        cases maxEff with
        | none => exact hMem
        | some m => exact (List.mem_filter.mp hMem).1
      have hVP := validEfforts_mem hVal
      have hBestNe : best ≠ Effort.none := by
        intro h0; subst h0; simp [modelAllowsEffort] at hVP
      refine ⟨fun h => absurd h hSupF,
              fun e he _ => by injection he with he; subst he; exact hVP,
              fun h => by injection h with h; exact absurd h hBestNe, ?_⟩
      intro m hm _
      subst hm
      have hLe : best.rank ≤ m.rank := of_decide_eq_true (List.mem_filter.mp hMem).2
      have hmNe : m ≠ Effort.none := by
        intro h0; subst h0
        have : best.rank = 0 := Nat.le_zero.mp hLe
        cases best <;> simp [Effort.rank] at this hBestNe
      refine ⟨fun h0 => absurd h0 hmNe,
              fun e he => by injection he with he; subst he; exact hLe,
              syncBudgetVerified_le_max best b1 m hLe⟩
    have hNoneRes : ConstrainPost model capOpt maxEff (some Effort.none, some 0) := by
      refine ⟨fun _ => rfl, fun e he hne => by injection he with he; exact absurd he.symm hne, fun _ => rfl, ?_⟩
      intro m _ _
      exact ⟨fun _ => rfl,
             fun e he => by injection he with he; subst he; simp [Effort.rank],
             fun b hb => by injection hb with hb; subst hb; exact Nat.zero_le _⟩
    have hFromAllowedMand :
        capIsMandatory capOpt = true → withinCap = [] →
        ∀ best, best ∈ validEfforts model capOpt →
        ConstrainPost model capOpt maxEff (some best, syncBudgetVerified best b1 maxEff) := by
      intro hMand hEmpty best hVal
      have hVP := validEfforts_mem hVal
      have hBestNe : best ≠ Effort.none := by
        intro h0; subst h0; simp [modelAllowsEffort] at hVP
      refine ⟨fun h => absurd h hSupF,
              fun e he _ => by injection he with he; subst he; exact hVP,
              fun h => by injection h with h; exact absurd h hBestNe, ?_⟩
      intro m hm hSat
      subst hm
      rw [← hWC] at hEmpty
      dsimp only at hEmpty
      simp only [ceilingSatisfiable, hMand, Bool.not_true, Bool.false_or, List.any_eq_true] at hSat
      rcases hSat with ⟨x, hxMem, hxLe⟩
      have hxIn : x ∈ (validEfforts model capOpt).filter (fun e => decide (e.rank ≤ m.rank)) :=
        List.mem_filter.mpr ⟨hxMem, hxLe⟩
      rw [hEmpty] at hxIn
      simp at hxIn
    cases e1 with
    | none =>
      dsimp only
      cases hMand : capIsMandatory capOpt
      · simp only [Bool.false_eq_true, ↓reduceIte]
        refine ⟨fun h => absurd h hSupF, fun e he _ => by simp at he, fun h => by simp at h, ?_⟩
        intro m hm _
        refine ⟨fun hmN => by have := hCap.2.1 m hm hmN; simp at this,
                fun e he => by simp at he,
                fun b hb => hCap.2.2.2 m b hm hb⟩
      · simp only [↓reduceIte]
        cases hW : minRankEffort withinCap with
        | some best =>
          dsimp only [Option.orElse]
          exact hFromWithin best (minRankEffort_mem hW)
        | none =>
          dsimp only [Option.orElse]
          have hWEmpty := minRankEffort_eq_none_iff.mp hW
          cases hA : minRankEffort (validEfforts model capOpt) with
          | none => exact hNoneRes
          | some best => exact hFromAllowedMand hMand hWEmpty best (minRankEffort_mem hA)
    | some e =>
      cases e with
      | none =>
        dsimp only
        cases hMand : capIsMandatory capOpt
        · simp only [Bool.false_eq_true, ↓reduceIte]
          exact hNoneRes
        · simp only [↓reduceIte]
          cases hW : minRankEffort withinCap with
          | some best =>
            dsimp only [Option.orElse]
            exact hFromWithin best (minRankEffort_mem hW)
          | none =>
            dsimp only [Option.orElse]
            have hWEmpty := minRankEffort_eq_none_iff.mp hW
            cases hA : minRankEffort (validEfforts model capOpt) with
            | none => exact hNoneRes
            | some best => exact hFromAllowedMand hMand hWEmpty best (minRankEffort_mem hA)
      | minimal | low | medium | high | xhigh | max =>
        dsimp only
        cases hPick : maxRankLeEffort withinCap ((normalizeEffortForModel model (some _)).getD _) with
        | some best =>
          dsimp only [Option.orElse]
          exact hFromWithin best (maxRankLeEffort_mem hPick).1
        | none =>
          dsimp only [Option.orElse]
          cases hW : minRankEffort withinCap with
          | some best => exact hFromWithin best (minRankEffort_mem hW)
          | none =>
            have hWEmpty := minRankEffort_eq_none_iff.mp hW
            cases hMand : capIsMandatory capOpt
            · simp only [Bool.false_eq_true, ↓reduceIte]
              exact hNoneRes
            · simp only [↓reduceIte]
              cases hA : minRankEffort (validEfforts model capOpt) with
              | none => exact hNoneRes
              | some best => exact hFromAllowedMand hMand hWEmpty best (minRankEffort_mem hA)

private theorem guardReasoningMaxTokens_verified_le (rmt maxTokens : Nat) (isAnth : Bool) :
    guardReasoningMaxTokens .verified rmt maxTokens isAnth ≤ maxTokens := by
  simp only [guardReasoningMaxTokens]
  split
  · split
    · split <;> omega
    · omega
  · exact Nat.min_le_right _ _

private theorem guardReasoningMaxTokens_verified_le_self (rmt maxTokens : Nat) (isAnth : Bool) :
    guardReasoningMaxTokens .verified rmt maxTokens isAnth ≤ rmt := by
  simp only [guardReasoningMaxTokens]
  split
  · split
    · split <;> omega
    · omega
  · exact Nat.min_le_left _ _

private theorem selectReasoningEffort_verified_non_sticky (s : SystemState)
    (hNoFail : s.lastActFailed = false)
    (hNoRetry : s.jsRetryCount = 0)
    (hKindNotFail : s.lastActKind ≠ .failed)
    (hCfgLow : (s.cfgEffort.map Effort.rank).getD 3 < Effort.high.rank) :
    ∀ e, (selectReasoningEffort .verified s).1 = some e → e.rank < Effort.high.rank := by
  intro e he
  simp only [selectReasoningEffort] at he
  have hCond : (s.lastActFailed || decide (s.jsRetryCount > 0) || (s.lastActKind == .failed)) = false := by
    have hK : (s.lastActKind == .failed) = false := beq_false_of_ne hKindNotFail
    simp [hNoFail, hNoRetry, hK]
  have hCapLe : ∀ (rawE : Option Effort) (rawB : Option Nat),
      (∀ r, rawE = some r → r.rank < Effort.high.rank) →
      (capEffortAndBudget .verified rawE rawB s.cfgMaxEffort).1 = some e →
      e.rank < Effort.high.rank := by
    intro rawE rawB hRaw hEq
    cases hM : s.cfgMaxEffort with
    | none =>
      cases rawE with
      | none => simp [capEffortAndBudget, hM] at hEq
      | some r =>
        cases r <;> simp [capEffortAndBudget, hM] at hEq <;> subst hEq <;> exact hRaw _ rfl
    | some m =>
      cases rawE with
      | none =>
        cases m <;> simp [capEffortAndBudget, hM] at hEq
        subst hEq; simp [Effort.rank]
      | some r =>
        simp only [capEffortAndBudget, hM] at hEq
        split at hEq
        · simp only [Option.some.injEq] at hEq; subst hEq; simp [Effort.rank]
        · split at hEq
          · simp only [Option.some.injEq] at hEq; subst hEq; exact hRaw r rfl
          · simp only [Option.some.injEq] at hEq; subst hEq
            have hr := hRaw r rfl
            omega
  apply hCapLe _ _ ?_ he
  intro r hr
  split at hr
  · simp only [Option.some.injEq] at hr; subst hr; simp [Effort.rank]
  · simp only [hCond, Bool.false_eq_true, ↓reduceIte] at hr
    split at hr
    · simp only [Option.some.injEq] at hr; subst hr
      split <;> simp [Effort.rank]
    · split at hr
      · cases hCE : s.cfgEffort with
        | none => rw [hCE] at hr; simp only [Option.some.injEq] at hr; subst hr; simp [Effort.rank]
        | some ce =>
          cases ce <;> (rw [hCE] at hr; simp only [Option.some.injEq] at hr; subst hr; simp [Effort.rank])
      · simp only [Option.some.injEq] at hr; subst hr
        cases hCE : s.cfgEffort with
        | none => simp [Effort.rank]
        | some ce =>
          rw [hCE] at hCfgLow
          simpa using hCfgLow

/-! ### Pure Helper for Retry Coherence (`computeModulatePairVerified`) -/

def computeModulatePairVerified (s : SystemState) (ovOpt : Option ThinkingOverride) :
    (Option Effort × Option Nat) :=
  if s.cfgDisabled || s.reasoningParam == .unsupported || !capSupportsReasoning s.cap then
    (none, none)
  else
    let (eff1, bud1) :=
      match ovOpt with
      | some ov =>
        (ov.effort.orElse (fun _ => s.cfgEffort), ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget))
      | none =>
        if s.dynamicThinking then
          selectReasoningEffort .verified s
        else
          match s.runtimeEffortOverride with
          | some re =>
            (some re, if re == Effort.none then some 0 else some (defaultBudgetForEffort .verified (some re)))
          | none =>
            (s.cfgEffort, s.cfgThinkingBudget)
    let (eff2, bud2) := constrainEffortVerified s.model s.cap s.cfgMaxEffort eff1 bud1
    (eff2, finalizeBudgetVerified s bud2)

private theorem runModulate_verified_pair_eq (s : SystemState) :
    let m := runModulate .verified s
    let ovOpt :=
      if s.retryingSameAct then s.actRetryOverride
      else if s.dynamicThinking then s.pendingJsOverride
      else none
    (m.clientEffort, m.clientBudget) = computeModulatePairVerified s ovOpt := by
  simp only [runModulate, computeModulatePairVerified]
  by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
  · simp [hOff]
  · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
      Bool.eq_false_iff.mpr hOff
    simp only [hOffF, Bool.false_eq_true, ↓reduceIte]
    cases hRet : s.retryingSameAct <;> cases hDyn : s.dynamicThinking <;>
      cases hPend : s.pendingJsOverride <;> cases hROv : s.actRetryOverride <;>
      simp only [↓reduceIte, Bool.false_eq_true] <;>
      (try cases s.runtimeEffortOverride) <;> rfl

/-! ### Standalone Wire Safety Lemma for `buildWireReasoning .verified` -/

private theorem wireRespectsCeiling_omitted (s : SystemState) : wireRespectsCeiling s .omitted = true := by
  cases hM : s.cfgMaxEffort with
  | none => simp [wireRespectsCeiling, hM]
  | some m =>
    simp only [wireRespectsCeiling, hM]
    split <;> rfl

private theorem buildWireReasoning_verified_safe
    (s : SystemState) (eff2 : Option Effort) (bud4 rmt1 : Option Nat)
    (hParNe : s.reasoningParam ≠ .unsupported)
    (hSupT : capSupportsReasoning s.cap = true)
    (hEffValid : ∀ e, eff2 = some e → e ≠ .none →
      modelAllowsEffort s.model e = true ∧ capAllowsEffort s.cap e = true)
    (hCeilEff : ∀ m, s.cfgMaxEffort = some m → ceilingSatisfiable s.model s.cap m = true →
      (m = .none → eff2 = some .none) ∧
      (∀ e, eff2 = some e → e.rank ≤ m.rank))
    (hCeilBud : ∀ m b, s.cfgMaxEffort = some m → ceilingSatisfiable s.model s.cap m = true →
      bud4 = some b → b ≤ defaultBudgetForEffort .verified (some m))
    (hCeilRmt : ∀ m r, s.cfgMaxEffort = some m → s.protocol = .messages →
      ceilingSatisfiable s.model s.cap m = true → rmt1 = some r →
      r ≤ defaultBudgetForEffort .verified (some m)) :
    let w := buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens false eff2 bud4 rmt1
    wireRespectsCeiling s w = true ∧
    wireConforms s w = true ∧
    (eff2 = some .none → w = .omitted) ∧
    (rmt1 = none → ∀ n, w ≠ .nestedMaxTokens n) := by
  have hParB : (s.reasoningParam == .unsupported) = false := beq_false_of_ne hParNe
  have hOfNone : eff2 = some .none →
      buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens false eff2 bud4 rmt1 = .omitted := by
    intro hE2
    simp only [buildWireReasoning, Bool.false_or, hParB, Bool.false_eq_true, ↓reduceIte, hE2]
    cases s.protocol <;> simp
  refine ⟨?_, ?_, hOfNone, ?_⟩
  · -- wireRespectsCeiling
    cases hM : s.cfgMaxEffort with
    | none => simp [wireRespectsCeiling, hM]
    | some m =>
      simp only [wireRespectsCeiling, hM]
      cases hSat : ceilingSatisfiable s.model s.cap m
      · simp
      · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
        have hCE := hCeilEff m hM hSat
        by_cases hmN : m = .none
        · rw [hOfNone (hCE.1 hmN)]
        · have hmNB : (m != .none) = true := bne_iff_ne.mpr hmN
          simp only [buildWireReasoning, Bool.false_or, hParB, Bool.false_eq_true, ↓reduceIte]
          cases hProto : s.protocol
          · -- chat_completions
            by_cases hE2N : (eff2 == some .none) = true
            · simp [hE2N]
            · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
              have hChatEff :
                  (match eff2 with
                   | none => WireReasoning.omitted
                   | some .none => WireReasoning.omitted
                   | some e => match s.reasoningParam with
                     | .top_level_effort => WireReasoning.topLevelEffort e
                     | .nested_reasoning_object => WireReasoning.nestedEffort e
                     | .unsupported => WireReasoning.omitted) |> fun w0 =>
                  (match w0 with
                   | .omitted => true
                   | .topLevelEffort e | .nestedEffort e => decide (e.rank ≤ m.rank)
                   | .nestedMaxTokens _ => m != .none
                   | .claudeThinking b _ => m != .none && decide (b ≤ defaultBudgetForEffort .verified (some m))) = true := by
                cases hE2 : eff2 with
                | none => rfl
                | some e =>
                  cases e with
                  | none => rfl
                  | minimal | low | medium | high | xhigh | max =>
                    cases s.reasoningParam <;> simp [hCE.2 _ hE2]
              cases hR : rmt1 with
              | some r =>
                cases hP : s.reasoningParam with
                | nested_reasoning_object => simp [hmNB]
                | top_level_effort => simpa [hP] using hChatEff
                | unsupported => exact absurd hP hParNe
              | none => exact hChatEff
          · -- responses
            by_cases hE2N : (eff2 == some .none) = true
            · simp [hE2N]
            · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
              cases hR : rmt1 with
              | some _ => simp [hmNB]
              | none =>
                cases hE2 : eff2 with
                | none => rfl
                | some e =>
                  cases e with
                  | none => rfl
                  | minimal | low | medium | high | xhigh | max =>
                    simp [hCE.2 _ hE2]
          · -- messages
            by_cases hE2N : (eff2 == some .none) = true
            · simp [hE2N]
            · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
              cases hB4 : bud4 with
              | some b4 =>
                dsimp only [Option.orElse]
                by_cases hCond : (decide (min b4 (s.cfgMaxTokens * 85 / 100) ≥ 1024) && decide (min b4 (s.cfgMaxTokens * 85 / 100) < s.cfgMaxTokens)) = true
                · simp only [hCond, ↓reduceIte, hmNB, Bool.true_and, decide_eq_true_eq]
                  exact Nat.le_trans (Nat.min_le_left _ _) (hCeilBud m b4 hM hSat hB4)
                · simp [hCond]
              | none =>
                dsimp only [Option.orElse]
                cases hR1 : rmt1 with
                | none => rfl
                | some r =>
                  dsimp only
                  by_cases hCond : (decide (min r (s.cfgMaxTokens * 85 / 100) ≥ 1024) && decide (min r (s.cfgMaxTokens * 85 / 100) < s.cfgMaxTokens)) = true
                  · simp only [hCond, ↓reduceIte, hmNB, Bool.true_and, decide_eq_true_eq]
                    exact Nat.le_trans (Nat.min_le_left _ _) (hCeilRmt m r hM hProto hSat hR1)
                  · simp [hCond]
          · -- decisions
            rfl
  · -- wireConforms
    simp only [buildWireReasoning, Bool.false_or, hParB, Bool.false_eq_true, ↓reduceIte]
    cases hProto : s.protocol
    · -- chat_completions
      by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N, wireConforms]
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
        have hChatEffConf : ∀ (e : Option Effort), (e = eff2) →
            wireConforms s (match e with
              | none => .omitted
              | some .none => .omitted
              | some ev => match s.reasoningParam with
                | .top_level_effort => .topLevelEffort ev
                | .nested_reasoning_object => .nestedEffort ev
                | .unsupported => .omitted) = true := by
          intro e hEqE
          cases e with
          | none => rfl
          | some ev =>
            cases ev with
            | none => rfl
            | minimal | low | medium | high | xhigh | max =>
              have hp := hEffValid _ hEqE.symm (by decide)
              cases hP : s.reasoningParam <;> simp [wireConforms, hProto, hP, hSupT, hp.1, hp.2]
        cases hR : rmt1 with
        | some r =>
          cases hP : s.reasoningParam with
          | nested_reasoning_object =>
            simp [wireConforms, hProto, hP, hSupT, Nat.min_le_right]
          | top_level_effort =>
            have hc := hChatEffConf eff2 rfl
            simpa [hP] using hc
          | unsupported => exact absurd hP hParNe
        | none => exact hChatEffConf eff2 rfl
    · -- responses
      by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N, wireConforms]
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
        cases hR : rmt1 with
        | some r =>
          simp [wireConforms, hProto, hParNe, hSupT, Nat.min_le_right]
        | none =>
          cases hE2 : eff2 with
          | none => rfl
          | some e =>
            cases e with
            | none => rfl
            | minimal | low | medium | high | xhigh | max =>
              have hp := hEffValid _ hE2 (by decide)
              simp [wireConforms, hProto, hParNe, hSupT, hp.1, hp.2]
    · -- messages
      by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N, wireConforms]
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte]
        cases hBO : bud4.orElse (fun _ => rmt1) with
        | none => rfl
        | some b =>
          dsimp only
          by_cases hCond : (decide (min b (s.cfgMaxTokens * 85 / 100) ≥ 1024) && decide (min b (s.cfgMaxTokens * 85 / 100) < s.cfgMaxTokens)) = true
          · simp only [hCond, ↓reduceIte]
            simp only [Bool.and_eq_true, decide_eq_true_eq] at hCond
            simp [wireConforms, hProto, hParNe, hSupT, hCond.1, hCond.2]
          · simp [hCond, wireConforms]
    · -- decisions
      rfl
  · -- rmt1 = none → w ≠ .nestedMaxTokens n
    intro hR1 n hEq
    simp only [buildWireReasoning, Bool.false_or, hParB, Bool.false_eq_true, ↓reduceIte, hR1] at hEq
    cases hProto : s.protocol <;> rw [hProto] at hEq <;> dsimp only at hEq
    · by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N] at hEq
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte] at hEq
        cases eff2 with
        | none => simp at hEq
        | some e =>
          cases e with
          | none => simp at hEq
          | minimal | low | medium | high | xhigh | max =>
            cases hP : s.reasoningParam <;> simp [hP] at hEq
    · by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N] at hEq
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte] at hEq
        cases eff2 with
        | none => simp at hEq
        | some e => cases e <;> simp at hEq
    · by_cases hE2N : (eff2 == some .none) = true
      · simp [hE2N] at hEq
      · simp only [hE2N, Bool.false_eq_true, ↓reduceIte] at hEq
        cases bud4 with
        | none => simp at hEq
        | some b =>
          dsimp only [Option.orElse] at hEq
          split at hEq <;> simp at hEq
    · simp at hEq

/-! ### Master Inductive State Invariant (`VerifiedInv`) -/

/-- Combined inductive invariant holding across EVERY reachable state of `Policy.verified`,
    for ANY arbitrary `SessionConfig` and ANY unbounded action trace. -/
structure VerifiedInv (s : SystemState) : Prop where
  feedbackCoherent : s.prevActFailedGhost = false →
    s.lastActFailed = false ∧ s.jsRetryCount = 0 ∧ s.lastActKind ≠ .failed
  userOverrideSync : s.runtimeEffortOverride = s.userForcedEffort ∧
    (s.userForcedEffort.isSome → s.dynamicThinking = false)
  staticNoRetryOv : s.dynamicThinking = false → s.actRetryOverride = none
  outOfTurnClean : s.inTurn = false →
    s.actPhase = .ready ∧ s.retryingSameAct = false ∧ s.actRetryOverride = none ∧ s.firstAttemptSnapshot = none
  readyNoRetrySnap : s.actPhase = .ready → s.retryingSameAct = false → s.firstAttemptSnapshot = none
  preparedDisable : s.actPhase = .prepared →
    (s.cfgDisabled = true ∨ s.reasoningParam = .unsupported ∨ capSupportsReasoning s.cap = false) →
    s.clientDisableEffort = true ∧ s.clientEffort = none ∧ s.clientBudget = none ∧
    s.clientReasoningMax = none ∧ s.uiActiveEffort = none
  preparedAtomicity : s.actPhase = .prepared →
    ∃ snap, s.lastPreparedClient = some snap ∧
      s.clientEffort = snap.effort ∧
      s.clientBudget = snap.budget ∧
      s.clientReasoningMax = snap.reasoningMax ∧
      s.clientDisableEffort = snap.disableEffort
  preparedWireSafe : s.actPhase = .prepared →
    let w := buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens
               s.clientDisableEffort s.clientEffort s.clientBudget s.clientReasoningMax
    (s.cfgDisabled = true → w = .omitted) ∧
    wireRespectsCeiling s w = true ∧
    wireConforms s w = true ∧
    (s.dynamicThinking = false → s.lastPreparedUsedJsOverride = false) ∧
    (((s.lastSelectedEffectiveEffort == some .none) ||
      (!s.dynamicThinking && !s.cfgDisabled && s.userForcedEffort == none && s.cfgEffort == some .none)) = true →
      capIsMandatory s.cap = false → w = .omitted) ∧
    (w = .omitted → s.uiActiveEffort = none) ∧
    (s.dynamicThinking = true → s.cfgReasoningMaxTokens = none → ∀ n, w ≠ .nestedMaxTokens n) ∧
    (s.cfgDisabled = true ∨ s.clientDisableEffort = true ∨ s.reasoningParam = .unsupported ∨ capSupportsReasoning s.cap = false →
      w = .omitted)
  retryCoherent : ∀ e0 b0, s.firstAttemptSnapshot = some (e0, b0) →
    computeModulatePairVerified s s.actRetryOverride = (e0, b0)

private theorem runModulate_verified_wire_props (s : SystemState)
    (hSync : s.runtimeEffortOverride = s.userForcedEffort)
    (hStaticOv : s.dynamicThinking = false → s.actRetryOverride = none) :
    let s' := runModulate .verified s
    let w := buildWireReasoning .verified s'.protocol s'.reasoningParam s'.model s'.cfgMaxTokens
               s'.clientDisableEffort s'.clientEffort s'.clientBudget s'.clientReasoningMax
    (s'.cfgDisabled = true → w = .omitted) ∧
    wireRespectsCeiling s' w = true ∧
    wireConforms s' w = true ∧
    (s'.dynamicThinking = false → s'.lastPreparedUsedJsOverride = false) ∧
    (((s'.lastSelectedEffectiveEffort == some .none) ||
      (!s'.dynamicThinking && !s'.cfgDisabled && s'.userForcedEffort == none && s'.cfgEffort == some .none)) = true →
      capIsMandatory s'.cap = false → w = .omitted) ∧
    (w = .omitted → s'.uiActiveEffort = none) ∧
    (s'.dynamicThinking = true → s'.cfgReasoningMaxTokens = none → ∀ n, w ≠ .nestedMaxTokens n) ∧
    (s'.cfgDisabled = true ∨ s'.clientDisableEffort = true ∨ s'.reasoningParam = .unsupported ∨ capSupportsReasoning s'.cap = false →
      w = .omitted) := by
  simp only [runModulate]
  by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
  · simp only [hOff, ↓reduceIte, buildWireReasoning, Bool.true_or]
    refine ⟨fun _ => trivial, wireRespectsCeiling_omitted _, rfl, fun _ => trivial, fun _ _ => trivial, fun _ => trivial,
            fun _ _ _ h => by simp at h, fun _ => trivial⟩
  · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
      Bool.eq_false_iff.mpr hOff
    simp only [hOffF, Bool.false_eq_true, ↓reduceIte]
    have hDisF : s.cfgDisabled = false := by cases h : s.cfgDisabled <;> simp_all
    have hParNe : s.reasoningParam ≠ .unsupported := by intro h; simp [h] at hOffF
    have hSupT : capSupportsReasoning s.cap = true := by cases h : capSupportsReasoning s.cap <;> simp_all
    -- Define the intermediate let-values cleanly via `generalize`
    have hOvNone : s.dynamicThinking = false →
        (if s.retryingSameAct = true then (s.actRetryOverride, s.pendingJsOverride, s.actRetryOverride)
         else if s.dynamicThinking = true then
           match s.pendingJsOverride with
           | some ov => (some ov, none, some ov)
           | none => (none, none, none)
         else (none, none, none)).1 = none := by
      intro hDynF; split
      · exact hStaticOv hDynF
      · simp [hDynF]
    generalize hOv : (if s.retryingSameAct = true then (s.actRetryOverride, s.pendingJsOverride, s.actRetryOverride)
                      else if s.dynamicThinking = true then
                        match s.pendingJsOverride with
                        | some ov => (some ov, none, some ov)
                        | none => (none, none, none)
                      else (none, none, none)) = ovTup at hOvNone ⊢
    rcases ovTup with ⟨ovOpt, pending', retryOv'⟩
    dsimp only at hOvNone ⊢
    have hUsedJsStatic : s.dynamicThinking = false →
        (match ovOpt with
         | some ov => (ov.effort.orElse (fun _ => s.cfgEffort), ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget), true, ov.effort)
         | none =>
           if s.dynamicThinking = true then
             let x := selectReasoningEffort .verified s
             (x.1, x.2, false, x.1)
           else
             match s.runtimeEffortOverride with
             | some re => (some re, if (re == Effort.none) = true then some 0 else some (defaultBudgetForEffort .verified (some re)), false, some re)
             | none => (s.cfgEffort, s.cfgThinkingBudget, false, s.cfgEffort)).2.2.1 = false := by
      intro hDynF; rw [hOvNone hDynF]; simp only [hDynF, Bool.false_eq_true, ↓reduceIte]
      cases s.runtimeEffortOverride <;> rfl
    have hEff1StaticNone : s.dynamicThinking = false → s.userForcedEffort = none → s.cfgEffort = some .none →
        (match ovOpt with
         | some ov => (ov.effort.orElse (fun _ => s.cfgEffort), ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget), true, ov.effort)
         | none =>
           if s.dynamicThinking = true then
             let x := selectReasoningEffort .verified s
             (x.1, x.2, false, x.1)
           else
             match s.runtimeEffortOverride with
             | some re => (some re, if (re == Effort.none) = true then some 0 else some (defaultBudgetForEffort .verified (some re)), false, some re)
             | none => (s.cfgEffort, s.cfgThinkingBudget, false, s.cfgEffort)).1 = some .none := by
      intro hDynF hUF hCE; rw [hOvNone hDynF]; simp only [hDynF, Bool.false_eq_true, ↓reduceIte]
      rw [hSync.trans hUF, hCE]
    generalize hSel : (match ovOpt with
         | some ov => (ov.effort.orElse (fun _ => s.cfgEffort), ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget), true, ov.effort)
         | none =>
           if s.dynamicThinking = true then
             let x := selectReasoningEffort .verified s
             (x.1, x.2, false, x.1)
           else
             match s.runtimeEffortOverride with
             | some re => (some re, if (re == Effort.none) = true then some 0 else some (defaultBudgetForEffort .verified (some re)), false, some re)
             | none => (s.cfgEffort, s.cfgThinkingBudget, false, s.cfgEffort)) = selTup at hUsedJsStatic hEff1StaticNone ⊢
    rcases selTup with ⟨eff1, bud1, usedJs, rawSel⟩
    dsimp only at hUsedJsStatic hEff1StaticNone ⊢
    have hCProps := constrainEffortVerified_props s.model s.cap s.cfgMaxEffort eff1 bud1
    have hEff2NoneOfEff1 : eff1 = some .none → capIsMandatory s.cap = false →
        (constrainEffortVerified s.model s.cap s.cfgMaxEffort eff1 bud1).1 = some .none := by
      intro hE1 hMandF; subst hE1
      simp only [constrainEffortVerified, hSupT, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      cases s.cfgMaxEffort <;> simp [capEffortAndBudget, hMandF]
    generalize hCE : constrainEffortVerified s.model s.cap s.cfgMaxEffort eff1 bud1 = cTup at hCProps hEff2NoneOfEff1 ⊢
    rcases cTup with ⟨eff2, bud2⟩
    dsimp only at hCProps hEff2NoneOfEff1 ⊢
    -- Pure lemmas on `finalizeBudgetVerified` and `finalizeRmtVerified`
    have hCeilBud : ∀ m b, s.cfgMaxEffort = some m → ceilingSatisfiable s.model s.cap m = true →
        finalizeBudgetVerified s bud2 = some b → b ≤ defaultBudgetForEffort .verified (some m) := by
      intro m b hM hSat hb4
      have hMC := hCProps.2.2.2 m hM hSat
      unfold finalizeBudgetVerified at hb4
      cases hB2 : bud2 with
      | none => simp [hB2, capThinkingBudget] at hb4
      | some b2 =>
        have hLe2 := hMC.2.2 b2 hB2
        cases hCR : s.cap.bind (·.reasoningMaxTokens) with
        | none =>
          simp only [hB2, hCR, capThinkingBudget, Option.some.injEq] at hb4; subst hb4
          exact Nat.le_trans (Nat.min_le_left _ _) hLe2
        | some c =>
          simp only [hB2, hCR, capThinkingBudget, Option.some.injEq] at hb4; subst hb4
          exact Nat.le_trans (Nat.min_le_left _ _) (Nat.le_trans (Nat.min_le_left _ _) hLe2)
    have hCeilRmt : ∀ m r, s.cfgMaxEffort = some m → s.protocol = .messages →
        ceilingSatisfiable s.model s.cap m = true → finalizeRmtVerified s eff2 = some r →
        r ≤ defaultBudgetForEffort .verified (some m) := by
      intro m r hM hProto hSat hr
      unfold finalizeRmtVerified at hr
      generalize hR0Eq : (if (eff2 == some Effort.none) = true then none
                   else if (s.protocol == WireProtocol.chat_completions && (s.reasoningParam == ReasoningParamFormat.top_level_effort)) = true then none
                   else match s.cfgReasoningMaxTokens, s.cap.bind (·.reasoningMaxTokens) with
                   | some u, some c => some (min u c)
                   | some u, none => some u
                   | none, _ => none) = r0Opt at hr
      cases r0Opt with
      | none => simp at hr
      | some r0 =>
        simp only [hM, hProto, beq_self_eq_true, hSat, Bool.and_self, ↓reduceIte, Option.map_some, Option.some.injEq] at hr
        subst hr
        exact Nat.le_trans (guardReasoningMaxTokens_verified_le_self _ _ _) (Nat.min_le_right _ _)
    have hWire := buildWireReasoning_verified_safe s eff2 (finalizeBudgetVerified s bud2) (finalizeRmtVerified s eff2) hParNe hSupT hCProps.2.1
      (fun m hm hSat => ⟨fun hmN => congrArg Prod.fst ((hCProps.2.2.2 m hm hSat).1 hmN), (hCProps.2.2.2 m hm hSat).2.1⟩)
      hCeilBud hCeilRmt
    have hRmtNoneOfCfg : s.cfgReasoningMaxTokens = none → finalizeRmtVerified s eff2 = none := by
      intro h
      simp [finalizeRmtVerified, h]
    refine ⟨fun hD => by rw [hDisF] at hD; contradiction,
            ?_,
            ?_,
            hUsedJsStatic,
            ?_,
            ?_,
            fun _ hCfgRmt => hWire.2.2.2 (hRmtNoneOfCfg hCfgRmt),
            ?_⟩
    · simpa only [wireRespectsCeiling] using hWire.1
    · simpa only [wireConforms] using hWire.2.1
    · intro hCond hMandF
      simp only [Bool.or_eq_true] at hCond
      rcases hCond with hE2 | hStat
      · exact hWire.2.2.1 (eq_of_beq hE2)
      · simp only [Bool.and_eq_true, Bool.not_eq_true'] at hStat
        rcases hStat with ⟨⟨⟨hDynF, _⟩, hUF⟩, hCE⟩
        exact hWire.2.2.1 (hEff2NoneOfEff1 (hEff1StaticNone hDynF (eq_of_beq hUF) (eq_of_beq hCE)) hMandF)
    · intro hWOmit
      rw [hWOmit]
    · intro hAny
      rcases hAny with hD | hCD | hP | hS
      · rw [hDisF] at hD; contradiction
      · contradiction
      · exact absurd hP hParNe
      · rw [hSupT] at hS; contradiction

/-! ### Master Structural Induction Theorem (`reachable_verified_inv`) -/

theorem reachable_verified_inv {cfg : SessionConfig} {s : SystemState}
    (hReach : Reachable cfg s) : VerifiedInv s := by
  induction hReach with
  | init =>
    simp only [initState]
    split <;>
    exact {
      feedbackCoherent := fun _ => ⟨rfl, rfl, by simp⟩
      userOverrideSync := ⟨rfl, fun h => by simp at h⟩
      staticNoRetryOv := fun _ => rfl
      outOfTurnClean := fun _ => ⟨rfl, rfl, rfl, rfl⟩
      readyNoRetrySnap := fun _ _ => rfl
      preparedDisable := fun h _ => by simp at h
      preparedAtomicity := fun h => by simp at h
      preparedWireSafe := fun h => by simp at h
      retryCoherent := fun _ _ h => by simp at h
    }
  | @step s s' a _ hStep ih =>
    cases a with
    | startTurn =>
      simp only [step] at hStep
      cases hIn : s.inTurn
      · rw [hIn] at hStep; simp only [Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        exact {
          feedbackCoherent := fun _ => ⟨rfl, rfl, by simp⟩
          userOverrideSync := ih.userOverrideSync
          staticNoRetryOv := fun _ => rfl
          outOfTurnClean := fun h => by simp at h
          readyNoRetrySnap := fun _ _ => rfl
          preparedDisable := fun h _ => by simp at h
          preparedAtomicity := fun h => by simp at h
          preparedWireSafe := fun h => by simp at h
          retryCoherent := fun _ _ h => by simp at h
        }
      · rw [hIn] at hStep; simp at hStep
    | endTurn spawnExt =>
      simp only [step] at hStep
      by_cases hG : (!s.inTurn || (s.actPhase != .ready)) = true
      · simp [hG] at hStep
      · have hGF : (!s.inTurn || (s.actPhase != .ready)) = false := Bool.eq_false_iff.mpr hG
        simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        exact {
          feedbackCoherent := ih.feedbackCoherent
          userOverrideSync := ih.userOverrideSync
          staticNoRetryOv := fun _ => rfl
          outOfTurnClean := fun _ => ⟨rfl, rfl, rfl, rfl⟩
          readyNoRetrySnap := fun _ _ => rfl
          preparedDisable := fun h _ => by simp at h
          preparedAtomicity := fun h => by simp at h
          preparedWireSafe := fun h => by simp at h
          retryCoherent := fun _ _ h => by simp at h
        }
    | setPlanExecuting b =>
      simp only [step] at hStep
      by_cases hG : (!s.inTurn || (s.actPhase != .ready) || s.retryingSameAct) = true
      · simp [hG] at hStep
      · have hGF : (!s.inTurn || (s.actPhase != .ready) || s.retryingSameAct) = false := Bool.eq_false_iff.mpr hG
        simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        have hReady : s.actPhase = .ready := by cases hP : s.actPhase <;> simp_all
        have hNotRet : s.retryingSameAct = false := by cases hR : s.retryingSameAct <;> simp_all
        have hNoSnap : s.firstAttemptSnapshot = none := ih.readyNoRetrySnap hReady hNotRet
        exact {
          feedbackCoherent := ih.feedbackCoherent
          userOverrideSync := ih.userOverrideSync
          staticNoRetryOv := ih.staticNoRetryOv
          outOfTurnClean := ih.outOfTurnClean
          readyNoRetrySnap := ih.readyNoRetrySnap
          preparedDisable := fun h _ => by simp [hReady] at h
          preparedAtomicity := fun h => by simp [hReady] at h
          preparedWireSafe := fun h => by simp [hReady] at h
          retryCoherent := fun _ _ h => by simp [hNoSnap] at h
        }
    | userSetReasoning cmd =>
      simp only [step] at hStep
      cases hIn : s.inTurn
      · have hClean := ih.outOfTurnClean hIn
        rw [hIn] at hStep; simp only [Bool.false_eq_true, ↓reduceIte] at hStep
        cases cmd with
        | auto =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := ih.feedbackCoherent
            userOverrideSync := ⟨rfl, fun h => by simp at h⟩
            staticNoRetryOv := fun _ => hClean.2.2.1
            outOfTurnClean := fun _ => hClean
            readyNoRetrySnap := fun _ _ => hClean.2.2.2
            preparedDisable := fun h _ => by simp [hClean.1] at h
            preparedAtomicity := fun h => by simp [hClean.1] at h
            preparedWireSafe := fun h => by simp [hClean.1] at h
            retryCoherent := fun _ _ h => by simp [hClean.2.2.2] at h
          }
        | fixed e =>
          dsimp only at hStep
          by_cases hDis : s.cfgDisabled = true
          · simp only [hDis, ↓reduceIte, Option.some.injEq] at hStep; subst hStep; exact ih
          · have hDisF : s.cfgDisabled = false := Bool.eq_false_iff.mpr hDis
            simp only [hDisF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
            exact {
              feedbackCoherent := ih.feedbackCoherent
              userOverrideSync := ⟨rfl, fun _ => rfl⟩
              staticNoRetryOv := fun _ => hClean.2.2.1
              outOfTurnClean := fun _ => hClean
              readyNoRetrySnap := fun _ _ => hClean.2.2.2
              preparedDisable := fun h _ => by simp [hClean.1] at h
              preparedAtomicity := fun h => by simp [hClean.1] at h
              preparedWireSafe := fun h => by simp [hClean.1] at h
              retryCoherent := fun _ _ h => by simp [hClean.2.2.2] at h
            }
      · rw [hIn] at hStep; simp at hStep
    | userSetDynamicThinking enabled =>
      simp only [step] at hStep
      cases hIn : s.inTurn
      · have hClean := ih.outOfTurnClean hIn
        rw [hIn] at hStep; simp only [Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        exact {
          feedbackCoherent := ih.feedbackCoherent
          userOverrideSync := by
            cases enabled
            · exact ⟨ih.userOverrideSync.1, fun _ => rfl⟩
            · exact ⟨rfl, fun h => by simp at h⟩
          staticNoRetryOv := fun _ => hClean.2.2.1
          outOfTurnClean := fun _ => hClean
          readyNoRetrySnap := fun _ _ => hClean.2.2.2
          preparedDisable := fun h _ => by simp [hClean.1] at h
          preparedAtomicity := fun h => by simp [hClean.1] at h
          preparedWireSafe := fun h => by simp [hClean.1] at h
          retryCoherent := fun _ _ h => by simp [hClean.2.2.2] at h
        }
      · rw [hIn] at hStep; simp at hStep
    | userSwitchBackend proto param model cap =>
      simp only [step] at hStep
      cases hIn : s.inTurn
      · have hClean := ih.outOfTurnClean hIn
        rw [hIn] at hStep; simp only [Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        exact {
          feedbackCoherent := ih.feedbackCoherent
          userOverrideSync := ih.userOverrideSync
          staticNoRetryOv := fun _ => hClean.2.2.1
          outOfTurnClean := fun _ => hClean
          readyNoRetrySnap := fun _ _ => hClean.2.2.2
          preparedDisable := fun h _ => by simp [hClean.1] at h
          preparedAtomicity := fun h => by simp [hClean.1] at h
          preparedWireSafe := fun h => by simp [hClean.1] at h
          retryCoherent := fun _ _ h => by simp [hClean.2.2.2] at h
        }
      · rw [hIn] at hStep; simp at hStep
    | prepareAct =>
      simp only [step] at hStep
      by_cases hG : (!s.inTurn || (s.actPhase != .ready)) = true
      · simp [hG] at hStep
      · have hGF : (!s.inTurn || (s.actPhase != .ready)) = false := Bool.eq_false_iff.mpr hG
        simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        have hInT : s.inTurn = true := by cases hI : s.inTurn <;> simp_all
        have hWProps := runModulate_verified_wire_props s ih.userOverrideSync.1 ih.staticNoRetryOv
        have hPairEq := runModulate_verified_pair_eq s
        have hModFields : ∀ ov, computeModulatePairVerified (runModulate .verified s) ov = computeModulatePairVerified s ov := by
          intro ov
          simp only [runModulate]
          by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
          · simp [hOff, computeModulatePairVerified]
          · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
              Bool.eq_false_iff.mpr hOff
            simp [hOffF, computeModulatePairVerified, selectReasoningEffort, finalizeBudgetVerified]
        exact {
          feedbackCoherent := by
            simp only [runModulate]; split <;> exact ih.feedbackCoherent
          userOverrideSync := by
            simp only [runModulate]; split <;> exact ih.userOverrideSync
          staticNoRetryOv := by
            intro hDyn
            by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
            · simp [runModulate, hOff]
            · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
                Bool.eq_false_iff.mpr hOff
              simp only [runModulate, hOffF, Bool.false_eq_true, ↓reduceIte] at hDyn ⊢
              cases hRet : s.retryingSameAct
              · simp [hDyn]
              · simp only [↓reduceIte]
                exact ih.staticNoRetryOv hDyn
          outOfTurnClean := by
            simp only [runModulate]; split <;> intro h <;> simp [hInT] at h
          readyNoRetrySnap := by
            simp only [runModulate]; split <;> intro h _ <;> simp at h
          preparedDisable := by
            intro _ hAny
            have hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true := by
              by_cases hC : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
              · exact hC
              · exfalso
                have hCF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
                  Bool.eq_false_iff.mpr hC
                simp only [runModulate, hCF, Bool.false_eq_true, ↓reduceIte] at hAny
                rcases hAny with h1 | h2 | h3 <;> simp_all
            simp [runModulate, hOff]
          preparedAtomicity := by
            intro _
            simp only [runModulate]
            split
            · exact ⟨_, rfl, rfl, rfl, rfl, rfl⟩
            · exact ⟨_, rfl, rfl, rfl, rfl, rfl⟩
          preparedWireSafe := fun _ => hWProps
          retryCoherent := by
            intro e0 b0 hSnap
            rw [hModFields]
            by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
            · simp only [runModulate, hOff, ↓reduceIte] at hSnap ⊢
              cases hRet : s.retryingSameAct
              · simp only [hRet, Bool.not_false, ↓reduceIte, Option.some.injEq, Prod.mk.injEq] at hSnap
                rcases hSnap with ⟨rfl, rfl⟩
                simp [computeModulatePairVerified, hOff]
              · simp only [hRet, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hSnap
                have := ih.retryCoherent e0 b0 hSnap
                simp [computeModulatePairVerified, hOff] at this ⊢
                exact this
            · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
                Bool.eq_false_iff.mpr hOff
              cases hRet : s.retryingSameAct
              · have hOvEq : (runModulate .verified s).actRetryOverride =
                    (if s.dynamicThinking then s.pendingJsOverride else none) := by
                  simp only [runModulate, hOffF, Bool.false_eq_true, ↓reduceIte, hRet]
                  cases s.dynamicThinking <;> cases s.pendingJsOverride <;> rfl
                have hSnapEq : (runModulate .verified s).firstAttemptSnapshot =
                    some ((runModulate .verified s).clientEffort, (runModulate .verified s).clientBudget) := by
                  simp [runModulate, hOffF, hRet]
                rw [hSnapEq] at hSnap
                simp only [Option.some.injEq, Prod.mk.injEq] at hSnap
                rcases hSnap with ⟨rfl, rfl⟩
                rw [hOvEq]
                simpa [hRet] using hPairEq.symm
              · have hOvEq : (runModulate .verified s).actRetryOverride = s.actRetryOverride := by
                  simp [runModulate, hOffF, hRet]
                have hSnapEq : (runModulate .verified s).firstAttemptSnapshot = s.firstAttemptSnapshot := by
                  simp [runModulate, hOffF, hRet]
                rw [hSnapEq] at hSnap
                rw [hOvEq]
                exact ih.retryCoherent e0 b0 hSnap
        }
    | sendActRequest =>
      simp only [step] at hStep
      by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
      · simp [hG] at hStep
      · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
        simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
        have hInT : s.inTurn = true := by cases hI : s.inTurn <;> simp_all
        exact {
          feedbackCoherent := ih.feedbackCoherent
          userOverrideSync := ih.userOverrideSync
          staticNoRetryOv := ih.staticNoRetryOv
          outOfTurnClean := fun h => by simp [hInT] at h
          readyNoRetrySnap := fun h _ => by simp at h
          preparedDisable := fun h _ => by simp at h
          preparedAtomicity := fun h => by simp at h
          preparedWireSafe := fun h => by simp at h
          retryCoherent := ih.retryCoherent
        }
    | actOutcome out =>
      simp only [step] at hStep
      by_cases hG : (!s.inTurn || (s.actPhase != .awaitingOutcome)) = true
      · simp [hG] at hStep
      · have hGF : (!s.inTurn || (s.actPhase != .awaitingOutcome)) = false := Bool.eq_false_iff.mpr hG
        simp only [hGF, Bool.false_eq_true, ↓reduceIte] at hStep
        have hInT : s.inTurn = true := by cases hI : s.inTurn <;> simp_all
        cases out with
        | nativeTools kind =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := by
              cases kind
              · intro _; exact ⟨rfl, rfl, by simp⟩
              · intro _; exact ⟨rfl, rfl, by simp⟩
              · intro _; exact ⟨rfl, rfl, by simp⟩
              · intro h; simp at h
            userOverrideSync := ih.userOverrideSync
            staticNoRetryOv := fun _ => rfl
            outOfTurnClean := fun h => by simp [hInT] at h
            readyNoRetrySnap := fun _ _ => rfl
            preparedDisable := fun h _ => by simp at h
            preparedAtomicity := fun h => by simp at h
            preparedWireSafe := fun h => by simp at h
            retryCoherent := fun _ _ h => by simp at h
          }
        | codeActSuccess ovOpt =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := fun _ => ⟨rfl, rfl, by simp⟩
            userOverrideSync := ih.userOverrideSync
            staticNoRetryOv := fun _ => rfl
            outOfTurnClean := fun h => by simp [hInT] at h
            readyNoRetrySnap := fun _ _ => rfl
            preparedDisable := fun h _ => by simp at h
            preparedAtomicity := fun h => by simp at h
            preparedWireSafe := fun h => by simp at h
            retryCoherent := fun _ _ h => by simp at h
          }
        | codeActScriptError ovBeforeThrow =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := fun h => by simp at h
            userOverrideSync := ih.userOverrideSync
            staticNoRetryOv := fun _ => rfl
            outOfTurnClean := fun h => by simp [hInT] at h
            readyNoRetrySnap := fun _ _ => rfl
            preparedDisable := fun h _ => by simp at h
            preparedAtomicity := fun h => by simp at h
            preparedWireSafe := fun h => by simp at h
            retryCoherent := fun _ _ h => by simp at h
          }
        | retrySameAct =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := ih.feedbackCoherent
            userOverrideSync := ih.userOverrideSync
            staticNoRetryOv := ih.staticNoRetryOv
            outOfTurnClean := fun h => by simp [hInT] at h
            readyNoRetrySnap := fun _ h => by simp at h
            preparedDisable := fun h _ => by simp at h
            preparedAtomicity := fun h => by simp at h
            preparedWireSafe := fun h => by simp at h
            retryCoherent := ih.retryCoherent
          }
        | continuationNextAct =>
          simp only [Option.some.injEq] at hStep; subst hStep
          exact {
            feedbackCoherent := fun _ => ⟨rfl, rfl, by simp⟩
            userOverrideSync := ih.userOverrideSync
            staticNoRetryOv := fun _ => rfl
            outOfTurnClean := fun h => by simp [hInT] at h
            readyNoRetrySnap := fun _ _ => rfl
            preparedDisable := fun h _ => by simp at h
            preparedAtomicity := fun h => by simp at h
            preparedWireSafe := fun h => by simp at h
            retryCoherent := fun _ _ h => by simp at h
          }
    | extractionBegin =>
      simp only [step] at hStep
      cases hExt : s.extraction <;> rw [hExt] at hStep <;> simp at hStep
      subst hStep
      exact {
        feedbackCoherent := ih.feedbackCoherent
        userOverrideSync := ih.userOverrideSync
        staticNoRetryOv := ih.staticNoRetryOv
        outOfTurnClean := ih.outOfTurnClean
        readyNoRetrySnap := ih.readyNoRetrySnap
        preparedDisable := ih.preparedDisable
        preparedAtomicity := ih.preparedAtomicity
        preparedWireSafe := ih.preparedWireSafe
        retryCoherent := ih.retryCoherent
      }
    | extractionFinish =>
      simp only [step] at hStep
      cases hExt : s.extraction <;> rw [hExt] at hStep <;> simp at hStep
      subst hStep
      exact {
        feedbackCoherent := ih.feedbackCoherent
        userOverrideSync := ih.userOverrideSync
        staticNoRetryOv := ih.staticNoRetryOv
        outOfTurnClean := ih.outOfTurnClean
        readyNoRetrySnap := ih.readyNoRetrySnap
        preparedDisable := ih.preparedDisable
        preparedAtomicity := ih.preparedAtomicity
        preparedWireSafe := ih.preparedWireSafe
        retryCoherent := ih.retryCoherent
      }

/-! ## 7. Universal Architectural Theorems (All 8 Invariants Proved over Unbounded Traces) -/

/-- Theorem 1 (`Inv1_DisabledHardOff`): For ANY config and ANY reachable state,
    `MINI_REASONING_EFFORT_DISABLED=1` guarantees `.omitted` on the wire. -/
theorem verified_inv1_disabled_hard_off {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv1_DisabledHardOff s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
    have hSafe := hInv.preparedWireSafe hPrep
    simp only [inv1_DisabledHardOff]
    split
    · rename_i hDis
      simp [hSafe.1 hDis]
    · rfl

/-- Theorem 2 (`Inv2_CeilingAndStaticRespect`): For ANY config and ANY reachable state,
    `MINI_REASONING_MAX_EFFORT` and `dynamic_thinking = false` are universally enforced. -/
theorem verified_inv2_ceiling_and_static {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv2_CeilingAndStaticRespect s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
    have hSafe := hInv.preparedWireSafe hPrep
    simp only [inv2_CeilingAndStaticRespect, Bool.and_eq_true]
    refine ⟨hSafe.2.1, ?_⟩
    cases hDyn : s.dynamicThinking
    · simp [hSafe.2.2.2.1 hDyn]
    · simp

/-- Theorem 3 (`Inv3_NoneMeansOmitted`): For ANY config and ANY reachable state,
    explicit `"none"` omits all reasoning/thinking wire fields whenever non-mandatory. -/
theorem verified_inv3_none_means_omitted {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv3_NoneMeansOmitted s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
    have hSafe := hInv.preparedWireSafe hPrep
    simp only [inv3_NoneMeansOmitted]
    split
    · rename_i hCond
      simp only [Bool.and_eq_true, Bool.not_eq_true'] at hCond
      simp [hSafe.2.2.2.2.1 hCond.1 hCond.2]
    · rfl

/-- Theorem 4 (`Inv4_RuntimeCommandHonesty`): For ANY config and ANY reachable state,
    runtime `/config reasoning <e>` takes effect honestly on the next Act. -/
theorem verified_inv4_runtime_command_honesty {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv4_RuntimeCommandHonesty s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .ready)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .ready)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    simp only [inv4_RuntimeCommandHonesty]
    cases hUF : s.userForcedEffort with
    | none =>
      by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
      · simp [runModulate, hOff, hUF]
      · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
          Bool.eq_false_iff.mpr hOff
        simp [runModulate, hOffF, hUF]
    | some forced =>
      have hDynF : s.dynamicThinking = false := hInv.userOverrideSync.2 (by simp [hUF])
      have hRO : s.runtimeEffortOverride = some forced := hInv.userOverrideSync.1.trans hUF
      have hNoRetOv : s.actRetryOverride = none := hInv.staticNoRetryOv hDynF
      by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
      · simp [runModulate, hOff, hUF]
      · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
          Bool.eq_false_iff.mpr hOff
        simp only [runModulate, hOffF, Bool.false_eq_true, ↓reduceIte, hUF, hDynF, hRO]
        rw [hNoRetOv]
        have hOvSplit : (if s.retryingSameAct = true then ((none : Option ThinkingOverride), s.pendingJsOverride, (none : Option ThinkingOverride)) else ((none : Option ThinkingOverride), (none : Option ThinkingOverride), (none : Option ThinkingOverride))).1 = none := by
          split <;> rfl
        have hPair :
            (match (if s.retryingSameAct = true then ((none : Option ThinkingOverride), s.pendingJsOverride, (none : Option ThinkingOverride)) else ((none : Option ThinkingOverride), (none : Option ThinkingOverride), (none : Option ThinkingOverride))).1 with
             | some ov => (ov.effort.orElse (fun _ => s.cfgEffort), ov.budgetTokens.orElse (fun _ => s.cfgThinkingBudget), true, ov.effort)
             | none => (some forced, if (forced == Effort.none) = true then some 0 else some (defaultBudgetForEffort .verified (some forced)), false, some forced)) =
            (some forced, if (forced == Effort.none) = true then some 0 else some (defaultBudgetForEffort .verified (some forced)), false, some forced) := by
          rw [hOvSplit]
        simp only [hPair, Bool.false_eq_true, ↓reduceIte, beq_self_eq_true, Bool.true_and]
        cases hProto : s.protocol <;> try rfl
        simp only [beq_self_eq_true, ↓reduceIte]
        split
        · rename_i hFN
          simp only [Bool.and_eq_true, Bool.not_eq_true'] at hFN
          have hF : forced = .none := eq_of_beq hFN.1
          subst hF
          have hSupT : capSupportsReasoning s.cap = true := by cases h : capSupportsReasoning s.cap <;> simp_all
          have hE2N : (constrainEffortVerified s.model s.cap s.cfgMaxEffort (some .none) (some 0)) = (some .none, some 0) := by
            simp only [constrainEffortVerified, hSupT, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
            cases s.cfgMaxEffort <;> simp [capEffortAndBudget, hFN.2]
          simp [finalizeBudgetVerified, hE2N, capThinkingBudget]
          cases s.cap.bind (·.reasoningMaxTokens) <;> simp
        · simp [finalizeBudgetVerified]

/-- Theorem 5 (`Inv5_ModelProtocolConformance`): For ANY config and ANY reachable state,
    every wire payload conforms to protocol, provider support, model rules, capability, and `max_tokens`. -/
theorem verified_inv5_model_protocol_conformance {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv5_ModelProtocolConformance s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
    exact (hInv.preparedWireSafe hPrep).2.2.1

/-- Theorem 6 (`Inv6_NoStickyEscalation`, ISSUE-01): For ANY config and ANY reachable state,
    a recovered error never leaves dynamic reasoning stuck at `.high`. -/
theorem verified_inv6_no_sticky_escalation {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv6_NoStickyEscalation s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .ready)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .ready)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    simp only [inv6_NoStickyEscalation]
    by_cases hOff : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
    · simp only [runModulate, hOff, ↓reduceIte]
      split <;> rfl
    · have hOffF : (s.cfgDisabled || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false :=
        Bool.eq_false_iff.mpr hOff
      simp only [runModulate, hOffF, Bool.false_eq_true, ↓reduceIte]
      generalize hOv : (if s.retryingSameAct = true then (s.actRetryOverride, s.pendingJsOverride, s.actRetryOverride)
                        else if s.dynamicThinking = true then
                          match s.pendingJsOverride with
                          | some ov => (some ov, none, some ov)
                          | none => (none, none, none)
                        else (none, none, none)) = ovTup
      rcases ovTup with ⟨ovOpt, pending', retryOv'⟩
      cases ovOpt with
      | some ov =>
        simp
      | none =>
        cases hDyn : s.dynamicThinking
        · simp
        · simp only [↓reduceIte, Bool.true_and, Bool.not_false, Bool.and_true]
          by_cases hCond : (!s.cfgDisabled && !s.prevActFailedGhost && s.userForcedEffort.isNone &&
              decide ((s.cfgEffort.map Effort.rank).getD 3 < Effort.high.rank)) = true
          · simp only [hCond, ↓reduceIte]
            simp only [Bool.and_eq_true, Bool.not_eq_true', Option.isNone_iff_eq_none, decide_eq_true_eq] at hCond
            have hPrevF : s.prevActFailedGhost = false := hCond.1.1.2
            have hCfgLt : (s.cfgEffort.map Effort.rank).getD 3 < Effort.high.rank := hCond.2
            have hFB := hInv.feedbackCoherent hPrevF
            cases hSel : (selectReasoningEffort .verified s).1 with
            | none => rfl
            | some e =>
              simp only [decide_eq_true_eq]
              exact selectReasoningEffort_verified_non_sticky s hFB.1 hFB.2.1 hFB.2.2 hCfgLt e hSel
          · have hCondF : (!s.cfgDisabled && !s.prevActFailedGhost && s.userForcedEffort.isNone &&
                decide ((s.cfgEffort.map Effort.rank).getD 3 < Effort.high.rank)) = false :=
              Bool.eq_false_iff.mpr hCond
            simp only [hCondF, Bool.false_eq_true, ↓reduceIte]

/-- Theorem 7 (`Inv7_IsolationAndAtomicity`): For ANY config and ANY reachable state,
    turns never leak `mini.setThinking`, retries preserve attempt-1 effort/budget, and
    background async memory extraction NEVER clobbers the main Act's client state. -/
theorem verified_inv7_isolation_and_atomicity {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv7_IsolationAndAtomicity s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  · -- startTurn
    simp only [step] at hStep
    cases hIn : s.inTurn
    · rw [hIn] at hStep; simp only [Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
      rfl
    · rw [hIn] at hStep; simp at hStep
  · -- prepareAct (retry preservation)
    simp only [step] at hStep
    by_cases hG : (!s.inTurn || (s.actPhase != .ready)) = true
    · simp [hG] at hStep
    · have hGF : (!s.inTurn || (s.actPhase != .ready)) = false := Bool.eq_false_iff.mpr hG
      simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
      simp only [inv7_IsolationAndAtomicity]
      cases hRet : s.retryingSameAct
      · rfl
      · simp only [↓reduceIte]
        cases hSnap : s.firstAttemptSnapshot with
        | none => rfl
        | some p =>
          rcases p with ⟨e0, b0⟩
          have hCoh := hInv.retryCoherent e0 b0 hSnap
          have hPair := runModulate_verified_pair_eq s
          simp only [hRet, ↓reduceIte] at hPair
          rw [hCoh] at hPair
          have hE : (runModulate .verified s).clientEffort = e0 := congrArg Prod.fst hPair
          have hB : (runModulate .verified s).clientBudget = b0 := congrArg Prod.snd hPair
          simp [hE, hB]
  · -- sendActRequest (async extraction atomicity)
    simp only [step] at hStep
    by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
    · simp [hG] at hStep
    · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
      simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
      have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
      rcases hInv.preparedAtomicity hPrep with ⟨snap, hSnap, hE, hB, hR, hD⟩
      simp [inv7_IsolationAndAtomicity, hSnap, hE, hB, hR, hD]

/-- Theorem 8 (`Inv8_ObservabilityCoherence`): For ANY config and ANY reachable state,
    UI never contradicts wire status, never advertises an effort on omitted wire payloads,
    and `/models` `reasoning_max_tokens` never shadows dynamic effort modulation. -/
theorem verified_inv8_observability_coherence {cfg : SessionConfig} {s s' : SystemState} {a : Action}
    (hReach : Reachable cfg s) (hStep : step .verified s a = some s') :
    inv8_ObservabilityCoherence s a s' = true := by
  have hInv := reachable_verified_inv hReach
  cases a <;> try rfl
  simp only [step] at hStep
  by_cases hG : (!s.inTurn || (s.actPhase != .prepared)) = true
  · simp [hG] at hStep
  · have hGF : (!s.inTurn || (s.actPhase != .prepared)) = false := Bool.eq_false_iff.mpr hG
    simp only [hGF, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hStep; subst hStep
    have hPrep : s.actPhase = .prepared := by cases hP : s.actPhase <;> simp_all
    have hSafe := hInv.preparedWireSafe hPrep
    simp only [inv8_ObservabilityCoherence, Bool.and_eq_true]
    refine ⟨⟨?_, ?_⟩, ?_⟩
    · -- w ≠ .omitted → ui ≠ .disabled
      split
      · rename_i hWNe
        have hWNe' : buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens
            s.clientDisableEffort s.clientEffort s.clientBudget s.clientReasoningMax ≠ .omitted :=
          bne_iff_ne.mp hWNe
        have hNoOff : (s.cfgDisabled || s.clientDisableEffort || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = false := by
          by_cases hC : (s.cfgDisabled || s.clientDisableEffort || (s.reasoningParam == .unsupported) || !capSupportsReasoning s.cap) = true
          · exfalso
            apply hWNe'
            apply hSafe.2.2.2.2.2.2.2
            simp only [Bool.or_eq_true, beq_iff_eq, Bool.not_eq_true'] at hC
            rcases hC with ((h1 | h2) | h3) | h4
            · exact Or.inl h1
            · exact Or.inr (Or.inl h2)
            · exact Or.inr (Or.inr (Or.inl h3))
            · exact Or.inr (Or.inr (Or.inr h4))
          · exact Bool.eq_false_iff.mpr hC
        simp only [getUiStatus, hNoOff, Bool.false_eq_true, ↓reduceIte]
        cases s.uiActiveEffort
        · cases hW : buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens
              s.clientDisableEffort s.clientEffort s.clientBudget s.clientReasoningMax <;> rfl
        · cases s.dynamicThinking <;> rfl
      · rfl
    · -- w == .omitted → uiActiveEffort == none
      split
      · rename_i hWOmit
        have hUi := hSafe.2.2.2.2.2.1 (eq_of_beq hWOmit)
        simp [hUi]
      · rfl
    · -- dynamicThinking ∧ cfgReasoningMaxTokens == none → w ≠ .nestedMaxTokens
      split
      · rename_i hDR
        simp only [Option.isNone_iff_eq_none] at hDR
        have hNoSh := hSafe.2.2.2.2.2.2.1 hDR.1 hDR.2
        cases hW : buildWireReasoning .verified s.protocol s.reasoningParam s.model s.cfgMaxTokens
            s.clientDisableEffort s.clientEffort s.clientBudget s.clientReasoningMax with
        | nestedMaxTokens n => exact absurd hW (hNoSh n)
        | _ => rfl
      · rfl

/-! ## 8. Axiom Audit (Standard core Lean axioms only; zero `sorryAx`, zero `Lean.ofReduceBool`) -/

#print axioms reachable_verified_inv
#print axioms verified_inv1_disabled_hard_off
#print axioms verified_inv2_ceiling_and_static
#print axioms verified_inv3_none_means_omitted
#print axioms verified_inv4_runtime_command_honesty
#print axioms verified_inv5_model_protocol_conformance
#print axioms verified_inv6_no_sticky_escalation
#print axioms verified_inv7_isolation_and_atomicity
#print axioms verified_inv8_observability_coherence

end ReasoningEffortModel
