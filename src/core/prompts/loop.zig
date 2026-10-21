//! prompts/loop.zig — Action loop checkpoints, warnings, and advisories.
//!
//! Messages injected when the agent is repeating actions, hitting exploration
//! budgets, or deviating into action loops.

// ---------------------------------------------------------------------------
// Advisory notes
// ---------------------------------------------------------------------------

/// Strong advisory note appended to loop checkpoints (act now, decision is yours).
pub const advisory_note_strong =
    "⚠️ Advisory Note: these suggestions are heuristics from past workflows, not hard rules — you stay in control of the decision, but staying in the loop has priority over repeating it.";

/// Soft advisory note (CodeAct checkpoint).
pub const advisory_note_soft =
    "⚠️ Advisory Note: these suggestions are heuristics from past workflows, not requirements. Proceed at your discretion.";

// ---------------------------------------------------------------------------
// Action loop / checkpoint advisories (injected as user messages)
// ---------------------------------------------------------------------------

/// Loop checkpoint: read-only exploratory budget exceeded.
/// Format args: {d} = consecutive read-only action count.
pub const loop_checkpoint_readonly_budget_fmt =
    "[Action Loop Checkpoint — No Forward Progress]\n" ++
    "🛑 Root cause: {d} consecutive search/read actions completed without any mutation, while the task is still unfinished.\n" ++
    "🔎 What this means: the evidence needed is (almost certainly) already in this conversation. Repeating the same read/search only returns duplicate data and wastes a turn.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. ACT — apply the change now with `mini.patch` or `mini.write`, using the evidence already gathered.\n" ++
    "  2. PIVOT — only if a genuinely missing fact blocks you: query a DIFFERENT target (other file, other command, different parameters). Identical retries are forbidden.\n" ++
    "  3. CONCLUDE — if the evidence already answers the goal, stop and deliver the final answer.\n" ++
    advisory_note_strong;

/// Loop checkpoint: repeated identical tool invocation.
/// Format args: {s} = tool name (twice).
pub const loop_checkpoint_dup_tool_fmt =
    "[Action Loop Checkpoint — No Forward Progress]\n" ++
    "🛑 Root cause: tool `{s}` was invoked repeatedly with identical parameters; its observation is already in this conversation.\n" ++
    "🔎 What this means: re-running the same call cannot produce new information. Current Action: `{s}`.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. ACT — use the data already returned to modify files (`mini.patch`/`mini.write`) or run the next logical command.\n" ++
    "  2. PIVOT — if the previous result was insufficient, change the query (different pattern, path, or tool) so the next call is meaningfully different.\n" ++
    "  3. CONCLUDE — if the goal is met, stop and deliver the final answer.\n" ++
    advisory_note_strong;

/// Action loop halt message (after failed replanning).
/// Format args: {s} = trip reason string.
pub const loop_halt_fmt =
    "[Action Loop Halt — Turn Paused]\n" ++
    "🛑 Root cause: {s} — the loop persisted even after replanning, so execution is paused for safety.\n" ++
    "Do NOT retry the previous actions. Respond to the user with:\n" ++
    "  - a one-paragraph status: what was attempted, what was observed, what is blocking progress;\n" ++
    "  - the exact error or evidence that keeps repeating;\n" ++
    "  - 1-3 concrete options for how to proceed, for the user to choose from.";

/// Loop warning suffix: orbit cycle in procedural space.
pub const loop_warning_orbit =
    "\n\n[Loop Warning — Orbit Detected]\n⚠️ You are revisiting nodes already scouted in procedural space; each action yields no new information. Either take a mutation step toward the goal, or conclude if sufficient context exists. Do not re-explore the same area.";

/// Loop warning suffix: read-only budget exceeded.
/// Format args: {d} = consecutive read-only action count.
pub const loop_warning_readonly_fmt =
    "\n\n[Loop Warning — Exploration Budget]\n⚠️ {d} consecutive read-only actions without mutation. Treat this as a signal to act: apply a change based on the evidence collected, or deliver your answer. Additional reads only help if they target a genuinely new angle.";

/// Loop warning suffix: repeated identical tool call.
/// Format args: {s} = tool name.
pub const loop_warning_dup_tool_fmt =
    "\n\n[Loop Warning — Duplicate Tool Call]\n⚠️ '{s}' was called again with identical arguments; its result is already in context. Take a different action now: mutate code, pivot the query, or conclude.";

/// CodeAct-specific action loop checkpoint message.
pub const codeact_checkpoint =
    "[CodeAct Checkpoint — No Forward Progress]\n" ++
    "🛑 Root cause: the same JavaScript script was executed repeatedly with identical results.\n" ++
    "🔎 What this means: the script cannot make progress in its current form.\n" ++
    "✅ Required next action (choose exactly ONE):\n" ++
    "  1. REWRITE — modify the script to act on the previous output (apply a patch, write a file, run the next command).\n" ++
    "  2. PIVOT — inspect a different target or change the approach inside the script.\n" ++
    "  3. CONCLUDE — deliver the final answer if the goal is met.\n" ++
    advisory_note_soft;

/// Empty-response continuation advisory (injected as user message).
pub const empty_response_advisory =
    "[System] Your previous response was empty (whitespace only), which makes no progress. Continue now with EXACTLY ONE of:\n" ++
    "  - one fenced `js` block containing executable JavaScript that calls a `mini.*` tool, or\n" ++
    "  - a substantive Final Answer text for the user.\n" ++
    "Do not use `Action:`, `tool_call:`, JSON, XML, or Markdown text as a tool call.";

// ---------------------------------------------------------------------------
// Action loop checkpoint (orbit/cycle variant) header
// ---------------------------------------------------------------------------

/// Header for the orbit/cycle loop checkpoint message built in agent.zig.
pub const loop_checkpoint_header = "[Action Loop Checkpoint — No Forward Progress]\n";

/// Waypoint line for the orbit/cycle loop checkpoint.
/// Format args: {s} = trip reason string.
pub const loop_checkpoint_orbit_waypoint_fmt = "📍 Waypoint: Action loop detected ({s}).\n";
