//! prompts/plan.zig — Structured planning prompts and advisories.
//!
//! Includes plan drift detection feedback, progress checkpoints,
//! step enforcement, and plan dispatch review templates.

// ---------------------------------------------------------------------------
// Plan wire format (D1)
// ---------------------------------------------------------------------------

/// Wire format the model must emit for `plan/parser.zig:parsePlanJson()` to
/// accept a structured plan. Without this the parser can only ever match by
/// accident, because it requires `task` + `steps[].description` while nothing
/// in the prompt stack ever asked for them.
///
/// Keys below are the exact ones `parseJsonStep()` reads; using `deps`/`tool`
/// (as older docs did) silently drops dependencies and tool hints.
pub const plan_wire_format_spec =
    \\[Structured Planning]
    \\When a task needs 2 or more steps, open your reply with a plan in exactly this
    \\form — one fenced json code block holding one object — then execute step 1:
    \\```json
    \\{"task":"<the user request>","phase":"proposed","steps":[
    \\  {"id":1,"description":"<what to do>","dependencies":[],"tool_hint":"file_read"},
    \\  {"id":2,"description":"<what to do>","dependencies":[1],"tool_hint":"file_edit",
    \\   "verification":{"kind":"shell","value":"zig build test"}}
    \\]}
    \\```
    \\Rules:
    \\  - `task` and `steps` are required; `phase` defaults to "proposed".
    \\  - Each step requires `id` and `description`. The dependency key is
    \\    `dependencies` (not `deps`) and the tool key is `tool_hint` (not `tool`).
    \\  - `dependencies` lists other step `id` values and forms the DAG.
    \\  - `verification` is optional: a string shorthand for a shell command, or an
    \\    object {"kind":"shell"|"file_exists"|"file_contains","value":"..."}.
    \\    Omit it entirely for a step that needs no verification.
    \\  - Do not wrap the JSON in prose. One fenced block, one object.
;

/// Short reminder re-injected after compaction so the format survives context loss.
pub const plan_wire_format_reminder =
    "[Plan Format Reminder] Structured plans must be a fenced ```json object with keys " ++
    "{\"task\",\"phase\",\"steps\":[{\"id\",\"description\",\"dependencies\",\"tool_hint\"}]}. " ++
    "`dependencies` and `tool_hint` are the accepted spellings.";
// ---------------------------------------------------------------------------
// Plan drift (replan) advisory
// ---------------------------------------------------------------------------

/// Plan drift advisory prefix (followed by the replan suggestion text).
pub const plan_drift_advisory_prefix = "[System Advisory]: {s}";

/// Replan suggestion body for plan drift.
/// Format args: {d} = steps completed, {d} = total steps, {d:.2} = drift score.
/// There is deliberately no "REPLAN" option: drift is answered by realigning,
/// and a plan rewrite is only offered for a repeated verification pathology
/// (mini#108 H5).
pub const plan_replan_suggestion_fmt =
    "[Realign Required]\n" ++
    "🛑 Root cause: execution has repeatedly diverged from the active plan step.\n" ++
    "Progress: {d}/{d} steps completed (drift score: {d:.2}).\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. REALIGN — return to the next unfinished plan step and execute it with its hinted tool.\n" ++
    "  2. CONCLUDE — if the task is actually complete, deliver the final answer instead of continuing.\n" ++
    "Do not emit a new plan here: the committed plan still matches the task. Before choosing, briefly summarize what has been accomplished so far.";

// ---------------------------------------------------------------------------
// Progress checkpoint (injected before each act)
// ---------------------------------------------------------------------------

/// Progress checkpoint header.
/// Format args: {d} = previous act id.
pub const progress_checkpoint_header_fmt =
    "[Progress Checkpoint]\nPrevious act ({d}) completed with:\n";

/// Drift warning inside the progress checkpoint block. Realign only — a plan
/// rewrite is not an option here (mini#108 H5).
pub const progress_drift_warn =
    "⚠️ Drift detected: execution diverged from the planned step.\n" ++
    "✅ Required next action: REALIGN — execute the active plan step now with its hinted tool. Do not emit a new plan.\n\n";

/// Legacy plan status header inside the progress checkpoint block.
pub const progress_plan_status_header = "📋 Active Plan (from your earlier commitment):\n";

/// Tools-executed header inside the progress checkpoint block.
pub const progress_tools_header = "Tools executed in the previous act:\n";

/// Directive to continue with the next plan step.
pub const progress_next_directive =
    "✅ Next step directive: execute the active plan step now by emitting a well-formed tool call. Do not end the turn with explanatory text only.";

// ---------------------------------------------------------------------------
// Plan drift correction & step enforcement (plan_monitor)
// ---------------------------------------------------------------------------

/// Significant drift verdict. Followed by an optional per-tool suggestion.
pub const plan_drift_significant =
    "\n⚠️ Significant deviation detected.\n";

/// Per-tool suggestion for significant drift.
/// Format args: {s} = expected tool name.
pub const plan_drift_significant_tool_fmt =
    "✅ Required next action: execute the expected tool '{s}' now — or, if the deviation is intentional, output an updated plan first.\n";

/// Minor drift verdict.
pub const plan_drift_minor =
    "\nNote: slight deviation from the plan — likely acceptable. Proceed, but realign with the active step if convenient.\n";

/// Trivial drift verdict.
pub const plan_drift_trivial = "\nMinor deviation — likely acceptable.\n";

/// Step enforcement message pieces (model returned text instead of a tool call).
pub const plan_step_enforcement_head = "[Plan Enforcement]\n🛑 Root cause: you returned explanatory text while an implementation plan is active and the current step has not been executed.\n";

/// Directive closing the step enforcement message.
pub const plan_step_enforcement_directive =
    "\n✅ Required next action: execute the required tool NOW via a well-formed tool call. Do not return explanatory text without executing the tool.\n";

/// Formatted "Required tool" line appended into the enforcement status.
/// Format args: {s} = tool hint.
pub const plan_step_required_tool_fmt = "Required tool: {s}\n";

/// Header for post-compact plan context reinjection.
pub const post_compact_plan_header = "[Post-Compact Plan Context]\n";

// ---------------------------------------------------------------------------
// Plan execution & enforcement directives
// ---------------------------------------------------------------------------

/// Directive injected by plan enforcement when model returns text only during active plan.
/// Format args: {s} = plan summary.
pub const plan_enforcement_directive_fmt =
    "[Plan Enforcement Directive]: You formulated an active implementation plan ('{s}') but ended your turn with descriptive text only without executing any tools. You MUST now proceed directly to executing Step 1 using tools (e.g. file_edit, bash, etc.). Do not return monologue or explanation without tool actions.";

/// Injected when the harness parks a manual-approval plan as
/// `awaiting_approval` (issue #100): the turn ends stalled, the plan stays
/// `proposed` and resumable via `/plan approve`. No format args.
pub const plan_awaiting_approval_fmt =
    "[Plan Gate — Awaiting Approval]: Your structured plan is still `proposed` and manual approval is required. " ++
    "This turn is ending WITHOUT executing it — do not report it as done. " ++
    "The plan remains saved and resumable: run `/plan approve` (or explicit user confirmation) to start executing.";

/// Injected when the harness rejects a final answer on a committed plan
/// signal with no structured plan in memory (issue #100). Format args:
/// {s} = plan summary.
pub const plan_committed_final_answer_blocked_fmt =
    "[Plan Gate — Final Answer Rejected]: A plan was committed this turn ('{s}'), but no finished structured plan backs this answer. " ++
    "A committed plan that has not been executed cannot be reported as completed. " ++
    "Execute the next step with a real tool call now; if it genuinely cannot run, say precisely which step, the root cause, and how to resume.";

/// Injected when the harness rejects a final answer because the structured
/// plan still has committed-but-unfinished steps. Format args:
/// {d} = steps completed, {d} = total steps, {d} = remaining, {s} = plan summary.
pub const plan_final_answer_blocked_fmt =
    "[Plan Gate — Final Answer Rejected]: Your response tried to close the task, but the active plan ('{s}') is NOT finished: {d}/{d} steps done, {d} still pending.\n" ++
    "A plan that is not done cannot be reported as completed. Do exactly this:\n" ++
    "1. CONTINUE — execute the next pending step with a real tool call (file_edit/file_write/bash/etc.). Do not re-query schemas or re-read what you already have.\n" ++
    "2. If the remaining step genuinely cannot be executed — say precisely which step, the root cause, what you already finished, and how to resume.\n" ++
    "Do not repeat an identical tool call: its output is already in this conversation and cannot produce new information.";

/// Header for plan drift report.
pub const plan_drift_header = "[Plan Drift Detected]\n";

/// Prompt template for single-step review in plan dispatch.
/// Format args: {s} = step description, {s} = verification description, {s} = output, {d} = critical, {d} = important, {d} = minor.
pub const plan_dispatch_review_step_fmt =
    \\Review the following plan-step output against the step specification.
    \\Step: "{s}"
    \\Verification requirement: {s}
    \\
    \\Reviewer output:
    \\{s}
    \\
    \\End with a verdict block:
    \\SEVERITIES: critical={d} important={d} minor={d}
;

/// Intro text for batch plan dispatch review.
pub const plan_dispatch_review_batch_intro =
    "Review the following batch of parallel plan-step outputs. " ++
    "Each step was executed independently; check spec-compliance and code quality.\n\n";

/// Verdict block ending for batch plan dispatch review.
pub const plan_dispatch_review_verdict_block =
    "\n\nEnd with a verdict block:\n" ++
    "SEVERITIES: critical=0 important=0 minor=0";
