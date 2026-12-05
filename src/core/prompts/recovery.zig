//! prompts/recovery.zig — CodeAct execution errors and response recovery prompts.
//!
//! Includes VM error handling, JavaScript retry prompts, reasoning tail
//! truncation hints, and stream interruption continuations.

// ---------------------------------------------------------------------------
// CodeAct execution & feedback prompts
// ---------------------------------------------------------------------------

/// CodeAct VM failure message.
/// Format args: {s} = error name.
pub const codeact_system_error_fmt =
    "[CodeAct System Error]: {s} — the CodeAct VM failed to execute the script.\n" ++
    "✅ Required next action: inspect the error, fix the script (syntax, unsupported API, or bad arguments), and run a corrected version. If the VM cannot run the task, switch to standard tool calling.";

/// CodeAct system intervention message when action loop persists after replanning.
pub const codeact_system_intervention =
    "[CodeAct System Intervention]: Action loop persisted after multiple replanning attempts. Halting execution. Synthesize your findings and answer the user now.";

/// Header for CodeAct JavaScript error report.
pub const codeact_js_error_header = "[CodeAct JavaScript Error]\n";

/// Notice injected when 3 consecutive JavaScript errors occur.
pub const codeact_js_consecutive_errors_notice =
    "Notice: 3 consecutive JavaScript execution errors occurred. You may fall back to standard tool calling or simplify your code.\n";

/// Prompt instructing the model to retry after JavaScript error.
pub const codeact_js_retry_prompt =
    "Please analyze the error and retry by outputting corrected JavaScript code inside ```js ... ``` block.\n";

/// Template for duplicate CodeAct script serving cached result.
/// Format args: {s} = cached output.
pub const codeact_cached_result_fmt =
    "[duplicate: identical CodeAct script already executed this turn — cached output below]\n{s}";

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
