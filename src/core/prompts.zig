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
pub const skills_index_entry_fmt = root.skills_index_entry_fmt;
pub const workspace_context_open = root.workspace_context_open;
pub const workspace_context_dir_name_fmt = root.workspace_context_dir_name_fmt;
pub const workspace_context_type_label = root.workspace_context_type_label;
pub const workspace_context_branch_fmt = root.workspace_context_branch_fmt;
pub const workspace_context_entries_label = root.workspace_context_entries_label;
pub const workspace_context_close = root.workspace_context_close;
pub const agent_rules_wrapper_fmt = root.agent_rules_wrapper_fmt;

// loop & execution re-exports
pub const tool_truncated_interrupted_notice = messages.tool_truncated_interrupted_notice;
pub const tool_aborted_interrupted_notice = messages.tool_aborted_interrupted_notice;
pub const tool_duplicate_turn_fmt = messages.tool_duplicate_turn_fmt;
pub const tool_duplicate_response_notice = messages.tool_duplicate_response_notice;
pub const orphan_tool_call_note_fmt = messages.orphan_tool_call_note_fmt;
pub const orphan_tool_result_fmt = messages.orphan_tool_result_fmt;
pub const truncate_offload_marker_fmt = messages.truncate_offload_marker_fmt;
pub const truncate_unavailable_marker_fmt = messages.truncate_unavailable_marker_fmt;
pub const cleared_tool_result_marker = messages.cleared_tool_result_marker;
pub const cleared_tool_result_disk_fmt = messages.cleared_tool_result_disk_fmt;
pub const cleared_tool_result_rerun_fmt = messages.cleared_tool_result_rerun_fmt;
pub const shrunk_tool_result_marker = messages.shrunk_tool_result_marker;
pub const shrunk_tool_result_fmt = messages.shrunk_tool_result_fmt;
pub const shrunk_tool_result_disk_fmt = messages.shrunk_tool_result_disk_fmt;
pub const omitted_image_path_fmt = messages.omitted_image_path_fmt;
pub const omitted_image_mime_fmt = messages.omitted_image_mime_fmt;
pub const system_event_envelope_fmt = messages.system_event_envelope_fmt;
pub const tool_timeout_error_fmt = messages.tool_timeout_error_fmt;
pub const tool_timeout_partial_status_fmt = messages.tool_timeout_partial_status_fmt;

// memory, compaction & resume re-exports
pub const memact_expansion_system_prompt = messages.memact_expansion_system_prompt;
pub const memact_extraction_system_prompt = messages.memact_extraction_system_prompt;
pub const memact_extraction_user_prompt_head = messages.memact_extraction_user_prompt_head;
pub const memact_extraction_tools_header = messages.memact_extraction_tools_header;
pub const memact_extraction_response_header = messages.memact_extraction_response_header;
pub const memact_extraction_existing_states_header = messages.memact_extraction_existing_states_header;
pub const memact_memory_header = messages.memact_memory_header;
pub const memact_memory_footer = messages.memact_memory_footer;
pub const compaction_system_prompt = messages.compaction_system_prompt;
pub const compaction_default_instruction = messages.compaction_default_instruction;
pub const loop_guard_repeat_fmt = messages.loop_guard_repeat_fmt;
pub const loop_guard_readonly_fmt = messages.loop_guard_readonly_fmt;
pub const loop_guard_compaction_count_fmt = messages.loop_guard_compaction_count_fmt;
pub const memact_context_summary_fmt = messages.memact_context_summary_fmt;
pub const post_compact_skills_prefix = messages.post_compact_skills_prefix;
pub const resume_status_interrupted = messages.resume_status_interrupted;
pub const resume_status_failed = messages.resume_status_failed;
pub const resume_status_stalled = messages.resume_status_stalled;
pub const resume_status_running = messages.resume_status_running;
pub const resume_status_completed = messages.resume_status_completed;
pub const task_resumed_note_fmt = messages.task_resumed_note_fmt;
pub const artifact_block_fmt = messages.artifact_block_fmt;
pub const artifact_not_found_fmt = messages.artifact_not_found_fmt;
pub const tool_not_found_fmt = messages.tool_not_found_fmt;
pub const tool_denied_by_policy_fmt = messages.tool_denied_by_policy_fmt;
pub const tool_search_already_visible_hint_fmt = messages.tool_search_already_visible_hint_fmt;
pub const tool_search_no_match_hint_fmt = messages.tool_search_no_match_hint_fmt;
pub const skills_search_no_match_fmt = messages.skills_search_no_match_fmt;
pub const skills_subresource_hint = messages.skills_subresource_hint;
pub const decisions_request_questions_json = messages.decisions_request_questions_json;
pub const decisions_output_header_fmt = messages.decisions_output_header_fmt;
pub const decisions_output_footer = messages.decisions_output_footer;

// recovery & CodeAct re-exports
pub const codeact_output_header = messages.codeact_output_header;
pub const codeact_output_empty_notice = messages.codeact_output_empty_notice;
pub const codeact_tool_error_fmt = messages.codeact_tool_error_fmt;
pub const codeact_system_error_fmt = messages.codeact_system_error_fmt;
pub const codeact_js_error_header = messages.codeact_js_error_header;
pub const codeact_js_consecutive_errors_notice = messages.codeact_js_consecutive_errors_notice;
pub const thinking_tail_hint_fmt = messages.thinking_tail_hint_fmt;
pub const recovery_advisory_thinking_only = messages.recovery_advisory_thinking_only;
pub const recovery_advisory_empty_response = messages.recovery_advisory_empty_response;
pub const recovery_advisory_missing_terminal = messages.recovery_advisory_missing_terminal;
pub const recovery_advisory_stream_aborted = messages.recovery_advisory_stream_aborted;
pub const recovery_advisory_provider_error = messages.recovery_advisory_provider_error;
pub const recovery_advisory_stream_deadline = messages.recovery_advisory_stream_deadline;
pub const recovery_advisory_malformed_tool_call = messages.recovery_advisory_malformed_tool_call;
pub const recovery_advisory_truncated_tool_call = messages.recovery_advisory_truncated_tool_call;
pub const max_tokens_continuation_fmt = messages.max_tokens_continuation_fmt;
pub const incomplete_response_continuation = messages.incomplete_response_continuation;

test {
    _ = root;
}
