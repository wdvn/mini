//! prompts/root.zig — Root of the prompts module.
//!
//! This module documents the mini source tree; it carries no operative text.
//!   - `system` — Default system prompt (source-tree reflection), system-prompt
//!                framing templates, and the skills guidance header
//!
//! Runtime messages injected around model turns (loop advisories, recovery and
//! continuation prompts, memory/MemAct prompts) live in `core/agent/messages.zig`.

pub const system = @import("system.zig");

// system.zig re-exports
pub const default_system_prompt = system.default_system_prompt;
pub const skills_guidance_header = system.skills_guidance_header;
pub const skills_index_entry_fmt = system.skills_index_entry_fmt;
pub const workspace_context_open = system.workspace_context_open;
pub const workspace_context_dir_name_fmt = system.workspace_context_dir_name_fmt;
pub const workspace_context_type_label = system.workspace_context_type_label;
pub const workspace_context_branch_fmt = system.workspace_context_branch_fmt;
pub const workspace_context_entries_label = system.workspace_context_entries_label;
pub const workspace_context_close = system.workspace_context_close;
pub const agent_rules_wrapper_fmt = system.agent_rules_wrapper_fmt;

const std = @import("std");

test {
    _ = system;
}

test "prompts: the module is system-prompt only" {
    const testing = std.testing;
    try testing.expect(@hasDecl(@This(), "system"));
    try testing.expect(!@hasDecl(@This(), "loop"));
    try testing.expect(!@hasDecl(@This(), "memory"));
    try testing.expect(!@hasDecl(@This(), "recovery"));

    try testing.expect(system.default_system_prompt.len > 0);
    try testing.expect(system.skills_guidance_header.len > 0);
    try testing.expectEqualStrings(system.default_system_prompt, default_system_prompt);
    try testing.expectEqualStrings(system.skills_guidance_header, skills_guidance_header);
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
    try testing.expect(std.mem.indexOf(u8, sp, "mini.media") == null);
    try testing.expect(std.mem.indexOf(u8, sp, "image_attach") == null);
}

test "prompts: no behavioural rules remain in the system prompt" {
    const sp = default_system_prompt;
    const forbidden = [_][]const u8{
        "General Operating Principles",
        "Execution Strategy",
        "Investigate before mutating",
        "Estimate a timeout for EVERY tool call",
        "re-estimate larger",
        "Stop when the goal is complete",
    };
    for (forbidden) |f| {
        try std.testing.expect(std.mem.indexOf(u8, sp, f) == null);
    }
}
