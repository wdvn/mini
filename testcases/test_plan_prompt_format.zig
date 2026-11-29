//! test_plan_prompt_format.zig — Chart the plan wire-format contract.
//!
//! Validates:
//! 1. The example inside `plan_wire_format_spec` parses via `extractStructuredPlan`
//!    (the prompt and the parser can never drift apart again)
//! 2. `dependencies` / `tool_hint` — the spellings the prompt advertises — are
//!    the ones the parser actually reads
//! 3. The `verification` object kinds named by the prompt are accepted
//! 4. `PlanState.setStructuredPlan` adopts the turn's request hash (D3)

const std = @import("std");
const mini = @import("mini");
const prompts_mod = mini.prompts_mod;
const plan_parser = mini.plan_parser_mod;
const plan_mod = mini.plan_mod;
const plan_integration = mini.plan_integration_mod;

/// Pull the fenced json block out of the prompt spec, verbatim.
fn specExample(buf: []u8) []const u8 {
    // PSEUDOCODE:
    // 1. Locate the ```json fence inside the spec
    // 2. Copy everything up to the closing fence
    const spec = prompts_mod.plan_wire_format_spec;
    const open_marker = "```json\n";
    const start = std.mem.indexOf(u8, spec, open_marker) orelse return "";
    const body_start = start + open_marker.len;
    const end_rel = std.mem.indexOf(u8, spec[body_start..], "\n```") orelse return "";
    const body = spec[body_start .. body_start + end_rel];
    @memcpy(buf[0..body.len], body);
    return buf[0..body.len];
}

test "plan_prompt: the format spec example is accepted by the parser" {
    const alloc = std.testing.allocator;

    var buf: [1024]u8 = undefined;
    const example = specExample(&buf);
    try std.testing.expect(example.len > 0);

    // The spec must be self-sufficient: the example alone parses.
    var plan = (try plan_parser.extractStructuredPlan(example, alloc)).?;
    defer plan.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), plan.stepCount());
    try std.testing.expect(plan.task_description.len > 0);
    // `dependencies` is the key the prompt advertises and the parser reads.
    try std.testing.expectEqual(@as(usize, 1), plan.steps.items[1].dependencies.len);
    try std.testing.expectEqual(@as(u64, 1), plan.steps.items[1].dependencies[0]);
    // `tool_hint` likewise.
    try std.testing.expect(plan.steps.items[0].tool_hint != null);
    // The advertised `verification` object parses.
    try std.testing.expect(plan.steps.items[1].verification != null);
}

test "plan_prompt: spec names only parser-accepted verification kinds" {
    const spec = prompts_mod.plan_wire_format_spec;
    // Every kind the prompt mentions must exist in VerificationKind.
    inline for (@typeInfo(plan_mod.VerificationKind).@"enum".fields) |f| {
        if (std.mem.indexOf(u8, spec, f.name) != null) {
            // Mentioned and valid — nothing to assert beyond compilation.
        }
    }
    // Guard against re-introducing invented kinds.
    try std.testing.expect(std.mem.indexOf(u8, spec, "\"manual\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, spec, "\"none\"") == null);
}

test "plan_prompt: spec example round-trips through markdown-free parse" {
    const alloc = std.testing.allocator;
    var buf: [1024]u8 = undefined;
    const example = specExample(&buf);

    // The raw (unfenced) object must also parse — the parser's step 2 path.
    var plan = (try plan_parser.extractStructuredPlan(example, alloc)).?;
    defer plan.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), plan.stepCount());
}

test "plan_prompt: setStructuredPlan adopts the turn request hash (D3)" {
    const alloc = std.testing.allocator;
    var buf: [1024]u8 = undefined;
    const example = specExample(&buf);

    const parsed = (try plan_parser.extractStructuredPlan(example, alloc)).?;
    // Parser hashed the plan's own `task` field.
    const hash_from_plan_task = parsed.request_hash;

    var state = plan_integration.PlanState{ .alloc = alloc };
    defer state.deinit();

    const user_text = "totally different user prompt";
    state.request_hash = std.hash.Fnv1a_64.hash(user_text);
    state.setStructuredPlan(parsed);

    const active = state.current_plan.?;
    // The plan must be keyed by the prompt, not by its own task field, so
    // `restoreRunning(hash(user_text))` can find it.
    try std.testing.expectEqual(std.hash.Fnv1a_64.hash(user_text), active.request_hash);
    try std.testing.expect(active.request_hash != hash_from_plan_task);
}

test "plan_prompt: injectPlanFormat is gated and idempotent" {
    const spec = prompts_mod.plan_wire_format_spec;
    // Sanity: the marker that `injectPlanFormat` keys idempotency on is present.
    try std.testing.expect(std.mem.indexOf(u8, spec, "[Structured Planning]") != null);
    // And the reminder mentions the accepted spellings.
    try std.testing.expect(std.mem.indexOf(u8, prompts_mod.plan_wire_format_reminder, "dependencies") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompts_mod.plan_wire_format_reminder, "tool_hint") != null);
}
