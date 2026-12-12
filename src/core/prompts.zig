//! prompts.zig — Centralized prompt library module router.
//!
//! Re-exports all public symbols from the `prompts/` submodules to maintain
//! 100% backward compatibility for all imports of `core/prompts.zig`.

const root = @import("prompts/root.zig");
const messages = @import("agent/messages.zig");

// Submodules: the prompts/ module documents the source tree and nothing else.
// Runtime messages injected around model turns come from `agent/messages.zig`.
pub const system = root.system;
pub const agent_messages = messages;

// system re-exports
pub const default_system_prompt = root.default_system_prompt;
pub const skills_guidance_header = root.skills_guidance_header;

// loop re-exports
pub const advisory_note_strong = messages.advisory_note_strong;
pub const empty_response_advisory = messages.empty_response_advisory;



// memory re-exports
pub const pg_no_recovery_note = messages.pg_no_recovery_note;
pub const pg_task_reminder_fmt = messages.pg_task_reminder_fmt;
pub const pg_orbit_break_directive = messages.pg_orbit_break_directive;
pub const pg_orbit_must_list = messages.pg_orbit_must_list;
pub const memact_expansion_system_prompt = messages.memact_expansion_system_prompt;
pub const memact_extraction_system_prompt = messages.memact_extraction_system_prompt;
pub const memact_extraction_user_prompt_head = messages.memact_extraction_user_prompt_head;
pub const memact_memory_header = messages.memact_memory_header;
pub const memact_compaction_prompt = messages.memact_compaction_prompt;
pub const legacy_compaction_prompt = messages.legacy_compaction_prompt;
pub const post_compact_skills_prefix = messages.post_compact_skills_prefix;

// recovery re-exports
pub const codeact_system_error_fmt = messages.codeact_system_error_fmt;
pub const codeact_js_error_header = messages.codeact_js_error_header;
pub const codeact_js_consecutive_errors_notice = messages.codeact_js_consecutive_errors_notice;
pub const codeact_js_retry_prompt = messages.codeact_js_retry_prompt;
pub const thinking_tail_hint_fmt = messages.thinking_tail_hint_fmt;
pub const recovery_advisory_thinking_only = messages.recovery_advisory_thinking_only;
pub const recovery_advisory_empty_response = messages.recovery_advisory_empty_response;
pub const recovery_advisory_missing_terminal = messages.recovery_advisory_missing_terminal;
pub const recovery_advisory_stream_aborted = messages.recovery_advisory_stream_aborted;
pub const recovery_advisory_stream_deadline = messages.recovery_advisory_stream_deadline;
pub const recovery_advisory_malformed_tool_call = messages.recovery_advisory_malformed_tool_call;
pub const recovery_advisory_truncated_tool_call = messages.recovery_advisory_truncated_tool_call;
pub const max_tokens_continuation_fmt = messages.max_tokens_continuation_fmt;
pub const idle_stream_continuation = messages.idle_stream_continuation;
pub const deadline_stream_continuation = messages.deadline_stream_continuation;
pub const stop_sequence_continuation = messages.stop_sequence_continuation;
pub const explicit_stop_continuation = messages.explicit_stop_continuation;

test {
    _ = root;
}
