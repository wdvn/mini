//! messages.zig — Runtime messages injected around model turns.
//!
//! Recovery/continuation notices, compaction/memory framing, and tool
//! timeout/truncation/dedupe notices injected into or around model turns.
//! They live here, outside `core/prompts/`, because `core/prompts/` documents
//! the mini source tree (see `prompts/system.zig`) and carries no operative
//! text; `core/prompts.zig` re-exports all of them.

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
pub const codeact_system_error_fmt = "[CodeAct System Error]: {s}";

/// Header for CodeAct JavaScript error report.
pub const codeact_js_error_header = "[CodeAct JavaScript Error]\n";

/// Notice injected when 3 consecutive JavaScript errors occur.
pub const codeact_js_consecutive_errors_notice =
    "Notice: 3 consecutive JavaScript execution errors occurred. You may fall back to standard tool calling or simplify your code.\n";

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

/// Layer 2 micro-compact placeholder when an offload path is preserved on disk.
/// Format args: {s} = tool name, {d} = freed tokens, {s} = offload path.
pub const shrunk_tool_result_disk_fmt =
    shrunk_tool_result_marker ++ ": {s} result ({d} tokens) offloaded to disk: {s} — read/grep it instead of re-fetching.]";

/// Envelope wrapping runtime system events appended as user-side observations.
/// Format args: {s} = event message text.
pub const system_event_envelope_fmt = "<system-event>\n{s}\n</system-event>";

/// Message returned when a tool hits its budget deadline with no captured output.
/// Format args: {s} = tool name, {d} = budget ms.
pub const tool_timeout_error_fmt =
    "Error: tool '{s}' killed_by_budget after {d}ms. No output was captured before the deadline.";

/// Trailing paragraph appended after partial output captured before budget expiry.
/// Format args: {s} = tool name, {s} = termination label, {d} = budget ms.
pub const tool_timeout_partial_status_fmt =
    "\n\n[{s}] {s} after {d}ms budget (partial output captured before the deadline).";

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
    "[System] The previous response stream was interrupted before completion. Do NOT repeat the exact same oversized generation unchanged — SPLIT into a smaller, faster step/tool call.";

pub const recovery_advisory_stream_deadline =
    "[System] The previous response stream exceeded the maximum wall-clock generation deadline (not an idle timeout). Retrying the same long generation will hit the cap again — choose one of: (1) SPLIT into smaller incremental steps, (2) PIVOT to a shorter response or tool call.";

pub const recovery_advisory_malformed_tool_call =
    "Your previous tool call was malformed (invalid JSON arguments or an empty tool name) and could not be executed. Re-emit exactly ONE well-formed tool call with valid JSON-object arguments. Do not include the malformed block.";

pub const recovery_advisory_truncated_tool_call =
    "Your previous tool call was truncated (the arguments JSON was cut off before it completed) and could not be executed. Re-emit the SAME tool call with COMPLETE, well-formed JSON-object arguments. Do not include the truncated block.";

/// Continuation prompt on max_tokens stop.
/// Format args: {d} = continue attempt count.
pub const max_tokens_continuation_fmt =
    "[System] The previous response was truncated due to reaching the max_tokens limit (attempt {d}). Please continue EXACTLY from where it stopped — do not repeat already written content, do not re-introduce. If a tool call was in progress, complete the remainder.";

/// Continuation prompt when a response ended at a stop sequence or incomplete stream boundary.
pub const incomplete_response_continuation =
    "[System] The previous response ended before completing. Continue from where it stopped without repeating prior output.";

// ===========================================================================
// Memory, MemAct & compaction prompts
// ===========================================================================

// ---------------------------------------------------------------------------
// Procedural graph & post-compact reminders
// ---------------------------------------------------------------------------

/// Prompt framing for procedural context enrichment on a memory node.
/// Format args: {s} = node name, {s} = formatted edge guidance lines.
pub const pg_context_header_fmt = "[Procedural Context ({s})]\n{s}";

/// Task reminder line appended on post-compact context reinjection.
/// Format args: {s} = truncated user request.
pub const pg_task_reminder_fmt = "\n🎯 Current task reminder: \"{s}\" — tailor your next step to make direct progress on this task.\n";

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

/// Compact system prompt for Layer 3 summarizer calls (`compaction_cheap_summarizer`).
pub const compaction_system_prompt =
    \\You are the Layer 3 context compactor. Produce a concise, factual Markdown summary using the requested sections. Do not call any tools and do not output thinking traces.
    \\
;

/// Default Layer 3 compaction summarization prompt when no custom instruction is set.
pub const compaction_default_instruction =
    \\Summarize the dropped conversation into a structured Markdown state document so work continues cleanly without amnesia.
    \\Do not call any tools. Do not include thinking/reasoning traces. Write only the summary using EXACTLY these headings:
    \\
    \\## Goal
    \\## Constraints & Preferences
    \\## Progress
    \\### Done
    \\- [x] ...
    \\### In Progress
    \\- [ ] ...
    \\### Blocked
    \\- ...
    \\## Key Decisions
    \\## Next Steps
    \\1. ...
    \\## Critical Context
    \\## read-files
    \\## modified-files
    \\## offload
    \\- <exact path(s) to phase_*.txt or offloaded tool outputs>
    \\
    \\Rules:
    \\- Copy binding user instructions verbatim under `## Constraints & Preferences`.
    \\- If a previous summary is present, MERGE and UPDATE it — keep still-valid Goal, Constraints, Progress, Next Steps, read-files, modified-files, and offload paths.
    \\- Summarize large tool outputs concisely; never paste verbatim dumps. Keep exact file paths and offload pointers.
    \\- If `_work/plan.md` exists or was updated, reflect its current status.
;

/// Loop-guard reminder when the same tool call/command is repeated >= threshold.
/// Format args: {s} = tool name, {d} = repeat count.
pub const loop_guard_repeat_fmt =
    "Loop guard: tool '{s}' was called with identical arguments {d} times in this turn. Stop repeating the same inspection — check `_work/plan.md` or previous outputs, then move directly to the next edit or concrete deliverable.";

/// Loop-guard reminder when exploration ratio is high with no file writes.
/// Format args: {d} = readonly count, {d} = total calls.
pub const loop_guard_readonly_fmt =
    "Loop guard: {d}/{d} tool calls in this turn are read-only with no file edits/writes yet. Record findings and next steps in `_work/plan.md` (Goal / Next steps / Status) and proceed to concrete edits or answer the user.";

/// Loop-guard warning when Layer 3 compacts repeatedly in a single turn.
/// Format args: {d} = compaction count in this turn.
pub const loop_guard_compaction_count_fmt =
    "Loop guard: Layer 3 compaction has run {d} times in this single turn. Persist key state to `_work/plan.md` and converge on the deliverable instead of continuing broad exploration.";

/// Prefix wrapper for MemAct summary message placed at history[1].
/// Format args: {s} = summary text.
pub const memact_context_summary_fmt = "[MemAct Context Summary]\n{s}";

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
