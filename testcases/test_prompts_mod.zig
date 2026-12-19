//! test_prompts_mod.zig — Tests for modular prompts and meta-knowledge expansion.
//!
//! Validates:
//!   1. Modular structure: the `prompts/` module is the system prompt only
//!      (source-tree reflection); runtime messages live in `agent/messages.zig`.
//!   2. 100% Backward compatibility: direct access via `prompts_mod.default_system_prompt`, etc.
//!   3. Self-Reflection & Operational Meta-Knowledge expansion in `default_system_prompt`:
//!      - Provider Profiles & Dynamic JavaScript Provider Adapters (OPENAI_COMPAT_PROVIDER_JS)
//!      - Extended CodeAct Runtime & JS Extensions (mini.* API family)

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");
const prompts_mod = mini.prompts_mod;

test "prompts: modular subpackages and symbols are accessible" {
    // 1. Verify submodule namespaces exist
    try testing.expect(@hasDecl(prompts_mod, "system"));
    try testing.expect(@hasDecl(prompts_mod, "agent_messages"));
    try testing.expect(!@hasDecl(prompts_mod, "loop"));
    try testing.expect(!@hasDecl(prompts_mod, "memory"));
    try testing.expect(!@hasDecl(prompts_mod, "recovery"));

    // 2. Verify submodule declarations
    try testing.expect(prompts_mod.system.default_system_prompt.len > 0);
    try testing.expect(prompts_mod.agent_messages.incomplete_response_continuation.len > 0);
    try testing.expect(prompts_mod.agent_messages.codeact_js_error_header.len > 0);

    // 3. Verify backward-compatible re-exports on router
    try testing.expectEqualStrings(prompts_mod.system.default_system_prompt, prompts_mod.default_system_prompt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.incomplete_response_continuation, prompts_mod.incomplete_response_continuation);
    try testing.expectEqualStrings(prompts_mod.agent_messages.codeact_js_error_header, prompts_mod.codeact_js_error_header);

    // 4. Verify removed Group 1/2/3 prompts are not exposed
    try testing.expect(!@hasDecl(prompts_mod, "empty_response_advisory"));
    try testing.expect(!@hasDecl(prompts_mod, "idle_stream_continuation"));
    try testing.expect(!@hasDecl(prompts_mod, "deadline_stream_continuation"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_orbit_break_directive"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_advisory_header"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_default_nodes"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_default_edges"));
    try testing.expect(!@hasDecl(prompts_mod, "advisory_note_strong"));
    try testing.expect(!@hasDecl(prompts_mod, "memact_compaction_prompt"));
    try testing.expect(!@hasDecl(prompts_mod, "legacy_compaction_prompt"));
    try testing.expect(!@hasDecl(prompts_mod, "codeact_js_retry_prompt"));
    try testing.expect(!@hasDecl(prompts_mod, "skills_list_intro"));
    try testing.expect(!@hasDecl(prompts_mod, "stop_sequence_continuation"));
    try testing.expect(!@hasDecl(prompts_mod, "explicit_stop_continuation"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_context_header_fmt"));
    try testing.expect(!@hasDecl(prompts_mod, "pg_task_reminder_fmt"));
}

test "prompts: meta-knowledge includes Provider Adapters and JS Extensions" {
    const sp = prompts_mod.default_system_prompt;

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
    try testing.expect(std.mem.indexOf(u8, sp, "mini.media") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "image_attach") == null);
}

test "prompts: centralized framing, compaction and runtime markers re-export cleanly" {
    // System-prompt assembly framing belongs in prompts/system.zig and is re-exported by prompts_mod
    try testing.expectEqualStrings(prompts_mod.system.workspace_context_open, prompts_mod.workspace_context_open);
    try testing.expectEqualStrings(prompts_mod.system.agent_rules_wrapper_fmt, prompts_mod.agent_rules_wrapper_fmt);
    try testing.expectEqualStrings(prompts_mod.system.skills_index_entry_fmt, prompts_mod.skills_index_entry_fmt);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.agent_rules_wrapper_fmt, "<RULE[AGENTS.md]>") != null);

    // Runtime prompts & context markers belong in agent/messages.zig and are re-exported by prompts_mod
    try testing.expectEqualStrings(prompts_mod.agent_messages.compaction_default_instruction, prompts_mod.compaction_default_instruction);
    try testing.expectEqualStrings(prompts_mod.agent_messages.task_resumed_note_fmt, prompts_mod.task_resumed_note_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.truncate_offload_marker_fmt, prompts_mod.truncate_offload_marker_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.cleared_tool_result_disk_fmt, prompts_mod.cleared_tool_result_disk_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.shrunk_tool_result_fmt, prompts_mod.shrunk_tool_result_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.orphan_tool_call_note_fmt, prompts_mod.orphan_tool_call_note_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.tool_timeout_error_fmt, prompts_mod.tool_timeout_error_fmt);
    try testing.expectEqualStrings(prompts_mod.agent_messages.codeact_output_header, prompts_mod.codeact_output_header);
    try testing.expectEqualStrings(prompts_mod.agent_messages.decisions_request_questions_json, prompts_mod.decisions_request_questions_json);
    try testing.expectEqualStrings(prompts_mod.agent_messages.system_event_envelope_fmt, prompts_mod.system_event_envelope_fmt);
}

test "prompts: cleaned deprecated/noisy/contradictory strings stay absent" {
    // 1. Phantom _work/plan.md removed from compaction and loop-guard notices
    try testing.expect(std.mem.indexOf(u8, prompts_mod.compaction_default_instruction, "_work/plan.md") == null);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.loop_guard_repeat_fmt, "_work/plan.md") == null);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.loop_guard_readonly_fmt, "_work/plan.md") == null);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.loop_guard_compaction_count_fmt, "_work/plan.md") == null);

    // 2. Broken unquoted pipe hint removed; clearing offload marker preserved
    try testing.expect(std.mem.indexOf(u8, prompts_mod.truncate_offload_marker_fmt, "full output: ") != null);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.truncate_offload_marker_fmt, "ERROR|WARN|fail") == null);

    // 3. Unknown tool hint points to tool_search instead of skills
    try testing.expect(std.mem.indexOf(u8, prompts_mod.tool_not_found_fmt, "tool_search") != null);
    try testing.expect(std.mem.indexOf(u8, prompts_mod.tool_not_found_fmt, "'skills'") == null);

    // 4. Redundant [System] double-prefix removed from <system-event> advisories
    try testing.expect(!std.mem.startsWith(u8, prompts_mod.thinking_tail_hint_fmt, "[System]"));
    try testing.expect(!std.mem.startsWith(u8, prompts_mod.recovery_advisory_stream_aborted, "[System]"));
    try testing.expect(!std.mem.startsWith(u8, prompts_mod.recovery_advisory_stream_deadline, "[System]"));

    // 5. Factual accuracy of default_system_prompt
    const sp = prompts_mod.default_system_prompt;
    try testing.expect(std.mem.indexOf(u8, sp, "`<server>__<tool>`") != null);
    try testing.expect(std.mem.indexOf(u8, sp, "`mcp_<server>_<tool>`") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "anthropic`|`gemini`|`ollama") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "native tool calling (`bash`, `file_read`") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "(`bash`, `file_write`, `file_edit`, `http_request`, `skills`, `tool_search`") != null);

    // 6. Tool definitions match actual implementations
    const defs = mini.tools_mod.getDefinitions();
    var checked: usize = 0;
    for (defs) |td| {
        if (std.mem.eql(u8, td.name, "compress_done")) {
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "keep_tail") == null);
            try testing.expect(std.mem.indexOf(u8, td.description, "[Phase Summary]") == null);
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "[Phase Summary]") == null);
            checked += 1;
        } else if (std.mem.eql(u8, td.name, "file_edit")) {
            try testing.expect(std.mem.indexOf(u8, td.description, "replace_all") == null);
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "replace_all") == null);
            checked += 1;
        } else if (std.mem.eql(u8, td.name, "skills")) {
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "\"search\"") != null);
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "\"query\"") != null);
            try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "\"limit\"") != null);
            try testing.expect(std.mem.indexOf(u8, td.description, "~/.mini/skills") == null);
            checked += 1;
        } else if (std.mem.eql(u8, td.name, "bash")) {
            try testing.expect(std.mem.startsWith(u8, td.description, "Execute shell commands via bash"));
            checked += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), checked);
}
