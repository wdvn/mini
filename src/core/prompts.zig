//! prompts.zig — Centralized prompt library module router.
//!
//! Re-exports all public symbols from the `prompts/` submodules to maintain
//! 100% backward compatibility for all imports of `core/prompts.zig`.

const root = @import("prompts/root.zig");

// Submodules
pub const system = root.system;
pub const loop = root.loop;
pub const watchdog = root.watchdog;
pub const plan = root.plan;
pub const memory = root.memory;
pub const recovery = root.recovery;

// system re-exports
pub const default_system_prompt = root.default_system_prompt;
pub const skills_guidance_header = root.skills_guidance_header;

// loop re-exports
pub const advisory_note_strong = root.advisory_note_strong;
pub const advisory_note_soft = root.advisory_note_soft;
pub const loop_checkpoint_readonly_budget_fmt = root.loop_checkpoint_readonly_budget_fmt;
pub const loop_checkpoint_dup_tool_fmt = root.loop_checkpoint_dup_tool_fmt;
pub const loop_halt_fmt = root.loop_halt_fmt;
pub const loop_warning_orbit = root.loop_warning_orbit;
pub const loop_warning_readonly_fmt = root.loop_warning_readonly_fmt;
pub const loop_warning_dup_tool_fmt = root.loop_warning_dup_tool_fmt;
pub const codeact_checkpoint = root.codeact_checkpoint;
pub const empty_response_advisory = root.empty_response_advisory;
pub const loop_checkpoint_header = root.loop_checkpoint_header;
pub const loop_checkpoint_orbit_waypoint_fmt = root.loop_checkpoint_orbit_waypoint_fmt;

// watchdog re-exports
pub const watchdog_recap_fmt = root.watchdog_recap_fmt;
pub const watchdog_no_tools_traj = root.watchdog_no_tools_traj;
pub const watchdog_diag_dup = root.watchdog_diag_dup;
pub const watchdog_adv_repeat = root.watchdog_adv_repeat;
pub const watchdog_diag_cycle = root.watchdog_diag_cycle;
pub const watchdog_diag_readonly = root.watchdog_diag_readonly;
pub const watchdog_adv_explore = root.watchdog_adv_explore;
pub const watchdog_diag_normal = root.watchdog_diag_normal;
pub const watchdog_adv_normal = root.watchdog_adv_normal;
pub const watchdog_timeout_fmt = root.watchdog_timeout_fmt;
pub const watchdog_supervisor_system_prompt = root.watchdog_supervisor_system_prompt;
pub const watchdog_supervisor_decision_prompt_fmt = root.watchdog_supervisor_decision_prompt_fmt;

// plan re-exports
pub const plan_wire_format_spec = root.plan_wire_format_spec;
pub const plan_wire_format_reminder = root.plan_wire_format_reminder;
pub const plan_drift_advisory_prefix = root.plan_drift_advisory_prefix;
pub const plan_replan_suggestion_fmt = root.plan_replan_suggestion_fmt;
pub const progress_checkpoint_header_fmt = root.progress_checkpoint_header_fmt;
pub const progress_drift_warn = root.progress_drift_warn;
pub const progress_plan_status_header = root.progress_plan_status_header;
pub const progress_tools_header = root.progress_tools_header;
pub const progress_next_directive = root.progress_next_directive;
pub const plan_drift_significant = root.plan_drift_significant;
pub const plan_drift_significant_tool_fmt = root.plan_drift_significant_tool_fmt;
pub const plan_drift_minor = root.plan_drift_minor;
pub const plan_drift_trivial = root.plan_drift_trivial;
pub const plan_step_enforcement_head = root.plan_step_enforcement_head;
pub const plan_step_enforcement_directive = root.plan_step_enforcement_directive;
pub const plan_step_required_tool_fmt = root.plan_step_required_tool_fmt;
pub const post_compact_plan_header = root.post_compact_plan_header;
pub const plan_watchdog_directive_fmt = root.plan_watchdog_directive_fmt;
pub const plan_final_answer_blocked_fmt = root.plan_final_answer_blocked_fmt;
pub const plan_drift_header = root.plan_drift_header;
pub const plan_dispatch_review_step_fmt = root.plan_dispatch_review_step_fmt;
pub const plan_dispatch_review_batch_intro = root.plan_dispatch_review_batch_intro;
pub const plan_dispatch_review_verdict_block = root.plan_dispatch_review_verdict_block;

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
pub const codeact_system_intervention = root.codeact_system_intervention;
pub const codeact_js_error_header = root.codeact_js_error_header;
pub const codeact_js_consecutive_errors_notice = root.codeact_js_consecutive_errors_notice;
pub const codeact_js_retry_prompt = root.codeact_js_retry_prompt;
pub const codeact_cached_result_fmt = root.codeact_cached_result_fmt;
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
