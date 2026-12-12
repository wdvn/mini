//! messages.zig — Runtime messages injected around model turns.
//!
//! Advisories, continuation prompts and memory/compaction prompts that are
//! injected as user messages (or as the memory engine's own system prompt).
//! They live here, outside `core/prompts/`, because `core/prompts/` documents
//! the mini source tree (see `prompts/system.zig`) and carries no operative
//! text.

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

// ---------------------------------------------------------------------------
// Context compaction prompts (MemAct & legacy)
// ---------------------------------------------------------------------------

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
