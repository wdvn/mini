//! test_prompts_mod.zig — Tests for modular prompts and meta-knowledge expansion.
//!
//! Validates:
//!   1. Modular structure: `prompts.system`, `prompts.loop`, `prompts.watchdog`,
//!      `prompts.plan`, `prompts.memory`, `prompts.recovery`.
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
    try testing.expect(@hasDecl(prompts_mod, "loop"));
    try testing.expect(@hasDecl(prompts_mod, "watchdog"));
    try testing.expect(@hasDecl(prompts_mod, "plan"));
    try testing.expect(@hasDecl(prompts_mod, "memory"));
    try testing.expect(@hasDecl(prompts_mod, "recovery"));

    // 2. Verify submodule declarations
    try testing.expect(prompts_mod.system.default_system_prompt.len > 0);
    try testing.expect(prompts_mod.loop.empty_response_advisory.len > 0);
    try testing.expect(prompts_mod.watchdog.watchdog_no_tools_traj.len > 0);
    try testing.expect(prompts_mod.plan.plan_drift_header.len > 0);
    try testing.expect(prompts_mod.memory.pg_orbit_break_directive.len > 0);
    try testing.expect(prompts_mod.recovery.codeact_js_error_header.len > 0);

    // 3. Verify backward-compatible re-exports on router
    try testing.expectEqualStrings(prompts_mod.system.default_system_prompt, prompts_mod.default_system_prompt);
    try testing.expectEqualStrings(prompts_mod.loop.empty_response_advisory, prompts_mod.empty_response_advisory);
    try testing.expectEqualStrings(prompts_mod.watchdog.watchdog_no_tools_traj, prompts_mod.watchdog_no_tools_traj);
    try testing.expectEqualStrings(prompts_mod.plan.plan_drift_header, prompts_mod.plan_drift_header);
    try testing.expectEqualStrings(prompts_mod.memory.pg_orbit_break_directive, prompts_mod.pg_orbit_break_directive);
    try testing.expectEqualStrings(prompts_mod.recovery.codeact_js_error_header, prompts_mod.codeact_js_error_header);
    try testing.expectEqualStrings(prompts_mod.loop.advisory_note_strong, prompts_mod.advisory_note_strong);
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
    try testing.expect(std.mem.indexOf(u8, sp, "mini.media") != null);
}
