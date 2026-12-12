//! prompts.zig — Centralized prompt library module router.
//!
//! Re-exports all public symbols from the `prompts/` submodules to maintain
//! 100% backward compatibility for all imports of `core/prompts.zig`.

const root = @import("prompts/root.zig");

// Submodules
pub const system = root.system;
pub const loop = root.loop;
pub const memory = root.memory;
pub const recovery = root.recovery;

// system re-exports
pub const default_system_prompt = root.default_system_prompt;
pub const skills_guidance_header = root.skills_guidance_header;

// loop re-exports
pub const advisory_note_strong = root.advisory_note_strong;
pub const empty_response_advisory = root.empty_response_advisory;



// memory re-exports
pub const pg_no_recovery_note = root.pg_no_recovery_note;
pub const pg_task_reminder_fmt = root.pg_task_reminder_fmt;
pub const pg_orbit_break_directive = root.pg_orbit_break_directive;
pub const pg_orbit_must_list = root.pg_orbit_must_list;
pub const memact_expansion_system_prompt = root.memact_expansion_system_prompt;
pub const memact_extraction_system_prompt = root.memact_extraction_system_prompt;
pub const memact_extraction_user_prompt_head = root.memact_extraction_user_prompt_head;
pub const memact_memory_header = root.memact_memory_header;
pub const memact_compaction_prompt = root.memact_compaction_prompt;
pub const legacy_compaction_prompt = root.legacy_compaction_prompt;
pub const post_compact_skills_prefix = root.post_compact_skills_prefix;

// recovery re-exports
pub const codeact_system_error_fmt = root.codeact_system_error_fmt;
pub const codeact_js_error_header = root.codeact_js_error_header;
pub const codeact_js_consecutive_errors_notice = root.codeact_js_consecutive_errors_notice;
pub const codeact_js_retry_prompt = root.codeact_js_retry_prompt;
pub const thinking_tail_hint_fmt = root.thinking_tail_hint_fmt;
pub const recovery_advisory_thinking_only = root.recovery_advisory_thinking_only;
pub const recovery_advisory_empty_response = root.recovery_advisory_empty_response;
pub const recovery_advisory_missing_terminal = root.recovery_advisory_missing_terminal;
pub const recovery_advisory_stream_aborted = root.recovery_advisory_stream_aborted;
pub const recovery_advisory_stream_deadline = root.recovery_advisory_stream_deadline;
pub const recovery_advisory_malformed_tool_call = root.recovery_advisory_malformed_tool_call;
pub const recovery_advisory_truncated_tool_call = root.recovery_advisory_truncated_tool_call;
pub const max_tokens_continuation_fmt = root.max_tokens_continuation_fmt;
pub const idle_stream_continuation = root.idle_stream_continuation;
pub const deadline_stream_continuation = root.deadline_stream_continuation;
pub const stop_sequence_continuation = root.stop_sequence_continuation;
pub const explicit_stop_continuation = root.explicit_stop_continuation;

test {
    _ = root;
}
