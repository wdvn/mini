/-
  Formal model of mini's watchdog / force-kill signalling paths, used to find
  every way a watchdog kill can hit **mini itself** (self-process / self-group)
  and to verify a replacement signalling discipline that provably cannot.

  Source paths modelled (wdvn/mini):

    * `process_manager.signalProcessGroup(pid, sig)` — `kill(-pid)` with a
      `kill(pid)` fallback; the only rejection is `pid ≤ 0`.
      Callers: `killAllTrackedProcesses` (watchdog escalation + SIGTERM
      `escalateIfOverdue`), `ProcessManager.killJob`, `abortManaged`.
      Registry slots are cleared only when the owner reaps/unregisters, so a
      slot can hold a *stale* pid, and Linux recycles pids.
    * `bash.interruptCurrent` / `bash.forceKillCurrent` — same shape over the
      atomic `g_active_pid`, again only `pid > 0`.
    * `registry.interruptActiveMcp` / `forceKillActiveMcp` and
      `mcp.McpServer.shutdown` — `kill(-pid)` / `kill(pid)` over `child_pid`.
      NOTE: MCP children are spawned WITHOUT `pgid = 0` (plain
      `std.process.spawn`), so they inherit mini's process group: there is no
      group `-child_pid`, and the effective target is really just the pid.
    * `process_manager.runGuardian` signal handler — `kill(0, 9)` then
      `_exit`: deliberately signals the guardian's *own* group, safe for the
      parent only because `setpgid(0, 0)` succeeded first.
    * The shell-level ancestor of all of these (`pkill -f PATTERN` from a bash
      tool call) — pattern matching over command lines, which by construction
      also matches the *caller's own* shell.

  POSIX `kill(2)` semantics modelled:

    * `kill(pid, s)` with `pid > 0`   → exactly that process;
    * `kill(-pgid, s)` (prefix `-`)   → every process in group `pgid`;
    * `kill(0, s)`                    → every process in the caller's group.

  The model keeps the three target shapes as three separate recipient
  predicates, so no `if`-chain rewriting is needed and each hazard is named:

    * `hitsPid w t`    : `kill(t)` hits mini            ⇔ `t = selfPid`
    * `hitsGroup w g`  : `kill(-g)` hits mini           ⇔ `selfPgid = g`
      (using `Valid` — i.e. `pgidOf selfPid = selfPgid`)
    * `hitsCallerGroup w` : `kill(0)` hits mini, always.

  Layers:

    1. Old paths: concrete witnesses where each shape hits self.
    2. Replacement candidates compared on (safe ∧ complete):
         - `guardedGroupRet` / `guardedPidFallback`  ← recommended
         - `pidOnly`      : guarded pid signal only (MCP's effective semantics)
         - `strictLeader` : guarded + `getpgid(pid) = pid` re-check
         - `memberList`   : signal an enumerated list (pidfd/cgroup sweep)
         - `cooperative`  : never signal (safe, incomplete by design)

  Run: `lean docs/verification/WatchdogSelfKill.lean`
  Expected: only `#print axioms` lines, all "does not depend on any axioms"
  (or only `propext` / `Quot.sound`). No `sorryAx`.
-/

namespace WatchdogSelfKill

/-! ## World and the three recipient shapes -/

/-- A snapshot of the process table relevant to one kill decision. -/
structure World where
  /-- mini's own pid. -/
  selfPid : Int
  /-- mini's own process-group id (`getpgrp()` at kill time). -/
  selfPgid : Int
  /-- pid → its process-group id (`getpgid(pid)`). -/
  pgidOf : Int → Int
  /-- Live pids in the snapshot (mini included). -/
  members : List Int

/-- Facts settled facts about the snapshot. `selfPgidOf` is the assumption the
    guard depends on: the `selfPgid` it compares against is the group the
    snapshot reports for mini. -/
structure Valid (w : World) : Prop where
  selfMem : w.selfPid ∈ w.members
  selfPgidOf : w.pgidOf w.selfPid = w.selfPgid

/-- Recipients of `kill(-g)`: everything whose group is `g`. -/
def recipientsGroup (w : World) (g : Int) : List Int :=
  w.members.filter (fun p => w.pgidOf p == g)

/-- Recipients of `kill(t)` with `t > 0`. -/
def recipientsPid (w : World) (t : Int) : List Int :=
  w.members.filter (fun p => p == t)

/-- `kill(t)` (plain pid target) reaches mini. -/
def hitsPid (w : World) (t : Int) : Prop :=
  w.selfPid ∈ recipientsPid w t

/-- `kill(-g)` (group target) reaches mini. -/
def hitsGroup (w : World) (g : Int) : Prop :=
  w.selfPid ∈ recipientsGroup w g

/-- `kill(0)` (caller's own group) reaches mini. -/
def hitsCallerGroup (w : World) : Prop :=
  w.selfPid ∈ recipientsGroup w w.selfPgid

/-! ## Exact characterisations (no `if`-chains, no hidden cases) -/

theorem hitsPid_iff (w : World) (h : Valid w) (t : Int) :
    hitsPid w t ↔ t = w.selfPid := by
  constructor
  · intro hh
    unfold hitsPid recipientsPid at hh
    have hb := (List.mem_filter.mp hh).2
    have : w.selfPid = t := by simpa using hb
    exact this.symm
  · intro ht
    unfold hitsPid recipientsPid
    subst ht
    exact List.mem_filter.mpr ⟨h.selfMem, by simp⟩

theorem hitsGroup_iff (w : World) (hg : Valid w) (g : Int) :
    hitsGroup w g ↔ g = w.selfPgid := by
  constructor
  · intro hh
    unfold hitsGroup recipientsGroup at hh
    have hb := (List.mem_filter.mp hh).2
    have : w.pgidOf w.selfPid = g := by simpa using hb
    rw [hg.selfPgidOf] at this
    exact this.symm
  · intro hgb
    unfold hitsGroup recipientsGroup
    subst hgb
    exact List.mem_filter.mpr ⟨hg.selfMem, by simp [hg.selfPgidOf]⟩

/-- `kill(0)` always reaches mini — the guardian's handler is only safe for
    the *parent* because the guardian moved itself into another group. -/
theorem hitsCallerGroup_always (w : World) (hg : Valid w) : hitsCallerGroup w := by
  unfold hitsCallerGroup recipientsGroup
  exact List.mem_filter.mpr ⟨hg.selfMem, by simp [hg.selfPgidOf]⟩

/-! ## Old paths: witnesses where self is hit -/

/-- `signalProcessGroup` / `forceKillCurrent` / MCP interrupt: `kill(-pid)`,
    fallback `kill(pid)`. Only rejection: `pid ≤ 0`. -/
def oldGroupKill (pid : Int) : Option Int :=
  if pid > 0 then some (-pid) else none

/-- Fallback recipient when the group signal fails (ESRCH — group leader
    already exited, or MCP child has no group of its own). -/
def oldGroupKillFallback (pid : Int) : Option Int :=
  if pid > 0 then some pid else none

/-- `pkill -f PATTERN`: recipients are fuzzy cmdline matches; by construction
    the caller's own shell matches too. Modelled as: any member may be hit. -/
def patternKill (w : World) : List Int := w.members

theorem pattern_kill_can_hit_self (w : World) (h : Valid w) :
    w.selfPid ∈ patternKill w := h.selfMem

/-- Witness 1 — **group suicide via stale pid**: a stale or recycled registry
    slot whose pid equals mini's group id. `kill(-p)` hits mini even though
    `p ≠ selfPid`. (For a session-launched mini, `selfPgid = selfPid`, so
    this includes `p = selfPid`.) -/
theorem old_group_hits_self_when_pid_is_selfPgid
    (w : World) (h : Valid w) : hitsGroup w w.selfPgid :=
  (hitsGroup_iff w h w.selfPgid).mpr rfl

/-- Witness 2 — **pid suicide via stale pid**: the fallback (and the MCP
    interrupt path) signals `pid` directly; a stale slot holding mini's own
    pid is direct suicide. This is the `pkill`-class bug in syscall form. -/
theorem old_pid_hits_self_when_pid_is_selfPid
    (w : World) (h : Valid w) : hitsPid w w.selfPid :=
  (hitsPid_iff w h w.selfPid).mpr rfl

/-- Witness 3 — **guardian `kill(0)`** hits the guardian's own group, hence
    anyone sharing it. Safe for the parent iff the parent's group differs. -/
theorem guardian_kill0_parent_safe
    (w : World) (parentPid : Int)
    (hpg : w.pgidOf parentPid ≠ w.selfPgid) :
    parentPid ∉ recipientsGroup w w.selfPgid := by
  intro hmem2
  unfold recipientsGroup at hmem2
  have hb := (List.mem_filter.mp hmem2).2
  have : w.pgidOf parentPid = w.selfPgid := by simpa using hb
  exact hpg this

/-! ## Replacement candidates -/

/-- The guard: a positive pid that is neither mini nor mini's group. The
    second clause protects the *group* signal, the first the *pid* fallback —
    both are needed, as the two witnesses above show. -/
def Guard (w : World) (pid : Int) : Prop :=
  pid > 0 ∧ pid ≠ w.selfPid ∧ pid ≠ w.selfPgid

/-- Recommended: guarded group signal, same shape as today. -/
def guardedGroupTarget (w : World) (pid : Int) : Option Int :=
  if pid > 0 ∧ pid ≠ w.selfPid ∧ pid ≠ w.selfPgid then some (0 - pid) else none

/-- Recommended: guarded pid fallback (only used when the group signal
    reports ESRCH). -/
def guardedPidFallback (w : World) (pid : Int) : Option Int :=
  if pid > 0 ∧ pid ≠ w.selfPid ∧ pid ≠ w.selfPgid then some pid else none

/-- Variant: pid only — MCP's effective semantics today. -/
def pidOnlyTarget (w : World) (pid : Int) : Option Int :=
  if pid > 0 ∧ pid ≠ w.selfPid ∧ pid ≠ w.selfPgid then some pid else none

/-- Variant: strict leader — re-verify `getpgid(pid) = pid` before signalling. -/
def strictLeaderTarget (w : World) (pid : Int) : Option Int :=
  if pid > 0 ∧ pid ≠ w.selfPid ∧ pid ≠ w.selfPgid ∧ w.pgidOf pid = pid
    then some (0 - pid) else none

/-- Variant: never signal (cooperative interrupt only). -/
def cooperativeTarget : Option Int := none

/-- Variant: signal an enumerated member list individually. -/
def memberListTarget (targets : List Int) : List Int := targets

/-! ### Safety of every signalling variant -/

theorem guarded_group_safe (w : World) (h : Valid w) (pid : Int)
    (hg : Guard w pid) : ¬ hitsGroup w pid := by
  intro hh
  have : pid = w.selfPgid := (hitsGroup_iff w h pid).mp hh
  exact hg.2.2 this

theorem guarded_pid_safe (w : World) (h : Valid w) (pid : Int)
    (hg : Guard w pid) : ¬ hitsPid w pid := by
  intro hh
  have : pid = w.selfPid := (hitsPid_iff w h pid).mp hh
  exact hg.2.1 this

theorem pid_only_safe (w : World) (h : Valid w) (pid : Int)
    (hg : Guard w pid) : ¬ hitsPid w pid := guarded_pid_safe w h pid hg

theorem strict_leader_safe (w : World) (h : Valid w) (pid : Int)
    (hg : Guard w pid) : ¬ hitsGroup w pid :=
  guarded_group_safe w h pid hg

/-- Member-list safety holds iff self is not enumerated: the discipline is
    "enumerate from the tracked registry, never from a cmdline pattern, and
    drop `selfPid` defensively". -/
theorem member_list_safe (w : World) (targets : List Int)
    (hself : w.selfPid ∉ targets) :
    w.selfPid ∉ memberListTarget targets := hself

theorem cooperative_safe : cooperativeTarget = none := rfl

/-! ### Completeness: genuine targets are still reached -/

/-- A *genuine* managed target: a live child that leads its own dedicated
    group (`pgidOf pid = pid`, what `spawnManaged`'s `pgid = 0` arranges),
    distinct from mini and from mini's group. -/
def Genuine (w : World) (pid : Int) : Prop :=
  pid ∈ w.members ∧ w.pgidOf pid = pid ∧ Guard w pid

theorem group_reaches_members (w : World) (pid : Int)
    (m : Int) (hmem : m ∈ w.members) (hmp : w.pgidOf m = pid) :
    m ∈ recipientsGroup w pid := by
  refine List.mem_filter.mpr ⟨hmem, ?_⟩
  show (w.pgidOf m == pid) = true
  rw [hmp]; simp

theorem guarded_fires_on_genuine (w : World) (pid : Int) (hg : Genuine w pid) :
    guardedGroupTarget w pid = some (0 - pid) := by
  unfold guardedGroupTarget
  rw [if_pos ⟨hg.2.2.1, hg.2.2.2.1, hg.2.2.2.2⟩]

theorem guarded_refuses_self (w : World) :
    guardedGroupTarget w w.selfPid = none ∧ guardedGroupTarget w w.selfPgid = none := by
  have h1 : ¬ (w.selfPid > 0 ∧ w.selfPid ≠ w.selfPid ∧ w.selfPid ≠ w.selfPgid) := by
    intro h; exact h.2.1 rfl
  have h2 : ¬ (w.selfPgid > 0 ∧ w.selfPgid ≠ w.selfPid ∧ w.selfPgid ≠ w.selfPgid) := by
    intro h; exact h.2.2 rfl
  exact ⟨by unfold guardedGroupTarget; rw [if_neg h1],
         by unfold guardedGroupTarget; rw [if_neg h2]⟩

/-- `pidOnly` is safe but *incomplete*: a grandchild in the target's group is
    not a recipient. For MCP children that costs nothing (no dedicated group
    exists), but using pid-only for `spawnManaged` shells would leak
    grandchildren. -/
theorem pid_only_incomplete (w : World) (pid grandchild : Int)
    (hne : grandchild ≠ pid) :
    grandchild ∉ recipientsPid w pid := by
  intro hh
  unfold recipientsPid at hh
  have hb := (List.mem_filter.mp hh).2
  have : grandchild = pid := by simpa using hb
  exact hne this

/-- `strictLeader` is safe but *incomplete* when the leader already exited
    while its group members survive (the classic "shell died, `sleep`
    grandchild still running" background-job case): the re-check fails, the
    variant refuses, and the grandchild survives. -/
theorem strict_leader_incomplete (w : World) (pid grandchild : Int)
    (hdead : w.pgidOf pid ≠ pid)
    (hmem : grandchild ∈ w.members) (hmp : w.pgidOf grandchild = pid) :
    strictLeaderTarget w pid = none ∧ grandchild ∈ recipientsGroup w pid := by
  constructor
  · unfold strictLeaderTarget
    rw [if_neg (by simp [hdead])]
  · exact group_reaches_members w pid grandchild hmem hmp

/-- Member-list completeness is a proof obligation on the *enumerator*
    (it must cover the group), not on the signaller. -/
theorem member_list_complete (targets : List Int) (m : Int)
    (h : m ∈ targets) : m ∈ memberListTarget targets := h

/-! ### Finite exhaustive cross-check (belt & braces) -/

/-- Arithmetic core of the two hit shapes. -/
def groupHit (selfPgid target : Int) : Bool := decide (target = selfPgid)
def pidHit (selfPid target : Int) : Bool := decide (target = selfPid)

def smallPids : List Int := [1, 2, 3, 4, 5, 6]

def smallTriples : List (Int × Int × Int) :=
  smallPids.flatMap (fun a => smallPids.flatMap (fun b =>
    smallPids.map (fun c => (a, b, c))))

/-- The old guard (`pid > 0` only) admits self-hitting triples. -/
def oldAdmitsSelfHit : Bool :=
  smallTriples.any (fun (sp, sg, t) => groupHit sg t || pidHit sp t)

/-- The replacement guard accepts *iff* neither hit shape occurs. -/
def guardMatchesHits : Bool :=
  smallTriples.all (fun (sp, sg, t) =>
    ((t != sp && t != sg) == (!groupHit sg t && !pidHit sp t)))

theorem finite_old_admits_self_hit : oldAdmitsSelfHit = true := by decide

theorem finite_guard_exact : guardMatchesHits = true := by decide

/-! ## Verdict -/

/-- The recommended replacement is safe (both the group signal and the pid
    fallback) **and** complete (fires on, and reaches every member of, every
    genuine managed group). -/
theorem guarded_safe_and_complete (w : World) (h : Valid w) (pid : Int)
    (hg : Genuine w pid) :
    guardedGroupTarget w pid = some (0 - pid) ∧
    (∀ m ∈ w.members, w.pgidOf m = pid → m ∈ recipientsGroup w pid) ∧
    ¬ hitsGroup w pid ∧ ¬ hitsPid w pid := by
  refine ⟨guarded_fires_on_genuine w pid hg, ?_,
    guarded_group_safe w h pid hg.2.2, guarded_pid_safe w h pid hg.2.2⟩
  intro m hm hmp
  exact group_reaches_members w pid m hm hmp

#print axioms hitsPid_iff
#print axioms hitsGroup_iff
#print axioms old_group_hits_self_when_pid_is_selfPgid
#print axioms old_pid_hits_self_when_pid_is_selfPid
#print axioms pattern_kill_can_hit_self
#print axioms guardian_kill0_parent_safe
#print axioms guarded_safe_and_complete
#print axioms pid_only_incomplete
#print axioms strict_leader_incomplete
#print axioms finite_guard_exact

end WatchdogSelfKill
