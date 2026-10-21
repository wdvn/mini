//! prompts/plan.zig — Structured planning prompts and advisories.
//!
//! Includes plan drift detection feedback, progress checkpoints,
//! step enforcement, and plan dispatch review templates.

// ---------------------------------------------------------------------------
// Plan drift (replan) advisory
// ---------------------------------------------------------------------------

/// Plan drift advisory prefix (followed by the replan suggestion text).
pub const plan_drift_advisory_prefix = "[System Advisory]: {s}";

/// Replan suggestion body for plan drift.
/// Format args: {d} = steps completed, {d} = total steps, {d:.2} = drift score.
pub const plan_replan_suggestion_fmt =
    "[Re-plan Required]\n" ++
    "🛑 Root cause: execution has significantly deviated from the active plan.\n" ++
    "Progress: {d}/{d} steps completed (drift score: {d:.2}).\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. REALIGN — return to the next unfinished plan step and execute it with tools.\n" ++
    "  2. REPLAN — if the approach genuinely changed, output an updated plan first, then execute it step by step.\n" ++
    "  3. CONCLUDE — if the task is actually complete, deliver the final answer instead of continuing.\n" ++
    "Before choosing, briefly summarize what has been accomplished so far.";

// ---------------------------------------------------------------------------
// Progress checkpoint (injected before each act)
// ---------------------------------------------------------------------------

/// Progress checkpoint header.
/// Format args: {d} = previous act id.
pub const progress_checkpoint_header_fmt =
    "[Progress Checkpoint]\nPrevious act ({d}) completed with:\n";

/// Drift warning inside the progress checkpoint block.
pub const progress_drift_warn =
    "⚠️ Drift detected: execution diverged from the planned step.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. REALIGN — execute the active plan step now with its required tool.\n" ++
    "  2. REPLAN — output an updated plan first if the original approach no longer fits.\n\n";

/// Legacy plan status header inside the progress checkpoint block.
pub const progress_plan_status_header = "📋 Active Plan (from your earlier commitment):\n";

/// Tools-executed header inside the progress checkpoint block.
pub const progress_tools_header = "Tools executed in the previous act:\n";

/// Directive to continue with the next plan step.
pub const progress_next_directive =
    "✅ Next step directive: continue the ReAct cycle — emit one fenced `js` block containing executable JavaScript that calls `mini.*`; do not describe the tool call in Markdown text. Do not end the turn with text only.";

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
    "\n✅ Required next action: execute the required tool NOW in one fenced `js` block containing executable JavaScript that calls `mini.*`. Do not return explanatory text or Markdown tool-call text without tool execution.\n";

/// Formatted "Required tool" line appended into the enforcement status.
/// Format args: {s} = tool hint.
pub const plan_step_required_tool_fmt = "Required tool: {s}\n";

/// Header for post-compact plan context reinjection.
pub const post_compact_plan_header = "[Post-Compact Plan Context]\n";

// ---------------------------------------------------------------------------
// Plan execution & watchdog directives
// ---------------------------------------------------------------------------

/// Directive injected by Plan Watchdog when model returns text only during active plan.
/// Format args: {s} = plan summary.
pub const plan_watchdog_directive_fmt =
    "[Plan Watchdog Directive]: You formulated an active implementation plan ('{s}') but ended your turn with descriptive text only without executing any tools. You MUST now proceed directly to executing Step 1 using tools (e.g. file_edit, bash, etc.). Do not return monologue or explanation without tool actions.";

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
