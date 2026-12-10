//! prompts/root.zig — Root of the prompts module.
//!
//! Organizes prompt templates and advisories into functional submodules:
//!   - `system`   — Default system prompt, meta-knowledge, and skills guidance
//!   - `loop`     — Action loop checkpoints, warnings, and repetition advisories
//!   - `watchdog` — Trajectory recaps, progress diagnostics, and supervisor prompts
//!   - `plan`     — Structured planning drift feedback, progress, and review templates
//!   - `memory`   — MemAct expansion, extraction, compaction, and graph directives
//!   - `recovery` — CodeAct execution errors, thinking hints, and stream continuations

pub const system = @import("system.zig");
pub const loop = @import("loop.zig");
pub const watchdog = @import("watchdog.zig");
pub const plan = @import("plan.zig");
pub const memory = @import("memory.zig");
pub const recovery = @import("recovery.zig");

// system.zig re-exports
pub const default_system_prompt = system.default_system_prompt;
pub const skills_guidance_header = system.skills_guidance_header;

// loop.zig re-exports
pub const advisory_note_strong = loop.advisory_note_strong;
pub const advisory_note_soft = loop.advisory_note_soft;
pub const loop_checkpoint_readonly_budget_fmt = loop.loop_checkpoint_readonly_budget_fmt;
pub const loop_checkpoint_dup_tool_fmt = loop.loop_checkpoint_dup_tool_fmt;
pub const loop_halt_fmt = loop.loop_halt_fmt;
pub const loop_warning_orbit = loop.loop_warning_orbit;
pub const loop_warning_readonly_fmt = loop.loop_warning_readonly_fmt;
pub const loop_warning_dup_tool_fmt = loop.loop_warning_dup_tool_fmt;
pub const codeact_checkpoint = loop.codeact_checkpoint;
pub const empty_response_advisory = loop.empty_response_advisory;
pub const loop_checkpoint_header = loop.loop_checkpoint_header;
pub const loop_checkpoint_orbit_waypoint_fmt = loop.loop_checkpoint_orbit_waypoint_fmt;

// watchdog.zig re-exports
pub const watchdog_recap_fmt = watchdog.watchdog_recap_fmt;
pub const watchdog_no_tools_traj = watchdog.watchdog_no_tools_traj;
pub const watchdog_diag_dup = watchdog.watchdog_diag_dup;
pub const watchdog_adv_repeat = watchdog.watchdog_adv_repeat;
pub const watchdog_diag_cycle = watchdog.watchdog_diag_cycle;
pub const watchdog_diag_readonly = watchdog.watchdog_diag_readonly;
pub const watchdog_adv_explore = watchdog.watchdog_adv_explore;
pub const watchdog_diag_normal = watchdog.watchdog_diag_normal;
pub const watchdog_adv_normal = watchdog.watchdog_adv_normal;
pub const watchdog_timeout_fmt = watchdog.watchdog_timeout_fmt;
pub const watchdog_supervisor_system_prompt = watchdog.watchdog_supervisor_system_prompt;
pub const watchdog_supervisor_decision_prompt_fmt = watchdog.watchdog_supervisor_decision_prompt_fmt;

// plan.zig re-exports
pub const plan_wire_format_spec = plan.plan_wire_format_spec;
pub const plan_wire_format_reminder = plan.plan_wire_format_reminder;
pub const plan_drift_advisory_prefix = plan.plan_drift_advisory_prefix;
pub const plan_replan_suggestion_fmt = plan.plan_replan_suggestion_fmt;
pub const progress_checkpoint_header_fmt = plan.progress_checkpoint_header_fmt;
pub const progress_drift_warn = plan.progress_drift_warn;
pub const progress_plan_status_header = plan.progress_plan_status_header;
pub const progress_tools_header = plan.progress_tools_header;
pub const progress_next_directive = plan.progress_next_directive;
pub const plan_drift_significant = plan.plan_drift_significant;
pub const plan_drift_significant_tool_fmt = plan.plan_drift_significant_tool_fmt;
pub const plan_drift_minor = plan.plan_drift_minor;
pub const plan_drift_trivial = plan.plan_drift_trivial;
pub const plan_step_enforcement_head = plan.plan_step_enforcement_head;
pub const plan_step_enforcement_directive = plan.plan_step_enforcement_directive;
pub const plan_step_required_tool_fmt = plan.plan_step_required_tool_fmt;
pub const post_compact_plan_header = plan.post_compact_plan_header;
pub const plan_watchdog_directive_fmt = plan.plan_watchdog_directive_fmt;
pub const plan_final_answer_blocked_fmt = plan.plan_final_answer_blocked_fmt;
pub const plan_drift_header = plan.plan_drift_header;
pub const plan_dispatch_review_step_fmt = plan.plan_dispatch_review_step_fmt;
pub const plan_dispatch_review_batch_intro = plan.plan_dispatch_review_batch_intro;
pub const plan_dispatch_review_verdict_block = plan.plan_dispatch_review_verdict_block;

// memory.zig re-exports
pub const pg_no_recovery_note = memory.pg_no_recovery_note;
pub const pg_task_reminder_fmt = memory.pg_task_reminder_fmt;
pub const pg_orbit_break_directive = memory.pg_orbit_break_directive;
pub const pg_orbit_must_list = memory.pg_orbit_must_list;
pub const memact_expansion_system_prompt = memory.memact_expansion_system_prompt;
pub const memact_extraction_system_prompt = memory.memact_extraction_system_prompt;
pub const memact_extraction_user_prompt_head = memory.memact_extraction_user_prompt_head;
pub const memact_memory_header = memory.memact_memory_header;
pub const memact_compaction_prompt = memory.memact_compaction_prompt;
pub const legacy_compaction_prompt = memory.legacy_compaction_prompt;
pub const post_compact_skills_prefix = memory.post_compact_skills_prefix;

// recovery.zig re-exports
pub const codeact_system_error_fmt = recovery.codeact_system_error_fmt;
pub const codeact_system_intervention = recovery.codeact_system_intervention;
pub const codeact_js_error_header = recovery.codeact_js_error_header;
pub const codeact_js_consecutive_errors_notice = recovery.codeact_js_consecutive_errors_notice;
pub const codeact_js_retry_prompt = recovery.codeact_js_retry_prompt;
pub const codeact_cached_result_fmt = recovery.codeact_cached_result_fmt;
pub const thinking_tail_hint_fmt = recovery.thinking_tail_hint_fmt;
pub const recovery_advisory_thinking_only = recovery.recovery_advisory_thinking_only;
pub const recovery_advisory_empty_response = recovery.recovery_advisory_empty_response;
pub const recovery_advisory_missing_terminal = recovery.recovery_advisory_missing_terminal;
pub const recovery_advisory_stream_aborted = recovery.recovery_advisory_stream_aborted;
pub const recovery_advisory_stream_deadline = recovery.recovery_advisory_stream_deadline;
pub const recovery_advisory_malformed_tool_call = recovery.recovery_advisory_malformed_tool_call;
pub const recovery_advisory_truncated_tool_call = recovery.recovery_advisory_truncated_tool_call;
pub const max_tokens_continuation_fmt = recovery.max_tokens_continuation_fmt;
pub const idle_stream_continuation = recovery.idle_stream_continuation;
pub const deadline_stream_continuation = recovery.deadline_stream_continuation;
pub const stop_sequence_continuation = recovery.stop_sequence_continuation;
pub const explicit_stop_continuation = recovery.explicit_stop_continuation;

const std = @import("std");

test {
    _ = system;
    _ = loop;
    _ = watchdog;
    _ = plan;
    _ = memory;
    _ = recovery;
}

test "prompts: modular subpackages and symbols are accessible" {
    const testing = std.testing;
    // 1. Verify submodule namespaces exist
    try testing.expect(@hasDecl(@This(), "system"));
    try testing.expect(@hasDecl(@This(), "loop"));
    try testing.expect(@hasDecl(@This(), "watchdog"));
    try testing.expect(@hasDecl(@This(), "plan"));
    try testing.expect(@hasDecl(@This(), "memory"));
    try testing.expect(@hasDecl(@This(), "recovery"));

    // 2. Verify submodule declarations
    try testing.expect(system.default_system_prompt.len > 0);
    try testing.expect(loop.loop_checkpoint_header.len > 0);
    try testing.expect(watchdog.watchdog_no_tools_traj.len > 0);
    try testing.expect(plan.plan_drift_header.len > 0);
    try testing.expect(memory.pg_orbit_break_directive.len > 0);
    try testing.expect(recovery.codeact_js_error_header.len > 0);

    // 3. Verify backward-compatible re-exports
    try testing.expectEqualStrings(system.default_system_prompt, default_system_prompt);
    try testing.expectEqualStrings(loop.loop_checkpoint_header, loop_checkpoint_header);
    try testing.expectEqualStrings(watchdog.watchdog_no_tools_traj, watchdog_no_tools_traj);
    try testing.expectEqualStrings(plan.plan_drift_header, plan_drift_header);
    try testing.expectEqualStrings(memory.pg_orbit_break_directive, pg_orbit_break_directive);
    try testing.expectEqualStrings(recovery.codeact_js_error_header, codeact_js_error_header);
    try testing.expectEqualStrings(loop.advisory_note_strong, advisory_note_strong);
}

test "prompts: meta-knowledge includes Provider Adapters and JS Extensions" {
    const testing = std.testing;
    const sp = default_system_prompt;

    // Verify Provider Profiles & JavaScript Adapters section
    try testing.expect(std.mem.indexOf(u8, sp, "6. Provider Profiles & JavaScript Provider Adapters:") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "OPENAI_COMPAT_PROVIDER_JS") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "extractReasoning(chunk)") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "extractContent(chunk)") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "transformRequest(req)") != null);

    // Verify CodeAct Tools & JS Extensions section
    try testing.expect(std.mem.indexOf(u8, sp, "7. CodeAct Tools & JS Extensions:") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.shBackground") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.jobStatus") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.setThinking") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.sessionDetail") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.skill") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "mini.media") != null);
}
