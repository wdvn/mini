//! build.zig — Build system for mini-agent.
//!
//! ## Targets
//!   zig build              → zig-out/bin/mini (native)
//!   zig build run          → build and run interactive REPL
//!   zig build run -- -e .. → build and run single-shot
//!
//! ## Cross-compile
//!   zig build -Dtarget=x86_64-linux-gnu
//!   zig build -Dtarget=aarch64-linux-gnu
//! ## Dependencies
//!   QuickJS    — embedded JavaScript VM (CodeAct, statically linked)
//!   libsqlite3 — (reserved for future history persistence)

const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // -----------------------------------------------------------------------
    // Build info: timestamp + metadata, injected into binary via options module.
    // Value changes on each `zig build` invocation → cache is invalidated,
    // and binary always reflects the timestamp of the latest build.
    // -----------------------------------------------------------------------
    const now_ts = std.Io.Timestamp.now(b.graph.io, .real);
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "build_time", formatBuildTime(b.allocator, now_ts.toSeconds()));
    build_info.addOption([]const u8, "optimize_mode", @tagName(optimize));
    build_info.addOption([]const u8, "target_triple", target.result.zigTriple(b.allocator) catch "unknown");
    build_info.addOption([]const u8, "zig_version", builtin.zig_version_string);

    const quickjs_dep = b.dependency("quickjs", .{});
    const qjs_path = quickjs_dep.path("");

    const qjs_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    qjs_mod.addCSourceFiles(.{
        .root = qjs_path,
        .files = &.{
            "quickjs.c",
            "libregexp.c",
            "libunicode.c",
            "cutils.c",
            "libbf.c",
        },
        .flags = &.{
            "-D_GNU_SOURCE",
            "-DCONFIG_VERSION=\"0.8.0\"",
            "-DCONFIG_BIGNUM",
        },
    });
    qjs_mod.addIncludePath(qjs_path);

    const qjs_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "quickjs",
        .root_module = qjs_mod,
    });

    // -----------------------------------------------------------------------
    // mini-agent executable
    // -----------------------------------------------------------------------

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addIncludePath(qjs_path);
    exe_mod.linkLibrary(qjs_lib);
    exe_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    exe_mod.addOptions("build_info", build_info);

    const exe = b.addExecutable(.{
        .name = "mini",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    // -----------------------------------------------------------------------
    // Run step: `zig build run -- [args]`
    // -----------------------------------------------------------------------

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Build and run mini-agent");
    run_step.dependOn(&run_cmd.step);

    // -----------------------------------------------------------------------
    // Test step: `zig build test` (All-In-One: unit tests + testcases + E2E mock)
    // -----------------------------------------------------------------------

    const skip_e2e = b.option(bool, "skip-e2e", "Skip E2E tests with mock LLM server") orelse false;
    const test_port = b.option([]const u8, "test-port", "Port for mock LLM server (default: 8399)") orelse "8399";

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addIncludePath(qjs_path);
    test_mod.linkLibrary(qjs_lib);
    test_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    test_mod.addOptions("build_info", build_info);

    // "mini" module for testcases/ import (rooted at src/main.zig)
    const testcase_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_codeact_security.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    testcase_mod.addImport("mini", test_mod);
    testcase_mod.addIncludePath(qjs_path);
    testcase_mod.linkLibrary(qjs_lib);
    testcase_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });

    // 1. Unit tests (src/main.zig)
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);

    // 2. Integration / Security testcases (testcases/test_codeact_security.zig)
    const testcase_tests = b.addTest(.{ .root_module = testcase_mod });
    const run_testcase_tests = b.addRunArtifact(testcase_tests);

    // 3. Workspace Context testcases (testcases/test_workspace_context.zig)
    const ws_ctx_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_workspace_context.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ws_ctx_mod.addImport("mini", test_mod);
    ws_ctx_mod.addIncludePath(qjs_path);
    ws_ctx_mod.linkLibrary(qjs_lib);
    ws_ctx_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const ws_ctx_tests = b.addTest(.{ .root_module = ws_ctx_mod });
    const run_ws_ctx_tests = b.addRunArtifact(ws_ctx_tests);

    // 3c. Deferred Tool Loading testcases
    const deferred_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_deferred_tool_loading.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    deferred_mod.addImport("mini", test_mod);
    deferred_mod.addIncludePath(qjs_path);
    deferred_mod.linkLibrary(qjs_lib);
    deferred_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const deferred_tests = b.addTest(.{ .root_module = deferred_mod });
    const run_deferred_tests = b.addRunArtifact(deferred_tests);
    const test_deferred_step = b.step("test-deferred", "Run deferred tool loading tests only");
    test_deferred_step.dependOn(&run_deferred_tests.step);

    // 3c1b. Lazy skill index testcases (issue #9)
    const skills_lazy_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_skills_lazy_index.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    skills_lazy_mod.addImport("mini", test_mod);
    skills_lazy_mod.addIncludePath(qjs_path);
    skills_lazy_mod.linkLibrary(qjs_lib);
    skills_lazy_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const skills_lazy_tests = b.addTest(.{ .root_module = skills_lazy_mod });
    const run_skills_lazy_tests = b.addRunArtifact(skills_lazy_tests);
    const test_skills_lazy_step = b.step("test-skills-lazy", "Run lazy skill index tests only");
    test_skills_lazy_step.dependOn(&run_skills_lazy_tests.step);

    // 3c1c. Observation masking testcases (issue #4)
    const obs_mask_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_observation_masking.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    obs_mask_mod.addImport("mini", test_mod);
    obs_mask_mod.addIncludePath(qjs_path);
    obs_mask_mod.linkLibrary(qjs_lib);
    obs_mask_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const obs_mask_tests = b.addTest(.{ .root_module = obs_mask_mod });
    const run_obs_mask_tests = b.addRunArtifact(obs_mask_tests);
    const test_obs_mask_step = b.step("test-obs-mask", "Run observation masking tests only");
    test_obs_mask_step.dependOn(&run_obs_mask_tests.step);

    // 3c1c2. Turn-boundary pruning testcases (stateless loop issue)
    const turn_boundary_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_turn_boundary_prune.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    turn_boundary_mod.addImport("mini", test_mod);
    turn_boundary_mod.addIncludePath(qjs_path);
    turn_boundary_mod.linkLibrary(qjs_lib);
    turn_boundary_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const turn_boundary_tests = b.addTest(.{ .root_module = turn_boundary_mod });
    const run_turn_boundary_tests = b.addRunArtifact(turn_boundary_tests);
    const test_turn_boundary_step = b.step("test-turn-boundary", "Run turn boundary pruning tests only");
    test_turn_boundary_step.dependOn(&run_turn_boundary_tests.step);

    // 3c1d. SQLite ledger_db PoC (RFC 003) — tests ledger_db.zig directly.
    const ledger_mod = b.createModule(.{
        .root_source_file = b.path("src/core/ledger_db.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ledger_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const ledger_tests = b.addTest(.{ .root_module = ledger_mod });
    const run_ledger_tests = b.addRunArtifact(ledger_tests);
    const test_ledger_step = b.step("test-ledger", "Run SQLite ledger_db PoC tests only");
    test_ledger_step.dependOn(&run_ledger_tests.step);

    // 3c2. Hook dispatcher tool_id testcases
    const hook_tool_id_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_hook_tool_id.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    hook_tool_id_mod.addImport("mini", test_mod);
    hook_tool_id_mod.addIncludePath(qjs_path);
    hook_tool_id_mod.linkLibrary(qjs_lib);
    hook_tool_id_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const hook_tool_id_tests = b.addTest(.{ .root_module = hook_tool_id_mod });
    const run_hook_tool_id_tests = b.addRunArtifact(hook_tool_id_tests);
    const test_hook_tool_id_step = b.step("test-hook-tool-id", "Run hook dispatcher tool_id tests only");
    test_hook_tool_id_step.dependOn(&run_hook_tool_id_tests.step);

    // 3d. Connect/interrupt regression (Ctrl+C must not stall on blackholed TCP)
    const connect_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_connect_interrupt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    connect_mod.addImport("mini", test_mod);
    connect_mod.addIncludePath(qjs_path);
    connect_mod.linkLibrary(qjs_lib);
    connect_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const connect_tests = b.addTest(.{ .root_module = connect_mod });
    const run_connect_tests = b.addRunArtifact(connect_tests);
    const test_connect_step = b.step("test-connect", "Run connect/interrupt regression tests only");
    test_connect_step.dependOn(&run_connect_tests.step);

    // 3e. Leak detection tests (issue #23)
    const leak_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_leak_turn.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    leak_mod.addImport("mini", test_mod);
    leak_mod.addIncludePath(qjs_path);
    leak_mod.linkLibrary(qjs_lib);
    leak_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    leak_mod.addOptions("build_info", build_info);
    const leak_tests = b.addTest(.{ .root_module = leak_mod });
    const run_leak_tests = b.addRunArtifact(leak_tests);
    const test_leak_step = b.step("test-leak", "Run issue #23 memory leak regression tests");
    test_leak_step.dependOn(&run_leak_tests.step);

    // 3f. Capabilities testcases (issue #27)
    const capabilities_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_capabilities.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capabilities_mod.addImport("mini", test_mod);
    capabilities_mod.addIncludePath(qjs_path);
    capabilities_mod.linkLibrary(qjs_lib);
    capabilities_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    capabilities_mod.addOptions("build_info", build_info);
    const capabilities_tests = b.addTest(.{ .root_module = capabilities_mod });
    const run_capabilities_tests = b.addRunArtifact(capabilities_tests);
    const test_capabilities_step = b.step("test-capabilities", "Run issue #27 model capabilities tests");
    test_capabilities_step.dependOn(&run_capabilities_tests.step);

    // 3g. Decision protocol testcases (Issue #1)
    const decision_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_decision_protocol.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    decision_proto_mod.addImport("mini", test_mod);
    decision_proto_mod.addIncludePath(qjs_path);
    decision_proto_mod.linkLibrary(qjs_lib);
    decision_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    decision_proto_mod.addOptions("build_info", build_info);
    const decision_proto_tests = b.addTest(.{ .root_module = decision_proto_mod });
    const run_decision_proto_tests = b.addRunArtifact(decision_proto_tests);
    const test_decision_step = b.step("test-decision", "Run Issue #1 decision model protocol tests");
    test_decision_step.dependOn(&run_decision_proto_tests.step);

    // 3h. Wire protocol testcases (adaptive protocol architecture)
    const wire_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_wire_protocol.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wire_proto_mod.addImport("mini", test_mod);
    wire_proto_mod.addIncludePath(qjs_path);
    wire_proto_mod.linkLibrary(qjs_lib);
    wire_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    wire_proto_mod.addOptions("build_info", build_info);
    const wire_proto_tests = b.addTest(.{ .root_module = wire_proto_mod });
    const run_wire_proto_tests = b.addRunArtifact(wire_proto_tests);
    const test_wire_proto_step = b.step("test-wire-proto", "Run WireProtocol canonical and alias parsing tests");
    test_wire_proto_step.dependOn(&run_wire_proto_tests.step);

    // 3i. Chat Completions protocol adapter testcases
    const chat_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_protocol_chat_completions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    chat_proto_mod.addImport("mini", test_mod);
    chat_proto_mod.addIncludePath(qjs_path);
    chat_proto_mod.linkLibrary(qjs_lib);
    chat_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    chat_proto_mod.addOptions("build_info", build_info);
    const chat_proto_tests = b.addTest(.{ .root_module = chat_proto_mod });
    const run_chat_proto_tests = b.addRunArtifact(chat_proto_tests);
    const test_chat_proto_step = b.step("test-chat-proto", "Run Chat Completions wire protocol adapter tests");
    test_chat_proto_step.dependOn(&run_chat_proto_tests.step);

    // 3j. Responses protocol adapter testcases
    const responses_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_protocol_responses.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    responses_proto_mod.addImport("mini", test_mod);
    responses_proto_mod.addIncludePath(qjs_path);
    responses_proto_mod.linkLibrary(qjs_lib);
    responses_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    responses_proto_mod.addOptions("build_info", build_info);
    const responses_proto_tests = b.addTest(.{ .root_module = responses_proto_mod });
    const run_responses_proto_tests = b.addRunArtifact(responses_proto_tests);
    const test_responses_proto_step = b.step("test-responses-proto", "Run Responses API wire protocol adapter tests");
    test_responses_proto_step.dependOn(&run_responses_proto_tests.step);

    // 3k. Decisions protocol adapter testcases
    const decisions_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_protocol_decisions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    decisions_proto_mod.addImport("mini", test_mod);
    decisions_proto_mod.addIncludePath(qjs_path);
    decisions_proto_mod.linkLibrary(qjs_lib);
    decisions_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    decisions_proto_mod.addOptions("build_info", build_info);
    const decisions_proto_tests = b.addTest(.{ .root_module = decisions_proto_mod });
    const run_decisions_proto_tests = b.addRunArtifact(decisions_proto_tests);
    const test_decisions_proto_step = b.step("test-decisions-proto", "Run Decisions API wire protocol adapter tests");
    test_decisions_proto_step.dependOn(&run_decisions_proto_tests.step);

    // 3l. Messages protocol adapter testcases
    const messages_proto_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_protocol_messages.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    messages_proto_mod.addImport("mini", test_mod);
    messages_proto_mod.addIncludePath(qjs_path);
    messages_proto_mod.linkLibrary(qjs_lib);
    messages_proto_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    messages_proto_mod.addOptions("build_info", build_info);
    const messages_proto_tests = b.addTest(.{ .root_module = messages_proto_mod });
    const run_messages_proto_tests = b.addRunArtifact(messages_proto_tests);
    const test_messages_proto_step = b.step("test-messages-proto", "Run Messages API wire protocol adapter tests");
    test_messages_proto_step.dependOn(&run_messages_proto_tests.step);

    // 3m. Adaptive client testcases
    const adaptive_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_adaptive_client.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    adaptive_mod.addImport("mini", test_mod);
    adaptive_mod.addIncludePath(qjs_path);
    adaptive_mod.linkLibrary(qjs_lib);
    adaptive_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    adaptive_mod.addOptions("build_info", build_info);
    const adaptive_tests = b.addTest(.{ .root_module = adaptive_mod });
    const run_adaptive_tests = b.addRunArtifact(adaptive_tests);
    const test_adaptive_step = b.step("test-adaptive", "Run AdaptiveClient integration tests");
    test_adaptive_step.dependOn(&run_adaptive_tests.step);

    // 3n. Reasoning/thinking stripping from multi-turn history testcases (Issue #5)
    const strip_thinking_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_strip_thinking_history.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    strip_thinking_mod.addImport("mini", test_mod);
    strip_thinking_mod.addIncludePath(qjs_path);
    strip_thinking_mod.linkLibrary(qjs_lib);
    strip_thinking_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    strip_thinking_mod.addOptions("build_info", build_info);
    const strip_thinking_tests = b.addTest(.{ .root_module = strip_thinking_mod });
    const run_strip_thinking_tests = b.addRunArtifact(strip_thinking_tests);
    const test_strip_thinking_step = b.step("test-strip-thinking", "Run strip thinking from history tests");
    test_strip_thinking_step.dependOn(&run_strip_thinking_tests.step);

    // 4. Linux parent-death regression for managed process groups
    const parent_death_exe = b.addExecutable(.{
        .name = "test-process-parent-death",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testcases/test_process_parent_death.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_parent_death = b.addRunArtifact(parent_death_exe);
    run_parent_death.addArtifactArg(exe);
    run_parent_death.stdio = .inherit;

    const test_parent_death_step = b.step(
        "test-process-parent-death",
        "Verify managed process groups die with their parent",
    );
    test_parent_death_step.dependOn(&run_parent_death.step);

    // 5. Subagent watchdog-SIGKILL / child.wait BADF regression
    const race_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_subagent_wait_race.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    race_mod.addImport("mini", test_mod);
    race_mod.addIncludePath(qjs_path);
    race_mod.linkLibrary(qjs_lib);
    race_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const race_exe = b.addExecutable(.{ .name = "test-subagent-wait-race", .root_module = race_mod });
    const run_race = b.addRunArtifact(race_exe);
    run_race.stdio = .inherit;

    const test_race_step = b.step("test-race", "Repro subagent watchdog-SIGKILL / child.wait BADF race");
    test_race_step.dependOn(&run_race.step);

    // test-unit step: run unit tests and testcases only
    const test_unit_step = b.step("test-unit", "Run unit tests & testcases only (without E2E mock)");
    test_unit_step.dependOn(&run_tests.step);
    test_unit_step.dependOn(&run_testcase_tests.step);
    test_unit_step.dependOn(&run_ws_ctx_tests.step);
    test_unit_step.dependOn(&run_deferred_tests.step);
    test_unit_step.dependOn(&run_skills_lazy_tests.step);
    test_unit_step.dependOn(&run_obs_mask_tests.step);
    test_unit_step.dependOn(&run_turn_boundary_tests.step);
    test_unit_step.dependOn(&run_connect_tests.step);
    test_unit_step.dependOn(&run_leak_tests.step);
    test_unit_step.dependOn(&run_capabilities_tests.step);
    test_unit_step.dependOn(&run_decision_proto_tests.step);
    test_unit_step.dependOn(&run_wire_proto_tests.step);
    test_unit_step.dependOn(&run_chat_proto_tests.step);
    test_unit_step.dependOn(&run_responses_proto_tests.step);
    test_unit_step.dependOn(&run_decisions_proto_tests.step);
    test_unit_step.dependOn(&run_messages_proto_tests.step);
    test_unit_step.dependOn(&run_adaptive_tests.step);
    test_unit_step.dependOn(&run_strip_thinking_tests.step);
    test_unit_step.dependOn(&run_parent_death.step);
    test_unit_step.dependOn(&run_hook_tool_id_tests.step);

    // 3. E2E tests with mock LLM server
    const run_e2e = b.addSystemCommand(&.{
        "bash",
        "scripts/run_tests_with_mock.sh",
        "--e2e-only",
    });
    run_e2e.addArtifactArg(exe);
    run_e2e.addArg(test_port);
    run_e2e.stdio = .inherit;
    run_e2e.step.dependOn(b.getInstallStep());

    // test-e2e step: run E2E tests only
    const test_e2e_step = b.step("test-e2e", "Run E2E tests only with mock LLM server");
    test_e2e_step.dependOn(&run_e2e.step);

    // Main test step: ALL-IN-ONE (unit tests -> testcases -> E2E mock LLM)
    const test_step = b.step("test", "Run all-in-one test suite (unit tests + testcases + mock LLM E2E)");
    test_step.dependOn(test_unit_step);
    if (!skip_e2e) {
        // Ensure unit tests finish successfully before running E2E
        run_e2e.step.dependOn(test_unit_step);
        test_step.dependOn(&run_e2e.step);
    }
}

/// Format Unix timestamp to "YYYY-MM-DD HH:MM:SS UTC" (independent of libc).
fn formatBuildTime(alloc: std.mem.Allocator, ts: i64) []const u8 {
    const epoch: u64 = if (ts > 0) @intCast(ts) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = epoch };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "unknown";
}
