//! prompts/watchdog.zig — Watchdog trajectory recaps, supervisor, and timeout prompts.
//!
//! Injected during long turns to summarize trajectory history, diagnose
//! exploration vs progress, and consult LLM supervisor on timeouts.

// ---------------------------------------------------------------------------
// Watchdog trajectory recap (injected as user message each recap interval)
// ---------------------------------------------------------------------------

/// Watchdog recap header template.
/// Format args: {d} = completed act count, {d} = recap interval, {s} = trajectory, {s} = diagnosis, {s} = advisory.
pub const watchdog_recap_fmt =
    "[Watchdog Checkpoint & Recap (Act {d})]\n" ++
    "📍 Trajectory (last {d} acts): {s}\n" ++
    "🔍 Observation: {s}\n{s}\n";

/// Fallback trajectory when no tool calls occurred.
pub const watchdog_no_tools_traj = "No tool calls (pure reasoning / text response)";

/// Diagnosis: duplicate identical tool call.
pub const watchdog_diag_dup = "Duplicate action detected: identical tool call repeated with identical parameters.";

/// Advisory for duplicate-action and alternating-cycle patterns.
pub const watchdog_adv_repeat =
    "⚠️ Trajectory Warning: You are repeating actions without forward progress.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. ACT — mutate files or execute the next step of the task with the data already in context.\n" ++
    "  2. PIVOT — change the query, target, or approach so the next action is meaningfully different.\n" ++
    "  3. CONCLUDE — deliver the final answer if the goal is already met.\n" ++
    "Identical or oscillating retries are forbidden.";

/// Diagnosis: alternating tool cycle.
pub const watchdog_diag_cycle = "Alternating cycle detected: tool usage appears to oscillate back and forth.";

/// Diagnosis: exploration saturation (all read-only).
pub const watchdog_diag_readonly = "Exploration saturation: multiple consecutive read-only operations without code mutation.";

/// Advisory for exploration saturation.
pub const watchdog_adv_explore =
    "💡 Exploration Note: The context likely already contains the needed evidence.\n" ++
    "✅ Required next action: transition directly to code changes (`mini.patch`/`mini.write`) or synthesize your final answer. Further reads only help if they target a genuinely new angle.";

/// Diagnosis: healthy progression.
pub const watchdog_diag_normal = "Normal progression: actions are advancing across the workspace.";

/// Advisory for healthy progression.
pub const watchdog_adv_normal =
    "✅ Progress Assessment: trajectory is healthy. Continue with your planned next step, or deliver findings if the request has been fulfilled.";

// ---------------------------------------------------------------------------
// Failure & timeout feedback (injected as user messages)
// ---------------------------------------------------------------------------

/// Watchdog timeout message.
/// Format args: {s} = timeout reason.
pub const watchdog_timeout_fmt =
    "[Watchdog Timeout]: the previous action timed out and was terminated (LLM decision: KILL). Reason: {s}.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. SPLIT — break the command into smaller steps with shorter timeouts.\n" ++
    "  2. BACKGROUND — run it via `mini.shBackground` and poll with `mini.jobLogs`.\n" ++
    "  3. PIVOT — use a lighter-weight approach to reach the same goal.\n" ++
    "Do NOT re-run the identical command synchronously.";

// ---------------------------------------------------------------------------
// Watchdog timeout supervisor consultation prompts
// ---------------------------------------------------------------------------

/// System prompt for Watchdog timeout supervisor evaluation.
pub const watchdog_supervisor_system_prompt =
    \\You are the Watchdog Supervisor for mini-agent.
    \\An action is taking longer than the configured timeout limit.
    \\Your job is to analyze the action and output to decide if it is legitimately working (e.g. compiling, downloading, running a long test suite) or hung/frozen/waiting for input.
;

/// Decision prompt template for Watchdog timeout supervisor.
/// Format args: {d} = act id, {s} = action description, {d} = elapsed seconds, {d} = timeout seconds, {d} = log tail len, {s} = log tail.
pub const watchdog_supervisor_decision_prompt_fmt =
    \\Act {d} has been running action '{s}' for {d}s (timeout limit is {d}s).
    \\
    \\Recent execution output tail ({d} bytes):
    \\```
    \\{s}
    \\```
    \\
    \\Determine whether this action is making legitimate forward progress that needs more time, OR is stuck, deadlocked, idling, or waiting on user input.
    \\
    \\Respond on the first line strictly with:
    \\DECISION: WAIT <seconds> (e.g., DECISION: WAIT 60)
    \\or
    \\DECISION: KILL
    \\
    \\On the second line, provide a short 1-sentence reason:
    \\REASON: <explanation>
;
