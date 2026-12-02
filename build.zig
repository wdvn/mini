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

    // -----------------------------------------------------------------------
    // SQLite amalgamation (RFC 002 §3.1): vendored, compiled as a static lib.
    // `metrics_sql_mod` is the ONLY module that owns the C import and the
    // library linkage; every consumer adds it by name with one addImport().
    // In Zig 0.16 a module added via addImport() inherits the linkage of its
    // own root module (verified: a consumer that only calls addImport links
    // and runs without its own linkLibrary).
    // -----------------------------------------------------------------------
    const sqlite_dep = b.dependency("sqlite3", .{});
    const sqlite_path = sqlite_dep.path(".");

    const sqlite_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_mod.addCSourceFile(.{
        .file = sqlite_dep.path("sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_DQS=0",
        },
    });
    sqlite_mod.addIncludePath(sqlite_path);

    const sqlite_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "sqlite3",
        .root_module = sqlite_mod,
    });

    // -------------------------------------------------------------------
    // qjsc codegen: compile src/tooling/mcp_http.js into a C bytecode array
    // (mcp_http_c.c) that is linked into the binary. The JS wire logic can
    // be updated without touching Zig code; the bytecode is regenerated on
    // every build so it always matches the quickjs-ng version (BC_VERSION).
    // -------------------------------------------------------------------
    const qjsc_exe = b.addExecutable(.{
        .name = "qjsc-host",
        .root_module = blk: {
            const m = b.createModule(.{
                .target = b.graph.host,
                .optimize = .Debug,
                .link_libc = true,
            });
            m.addCSourceFiles(.{
                .root = qjs_path,
                .files = &.{
                    "qjsc.c",
                    "quickjs-libc.c",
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
            m.addIncludePath(qjs_path);
            break :blk m;
        },
    });
    b.installArtifact(qjsc_exe);

    const mcp_http_js = b.path("src/tooling/mcp_http.js");
    const wf = b.addWriteFiles();
    const gen_dir = wf.getDirectory();
    _ = wf.addCopyFile(mcp_http_js, "mcp_http.js");
    // Use addArtifactArg so the run step depends on qjsc-host being installed
    // and its path is resolved by the build graph (avoids FileNotFound races
    // on clean builds where zig-out/bin/qjsc-host does not exist yet).
    const run_qjsc = b.addRunArtifact(qjsc_exe);
    run_qjsc.addArgs(&.{
        "-o",       "mcp_http_c.c",
        "-N",       "qjsc_mcp_http",
        "-m",
        "-s",
    });
    _ = run_qjsc.addFileArg(mcp_http_js);
    run_qjsc.setCwd(gen_dir);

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
    // Generated bytecode C file (from qjsc) lives in the write-files dir.
    qjs_mod.addCSourceFile(.{
        .file = gen_dir.path(b, "mcp_http_c.c"),
        .flags = &.{},
    });

    const qjs_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "quickjs",
        .root_module = qjs_mod,
    });
    // The generated mcp_http_c.c is consumed by qjs_mod — ensure qjsc runs first.
    qjs_lib.step.dependOn(&run_qjsc.step);

    // -----------------------------------------------------------------------
    // Metrics SQLite bridge (RFC 002 §3.4). Injected into every module that
    // can reach `core/metrics`. The module owns the @cImport and the
    // static-lib linkage, so consumers need no include path of their own.
    // -----------------------------------------------------------------------

    const metrics_sql_mod = b.createModule(.{
        .root_source_file = b.path("src/core/metrics/c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_sql_mod.addIncludePath(sqlite_path);
    metrics_sql_mod.linkLibrary(sqlite_lib);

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
    exe_mod.addImport("metrics_sql", metrics_sql_mod);
    exe_mod.addOptions("build_info", build_info);

    const exe = b.addExecutable(.{
        .name = "mini",
        .root_module = exe_mod,
    });
    // Ensure qjsc codegen runs before compiling the exe.
    exe.step.dependOn(&run_qjsc.step);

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
    test_mod.addImport("metrics_sql", metrics_sql_mod);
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
    const deferred_tests = b.addTest(.{ .root_module = deferred_mod });
    const run_deferred_tests = b.addRunArtifact(deferred_tests);
    const test_deferred_step = b.step("test-deferred", "Run deferred tool loading tests only");
    test_deferred_step.dependOn(&run_deferred_tests.step);

    // 3c2. tool_search ranking + limit testcases (issues #56, #57)
    const tool_search_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_tool_search_ranking.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tool_search_mod.addImport("mini", test_mod);
    tool_search_mod.addIncludePath(qjs_path);
    tool_search_mod.linkLibrary(qjs_lib);
    const tool_search_tests = b.addTest(.{ .root_module = tool_search_mod });
    const run_tool_search_tests = b.addRunArtifact(tool_search_tests);
    const test_tool_search_step = b.step("test-tool-search", "Run tool_search ranking/limit tests only (issues #56, #57)");
    test_tool_search_step.dependOn(&run_tool_search_tests.step);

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
    const skills_lazy_tests = b.addTest(.{ .root_module = skills_lazy_mod });
    const run_skills_lazy_tests = b.addRunArtifact(skills_lazy_tests);
    const test_skills_lazy_step = b.step("test-skills-lazy", "Run lazy skill index tests only");
    test_skills_lazy_step.dependOn(&run_skills_lazy_tests.step);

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
    const race_exe = b.addExecutable(.{ .name = "test-subagent-wait-race", .root_module = race_mod });
    const run_race = b.addRunArtifact(race_exe);
    run_race.stdio = .inherit;

    const test_race_step = b.step("test-race", "Repro subagent watchdog-SIGKILL / child.wait BADF race");
    test_race_step.dependOn(&run_race.step);

    // 3c2. Metrics store shadow-write testcases (RFC 002 Phase 1)
    const metrics_shadow_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_shadow.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_shadow_mod.addImport("mini", test_mod);
    const metrics_shadow_tests = b.addTest(.{ .root_module = metrics_shadow_mod });
    const run_metrics_shadow_tests = b.addRunArtifact(metrics_shadow_tests);
    const test_metrics_step = b.step("test-metrics", "Run metrics store shadow-write tests only");
    test_metrics_step.dependOn(&run_metrics_shadow_tests.step);
    // 3c3. Metrics store read-path testcases (RFC 002 Phase 2.1)
    const metrics_read_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_read.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_read_mod.addImport("mini", test_mod);
    const metrics_read_tests = b.addTest(.{ .root_module = metrics_read_mod });
    const run_metrics_read_tests = b.addRunArtifact(metrics_read_tests);
    test_metrics_step.dependOn(&run_metrics_read_tests.step);
    // 3c4. Metrics stats/aggregate testcases (RFC 002 Phase 2.1)
    const metrics_stats_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_stats.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_stats_mod.addImport("mini", test_mod);
    const metrics_stats_tests = b.addTest(.{ .root_module = metrics_stats_mod });
    const run_metrics_stats_tests = b.addRunArtifact(metrics_stats_tests);
    test_metrics_step.dependOn(&run_metrics_stats_tests.step);
    // 3c5. Metrics per-session read-path testcases (RFC 002 Phase 2.2)
    const metrics_sessions_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_sessions.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_sessions_mod.addImport("mini", test_mod);
    const metrics_sessions_tests = b.addTest(.{ .root_module = metrics_sessions_mod });
    const run_metrics_sessions_tests = b.addRunArtifact(metrics_sessions_tests);
    test_metrics_step.dependOn(&run_metrics_sessions_tests.step);
    // 3c6. Metrics retention semantics (RFC 002 Phase 3, decision 21)
    const metrics_retention_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_retention.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_retention_mod.addImport("mini", test_mod);
    const metrics_retention_tests = b.addTest(.{ .root_module = metrics_retention_mod });
    const run_metrics_retention_tests = b.addRunArtifact(metrics_retention_tests);
    test_metrics_step.dependOn(&run_metrics_retention_tests.step);
    // 3c7. Metrics cutover: which store answers (RFC 002 Phase 3.1)
    const metrics_cutover_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_metrics_cutover.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    metrics_cutover_mod.addImport("mini", test_mod);
    const metrics_cutover_tests = b.addTest(.{ .root_module = metrics_cutover_mod });
    const run_metrics_cutover_tests = b.addRunArtifact(metrics_cutover_tests);
    test_metrics_step.dependOn(&run_metrics_cutover_tests.step);

    // 3c3. Session identity + stats schema regression guards (mini#62, mini#63)
    const session_identity_mod = b.createModule(.{
        .root_source_file = b.path("testcases/test_session_identity_and_stats.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    session_identity_mod.addImport("mini", test_mod);
    session_identity_mod.addIncludePath(qjs_path);
    session_identity_mod.linkLibrary(qjs_lib);
    const session_identity_tests = b.addTest(.{ .root_module = session_identity_mod });
    const run_session_identity_tests = b.addRunArtifact(session_identity_tests);
    const test_session_identity_step = b.step(
        "test-session-identity",
        "Run session identity + stats schema regression tests only (mini#62, mini#63)",
    );
    test_session_identity_step.dependOn(&run_session_identity_tests.step);

    // test-unit step: run unit tests and testcases only
    const test_unit_step = b.step("test-unit", "Run unit tests & testcases only (without E2E mock)");
    test_unit_step.dependOn(&run_tests.step);
    test_unit_step.dependOn(&run_testcase_tests.step);
    test_unit_step.dependOn(&run_ws_ctx_tests.step);
    test_unit_step.dependOn(&run_deferred_tests.step);
    test_unit_step.dependOn(&run_tool_search_tests.step);
    test_unit_step.dependOn(&run_skills_lazy_tests.step);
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
    test_unit_step.dependOn(&run_metrics_shadow_tests.step);
    test_unit_step.dependOn(&run_metrics_read_tests.step);
    test_unit_step.dependOn(&run_metrics_stats_tests.step);
    test_unit_step.dependOn(&run_metrics_sessions_tests.step);
    test_unit_step.dependOn(&run_metrics_retention_tests.step);
    test_unit_step.dependOn(&run_session_identity_tests.step);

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
