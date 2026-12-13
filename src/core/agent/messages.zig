//! messages.zig — Runtime messages injected around model turns.
//!
//! Advisories, continuation prompts, compaction/memory/graph prompts, tool
//! timeout/truncation/dedupe notices, and discovery hints injected into or
//! around model turns. They live here, outside `core/prompts/`, because
//! `core/prompts/` documents the mini source tree (see `prompts/system.zig`)
//! and carries no operative text; `core/prompts.zig` re-exports all of them.

// ===========================================================================
// Loop advisories
// ===========================================================================

// ---------------------------------------------------------------------------
// Advisory notes
// ---------------------------------------------------------------------------

/// Strong advisory note appended to loop checkpoints (act now, decision is yours).
pub const advisory_note_strong =
    "⚠️ Advisory Note: these suggestions are heuristics from past workflows, not hard rules — you stay in control of the decision, but staying in the loop has priority over repeating it.";

// ---------------------------------------------------------------------------
// Continuation advisories (injected as user messages)
// ---------------------------------------------------------------------------

/// Empty-response continuation advisory (injected as user message).
pub const empty_response_advisory =
    "[System] Your previous response was empty (whitespace only), which makes no progress. Continue now with EXACTLY ONE of:\n" ++
    "  - a well-formed tool call to execute the required action, or\n" ++
    "  - a substantive Final Answer text for the user.";

// ===========================================================================
// CodeAct errors, response recovery & continuation prompts
// ===========================================================================

// ---------------------------------------------------------------------------
// CodeAct execution & feedback prompts
// ---------------------------------------------------------------------------

/// CodeAct output header injected on successful script execution.
pub const codeact_output_header = "[CodeAct Execution Output]\n";

/// Notice appended when a CodeAct script produces neither stdout nor return value.
pub const codeact_output_empty_notice = "(Code executed successfully with no output)\n";

/// Error payload format returned by the native `codeact` tool wrapper.
/// Format args: {s} = error message, {s} = captured stdout.
pub const codeact_tool_error_fmt = "[CodeAct Error]: {s}\n{s}";

/// CodeAct VM failure message.
/// Format args: {s} = error name.
pub const codeact_system_error_fmt =
    "[CodeAct System Error]: {s} — the CodeAct VM failed to execute the script.\n" ++
    "✅ Required next action: inspect the error, fix the script (syntax, unsupported API, or bad arguments), and run a corrected version. If the VM cannot run the task, switch to standard tool calling.";

/// Header for CodeAct JavaScript error report.
pub const codeact_js_error_header = "[CodeAct JavaScript Error]\n";

/// Notice injected when 3 consecutive JavaScript errors occur.
pub const codeact_js_consecutive_errors_notice =
    "Notice: 3 consecutive JavaScript execution errors occurred. You may fall back to standard tool calling or simplify your code.\n";

/// Prompt instructing the model to retry after JavaScript error.
pub const codeact_js_retry_prompt =
    "Please analyze the error and retry by outputting corrected JavaScript code inside ```js ... ``` block.\n";

// ---------------------------------------------------------------------------
// Tool execution, truncation, history recovery & budget notices
// ---------------------------------------------------------------------------

/// Error tool_result injected when a tool_use block was truncated before execution.
pub const tool_truncated_interrupted_notice =
    "[interrupted: this tool call was truncated before execution — do NOT re-issue it; continue from where the response stopped]";

/// Error tool_result injected when queued tool execution is aborted mid-act.
pub const tool_aborted_interrupted_notice =
    "[interrupted: tool execution was aborted before completion]";

/// Cached read-only duplicate tool note within a single turn.
/// Format args: {s} = cached tool output.
pub const tool_duplicate_turn_fmt =
    "[duplicate: identical call already executed this turn — cached result below]\n{s}";

/// Duplicate tool note within a single multi-tool assistant response.
pub const tool_duplicate_response_notice =
    "[duplicate: identical call already executed in this response — result above]";

/// Orphan tool_use sanitization note inserted in history compatibility pass.
/// Format args: {s} = tool name, {s} = raw tool input JSON.
pub const orphan_tool_call_note_fmt =
    "(Note: an earlier '{s}' tool call was interrupted before producing a result; input was: {s})";

/// Orphan tool_result framing prefix used when converting dangling results.
/// Format args: {s} = tool_result content.
pub const orphan_tool_result_fmt = "[Observation]: {s}";

/// Truncation marker with disk offload recovery hint.
/// Format args: {d} = omitted byte count, {s} = offload path, {s} = offload path.
pub const truncate_offload_marker_fmt =
    "[... {d} bytes omitted · full output: {s}]\n[· hint: grep ERROR|WARN|fail {s} to recover the middle ...]";

/// Truncation marker fallback when offload file could not be created.
/// Format args: {d} = omitted byte count.
pub const truncate_unavailable_marker_fmt = "[... {d} bytes omitted (offload unavailable) ...]";

/// Layer 1 clearing idempotency prefix.
pub const cleared_tool_result_marker = "[Old tool result cleared";

/// Layer 1 clearing placeholder when an offload path is preserved on disk.
/// Format args: {d} = freed tokens, {s} = offload path.
pub const cleared_tool_result_disk_fmt =
    cleared_tool_result_marker ++ " to save context ({d} tokens freed). Full output still on disk: {s} — read/grep it instead of guessing or re-fetching.]";

/// Layer 1 clearing placeholder when no offload path exists.
/// Format args: {d} = freed tokens.
pub const cleared_tool_result_rerun_fmt =
    cleared_tool_result_marker ++ " to save context ({d} tokens freed). Re-run the tool if the data is needed again.]";

/// Layer 2 micro-compact idempotency prefix.
pub const shrunk_tool_result_marker = "[Large tool result shrunk";

/// Layer 2 micro-compact placeholder.
/// Format args: {s} = tool name, {d} = freed tokens.
pub const shrunk_tool_result_fmt =
    shrunk_tool_result_marker ++ ": {s} result ({d} tokens) removed to keep context small. Re-run the tool if the data is needed again.]";

/// Envelope wrapping runtime system events appended as user-side observations.
/// Format args: {s} = event message text.
pub const system_event_envelope_fmt = "<system-event>\n{s}\n</system-event>";

/// Message returned when a tool hits its budget deadline with no captured output.
/// Format args: {s} = tool name, {d} = budget ms.
pub const tool_timeout_error_fmt =
    "Error: tool '{s}' killed_by_budget after {d}ms. No output was captured before the deadline. Estimate a larger \"timeout_ms\" only if this work legitimately needs longer; otherwise narrow the command.";

/// Trailing paragraph appended after partial output captured before budget expiry.
/// Format args: {s} = tool name, {s} = termination label, {d} = budget ms.
pub const tool_timeout_partial_status_fmt =
    "\n\n[{s}] {s} after {d}ms budget. The output above is PARTIAL: it was captured before the deadline, the command did not finish. Re-estimate \"timeout_ms\" larger only if this work legitimately needs longer; otherwise narrow the command or inspect the partial result.";

// ---------------------------------------------------------------------------
// Response recovery & continuation prompts
// ---------------------------------------------------------------------------

/// Format args: {s} = trimmed thinking tail.
pub const thinking_tail_hint_fmt =
    "[System] The previous response's reasoning was truncated at the max_tokens limit. You stopped here:\n\n{s}\n\nResume from that point with MINIMAL reasoning (keep thinking to a few sentences), then emit the next tool call. Do not re-derive completed analysis.";

pub const recovery_advisory_thinking_only =
    "The model response contained internal reasoning/thinking only, without any actionable output or tool invocation. Please provide the necessary tool calls or final response to proceed.";

pub const recovery_advisory_empty_response =
    "The model response was empty or contained only whitespace. Please provide the necessary tool calls or final response to proceed.";

pub const recovery_advisory_missing_terminal =
    "The model response stream terminated unexpectedly without a terminal event. Please resume and provide the complete tool call or response.";

pub const recovery_advisory_stream_aborted =
    "[System] The previous response stream was interrupted before completion. Do NOT repeat the exact same oversized generation unchanged — choose one of: (1) SPLIT into a smaller, faster step/tool call, (2) BACKGROUND long-running work, or (3) PIVOT to a more concise approach.";

pub const recovery_advisory_stream_deadline =
    "[System] The previous response stream exceeded the maximum wall-clock generation deadline (not an idle timeout). Retrying the same long generation will hit the cap again — choose one of: (1) SPLIT into smaller incremental steps, (2) BACKGROUND long work, or (3) PIVOT to a shorter response or tool call.";

pub const recovery_advisory_malformed_tool_call =
    "Your previous tool call was malformed (invalid JSON arguments or an empty tool name) and could not be executed. Re-emit exactly ONE well-formed tool call with valid JSON-object arguments. Do not include the malformed block.";

pub const recovery_advisory_truncated_tool_call =
    "Your previous tool call was truncated (the arguments JSON was cut off before it completed) and could not be executed. Re-emit the SAME tool call with COMPLETE, well-formed JSON-object arguments. Do not include the truncated block.";

/// Continuation prompt on max_tokens stop.
/// Format args: {d} = continue attempt count.
pub const max_tokens_continuation_fmt =
    "[System] The previous response was truncated due to reaching the max_tokens limit (attempt {d}). Please continue EXACTLY from where it stopped — do not repeat already written content, do not re-introduce. If a tool call was in progress, complete the remainder.";

/// Continuation prompt on idle stream timeout stop.
pub const idle_stream_continuation =
    "[System] The previous response was interrupted because the model stream went silent (idle watchdog). Continue concisely from where it stopped, or split into a smaller step.";

/// Continuation prompt on wall-clock deadline stream abort.
pub const deadline_stream_continuation =
    "[System] The previous response was cut off at the stream wall-clock deadline. Continue concisely in smaller steps rather than repeating the entire generation.";

/// Continuation prompt on controlled stop sequence boundary.
pub const stop_sequence_continuation =
    "[System] The response stopped at a controlled sequence boundary. Continue from that boundary without repeating prior output.";

/// Continuation prompt on explicit stop boundary.
pub const explicit_stop_continuation =
    "[System] The response ended at an explicit stop boundary. Continue from that boundary without repeating prior output.";

// ===========================================================================
// Memory, MemAct & compaction prompts
// ===========================================================================

// ---------------------------------------------------------------------------
// Procedural graph (MemAct) advisory notes
// ---------------------------------------------------------------------------

/// Prompt framing for procedural context enrichment on a memory node.
/// Format args: {s} = node name, {s} = formatted edge guidance lines.
pub const pg_context_header_fmt = "[Procedural Context ({s})]\n{s}";

/// Checkpoint header when an exploratory trajectory orbit is detected.
pub const pg_orbit_header = "[Procedural 3D Map Checkpoint & Trajectory Recap]\n";
pub const pg_orbit_waypoint_prefix = "📍 Waypoint: 3D Trajectory Orbit Detected (circling pattern: ";

/// Orbit waypoint summary suffix.
/// Format args: {s} = current action name, {d} = period, {d} = revolutions.
pub const pg_orbit_waypoint_tail_fmt = "`{s}`, period={d}, revolutions={d})\n\n";
pub const pg_orbit_recap_header = "🗺️ Explored Territory Recap:\n";
pub const pg_orbit_nav_checkpoint_header = "\n⚠️ Navigation Checkpoint (ΔZ = 0, zero code mutation in orbit):\n";

/// Navigation checkpoint explanation line.
/// Format args: {s} = current action name.
pub const pg_orbit_nav_checkpoint_fmt = "You have scouted this region of the procedural map. All immediate forward paths from `{s}` have already been explored in this trajectory.\n\n";
pub const pg_orbit_directive_header = "\n⚡ Orbit Break Directive:\n";

/// Task reminder header in orbit checkpoint.
/// Format args: {s} = truncated user request.
pub const pg_orbit_task_fmt = "🎯 Your task: \"{s}\"\n\n";

/// Neighborhood advisory block header & notices.
pub const pg_advisory_header = "[Procedural Advisory (Optional Suggestions)]\n";
pub const pg_advisory_failure_notice = "Notice: Previous action reported a non-zero exit code or failure. Consider these heuristic suggestions if helpful (you are NOT required to follow them):\n";

/// Format args: {s} = node name, {d} = max hops.
pub const pg_advisory_pattern_header_fmt = "Current Action: `{s}`\nObserved Pattern Suggestions (h={d}-hop neighborhood):\n";

/// Auto-promoted procedural edge metadata text.
pub const pg_promoted_edge_guidance = "Observed frequent transition (frequency >= 3)";
pub const pg_promoted_edge_condition = "frequent workflow pattern";

/// Default node entry for procedural graph seeding.
pub const PgDefaultNode = struct { name: []const u8, desc: []const u8 };

/// Default foundational tool action nodes seeded into new procedural graphs.
pub const pg_default_nodes = [_]PgDefaultNode{
    .{ .name = "bash", .desc = "Run shell commands, execute compiler, run tests" },
    .{ .name = "file_read", .desc = "Read and view file content" },
    .{ .name = "file_write", .desc = "Create or overwrite file" },
    .{ .name = "file_edit", .desc = "Perform precise single contiguous code replacement" },
    .{ .name = "multi_file_edit", .desc = "Perform multiple non-contiguous edits in a file" },
    .{ .name = "glob", .desc = "Find files by pattern matching" },
    .{ .name = "grep", .desc = "Search text or regex pattern across codebase" },
    .{ .name = "list_dir", .desc = "List directory contents" },
    .{ .name = "session_diagnostics", .desc = "Inspect session logs, subprocesses, and audit journals" },
    .{ .name = "subagent", .desc = "Spawn subagent for isolated subtasks" },
};

/// Default directed procedural transition entry seeded into new procedural graphs.
pub const PgDefaultEdge = struct {
    src: []const u8,
    rel: []const u8,
    dst: []const u8,
    cond: []const u8,
    guid: []const u8,
    pitfalls: []const u8,
};

/// Default workflow transition guidance & pitfalls seeded into new procedural graphs.
pub const pg_default_edges = [_]PgDefaultEdge{
    .{
        .src = "grep",
        .rel = "LEADS_TO",
        .dst = "file_read",
        .cond = "match located in file",
        .guid = "Inspect the exact file and line range discovered by grep to understand context.",
        .pitfalls = "Do not modify code without viewing its surrounding context first.",
    },
    .{
        .src = "glob",
        .rel = "LEADS_TO",
        .dst = "file_read",
        .cond = "target files identified",
        .guid = "Read the target file before making any edits.",
        .pitfalls = "Do not make blind assumptions on file structure.",
    },
    .{
        .src = "file_edit",
        .rel = "LEADS_TO",
        .dst = "bash",
        .cond = "code edit applied",
        .guid = "Run tests or compiler checks immediately after editing code.",
        .pitfalls = "Do not leave scratch test files outside testcases/ or unvalidated edits.",
    },
    .{
        .src = "multi_file_edit",
        .rel = "LEADS_TO",
        .dst = "bash",
        .cond = "multi-chunk edits applied",
        .guid = "Run test suite to verify code compiles and passes validation.",
        .pitfalls = "Ensure all chunks match uniquely without leaving syntax errors.",
    },
    .{
        .src = "file_write",
        .rel = "LEADS_TO",
        .dst = "bash",
        .cond = "new file written",
        .guid = "Run build or tests to verify newly created module.",
        .pitfalls = "Ensure parent directories exist and build targets compile.",
    },
    .{
        .src = "bash",
        .rel = "TRIGGERS",
        .dst = "grep",
        .cond = "compiler error or test failure",
        .guid = "Search codebase for failing symbol or error message to diagnose root cause.",
        .pitfalls = "Do not mutate code before understanding exact error cause.",
    },
    .{
        .src = "bash",
        .rel = "TRIGGERS",
        .dst = "session_diagnostics",
        .cond = "crash, timeout, or unexpected failure",
        .guid = "Inspect session logs and audit journal in ~/.mini/sessions to review telemetry.",
        .pitfalls = "Do not guess backend errors without checking raw_snippet.",
    },
};

/// No-recovery-steps note for the procedural neighborhood block.
pub const pg_no_recovery_note =
    "- No new untried recovery steps found in the procedural neighborhood.\n" ++
    "⚠️ Note: the standard exploratory tools have already been attempted for this failure.\n" ++
    "✅ Required next action: do NOT repeat previous searches — formulate a direct fix and execute a mutation now.\n";

/// Task reminder line appended to procedural guidance.
/// Format args: {s} = truncated user request.
pub const pg_task_reminder_fmt = "\n🎯 Current task reminder: \"{s}\" — tailor your next step to make direct progress on this task.\n";

// ---------------------------------------------------------------------------
// Procedural 3D map orbit-break directive (graph_store)
// ---------------------------------------------------------------------------

/// Orbit-break directive header + rule lines for the 3D map checkpoint.
pub const pg_orbit_break_directive =
    "Do NOT repeat this exploratory cycle — the gathered context is already in your window.\n";

/// Mandatory next-step list for the 3D map orbit-break checkpoint.
pub const pg_orbit_must_list =
    "You MUST:\n" ++
    "1. Summarize the key findings from your exploration in 1-2 sentences.\n" ++
    "2. Use those findings to make DIRECT PROGRESS on the task — e.g. edit code with `file_edit`/`file_write`, run a targeted test, or conclude with a direct answer.\n" ++
    "3. Execute the first concrete step NOW — do NOT output another exploratory tool call.\n" ++
    "4. If you already have enough information, skip further exploration and answer the user's question directly.\n";

// ---------------------------------------------------------------------------
// MemAct query expansion & memory extraction prompts
// ---------------------------------------------------------------------------

/// System prompt for MemAct query expansion.
pub const memact_expansion_system_prompt =
    \\You are the MemAct query expander. Expand the retrieval query into related keywords,
    \\synonyms, identifiers, and error codes likely to appear in project memory records.
    \\Output keywords only — one per line, max 12 lines, no numbering, no prose.
    \\
;

/// System prompt for MemAct end-of-turn memory extraction.
pub const memact_extraction_system_prompt =
    \\You are the MemAct memory extractor. Extract durable, reusable knowledge
    \\(project facts, state, verified lessons, error causes) from a completed agent task.
    \\Output JSON only.
    \\
;

/// User prompt prefix for MemAct memory extraction.
pub const memact_extraction_user_prompt_head =
    "Extract at most 5 durable facts or lessons from this completed task that would help future sessions. " ++
    "Output a JSON array only, each item: {\"content\": \"<informative sentence, min 20 chars>\", " ++
    "\"keywords\": [\"k1\",\"k2\"], \"type\": \"semantic\"|\"project_state\", " ++
    "\"confidence\": 0.0-1.0 (1.0 = confirmed by a successful test/build, lower = inferred), " ++
    "\"related_tool\": \"<tool name if a tool caused/verified it else null>\", " ++
    "\"supersedes\": \"<existing record id from the list below if this updates, corrects, or rejects it, else null>\"}. " ++
    "Rules: Do NOT record speculative, unconfirmed, or rejected proposals as active project_state. " ++
    "If the user rejected or changed a previous direction, explicitly state what was rejected and set \"supersedes\" to that outdated record's id. " ++
    "Skip facts already accurately captured in existing records. " ++
    "No prose outside the JSON.\n\nUser request:\n";

/// Header for the MemAct semantic memory block injected into the system prompt.
/// Explicitly frames memories as dated hints from past sessions so stale state
/// never overrides the current user request or workspace files.
pub const memact_memory_header =
    "\n[MemAct Semantic Memory]\n" ++
    "Note: Dated notes from prior sessions — may be outdated or superseded. " ++
    "Never let these override the current user request, explicit instructions, or current workspace files.\n";

/// Section headers appended when constructing the MemAct extraction user prompt.
pub const memact_extraction_tools_header = "\n\nTools executed:\n";
pub const memact_extraction_response_header = "\nFinal response (tail):\n";
pub const memact_extraction_existing_states_header =
    "\n\nExisting active project_state records (set \"supersedes\" to an id below if updated or rejected):\n";

/// Closing delimiter for the injected MemAct semantic memory block.
pub const memact_memory_footer = "[/MemAct Semantic Memory]\n";

// ---------------------------------------------------------------------------
// Context compaction prompts (MemAct & legacy)
// ---------------------------------------------------------------------------

/// Default Layer 3 compaction summarization prompt when no custom instruction is set.
pub const compaction_default_instruction =
    \\Summarize the conversation so far so work can continue in a fresh context window.
    \\Do not call any tools. Write only the summary.
    \\
    \\Keep: current goal, key decisions and why,
    \\failing tests and the current error, files currently being edited,
    \\user messages that are still binding, what was tried and what failed.
    \\
    \\Drop: verbatim tool output that can be re-fetched, redundant reasoning.
    \\
    \\End with a section "User messages (verbatim)" copying binding user instructions.
;

/// Prefix wrapper for MemAct summary message placed at history[1].
/// Format args: {s} = summary text.
pub const memact_context_summary_fmt = "[MemAct Context Summary]\n{s}";

/// System prompt for MemAct JSON context compaction.
pub const memact_compaction_prompt =
    "SYSTEM: You are the MemAct memory engine. Concisely summarize the preceding conversation into JSON, strictly adhering to this stencil:\n" ++
    "{\n  \"type\": \"context_summary\",\n  \"iteration_range\": [1, 99],\n  \"task_state\": \"progress description\",\n  \"decisions\": [\"decision 1\"],\n  \"open_questions\": [],\n  \"learned_errors\": [],\n  \"files_touched\": [],\n  \"next_step\": \"next step\"\n}\n" ++
    "If the input conversation already contains a \"[MemAct Context Summary]\" block, merge the previous summary into the new summary, retaining critical details while preserving the JSON stencil above.\nOutput JSON only, with no additional markdown text.";

/// Legacy summary prompt when MemAct is disabled.
pub const legacy_compaction_prompt =
    "SYSTEM: History is full. Please summarize the current task state (what has been done, results, next steps). Do not call tools, return summary text only.";

/// Prefix for post-compact read skills reinjection.
pub const post_compact_skills_prefix = "\n[Skills already read this session] ";

// ---------------------------------------------------------------------------
// Task resume, artifacts, tool discovery & decision protocol prompts
// ---------------------------------------------------------------------------

/// Per-status descriptions injected by `--resume` / `--continue`.
pub const resume_status_interrupted = "The previous session was interrupted (crash or Ctrl+C).";
pub const resume_status_failed = "The previous session ended in a failure.";
pub const resume_status_stalled = "The previous session stalled without reaching a final answer.";
pub const resume_status_running = "The previous session exited while running (crash or termination).";
pub const resume_status_completed = "The previous session was completed.";

/// Ephemeral user note injected after restoring a task history.
/// Format args: {s} = task_id, {s} = resume_status_* line.
pub const task_resumed_note_fmt =
    "[Task Resumed — {s}]\n{s} Your full conversation history up to the last completed step has been restored above. The completion state of any in-flight work at the moment of interruption is unknown — verify before relying on prior outcomes, then continue the task from where it stopped.\n";

/// Artifact expansion wrapper and missing placeholder for `@artifact:<name>` references.
/// Format args (block): {s} = name, {s} = content, {s} = name.
pub const artifact_block_fmt = "\n\n--- [Artifact: {s}] ---\n{s}\n--- [End of Artifact: {s}] ---\n\n";
/// Format args: {s} = artifact name.
pub const artifact_not_found_fmt = "@artifact:{s} (not found)";

/// Tool registry / discovery navigation hints returned to the model.
/// Format args: {s} = tool name.
pub const tool_not_found_fmt = "Tool does not exist: '{s}'. Use 'skills' tool to view available tools.";
/// Format args: {s} = tool name.
pub const tool_denied_by_policy_fmt = "Tool '{s}' is denied by current policy.";
/// Format args: {s} = search query.
pub const tool_search_already_visible_hint_fmt =
    "every tool matching '{s}' is already in your tool list; call it by name (no schema attached)";
/// Format args: {s} = search query.
pub const tool_search_no_match_hint_fmt =
    "no hidden tool matches '{s}': search by tool-name prefix or keyword, then call the tool by its full name";
/// Format args: {s} = search query.
pub const skills_search_no_match_fmt =
    "{{\"no_match\":true,\"hint\":\"no skills match '{s}': search by skill-name prefix or keyword, then load with operation=detail\",\"closest_names\":[]}}";
pub const skills_list_intro =
    "Skill = conventions/instructions (SKILL.md). Use 'skills' operation=detail to view content, or file_read directly.\n\n";
pub const skills_subresource_hint =
    "*(To view any sub-resource, call `skills` with `operation=\"detail\"` and `file_path=\"<relative-path>\"`)*\n\n";

/// Decision-model API prompt tail (`questions` choice/noul criteria) & output framing.
pub const decisions_request_questions_json =
    \\},"questions":{
    \\"action":{"type":"choice","instructions":"Select the primary action to handle this request","criteria":{"final_answer":"Deliver direct resolution or answer","continue":"Requires subsequent multi-turn execution","stalled":"Cannot proceed"}},
    \\"actionable":{"type":"noul","instructions":"Is this request clear and actionable?","criteria":{"true":"Clear and actionable","false":"Ambiguous or requires clarification"}}
    \\}}
;
/// Format args: {s} = model name.
pub const decisions_output_header_fmt = "[Decision Model Output: {s}]\n";
pub const decisions_output_footer = "\n(Decision model executed in structured evaluation mode)";
