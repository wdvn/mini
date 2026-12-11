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
                    "-fno-sanitize=undefined",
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
    // Disable Clang UBSan traps on third-party QuickJS C sources: QuickJS's
    // intrusive list macros (`list_for_each_safe`/`container_of`) trip Clang's
    // `ud1` UBSan trap in `JS_FreeRuntime` on x86_64-linux-musl ReleaseSafe (#34).
    // Also define -DNDEBUG for non-Debug builds so QuickJS debug asserts are off.
    const qjs_flags: []const []const u8 = if (optimize == .Debug) &.{
        "-D_GNU_SOURCE",
        "-DCONFIG_VERSION=\"0.8.0\"",
        "-DCONFIG_BIGNUM",
        "-fno-sanitize=undefined",
    } else &.{
        "-D_GNU_SOURCE",
        "-DCONFIG_VERSION=\"0.8.0\"",
        "-DCONFIG_BIGNUM",
        "-DNDEBUG",
        "-fno-sanitize=undefined",
    };
    qjs_mod.addCSourceFiles(.{
        .root = qjs_path,
        .files = &.{
            "quickjs.c",
            "libregexp.c",
            "libunicode.c",
            "cutils.c",
            "libbf.c",
        },
        .flags = qjs_flags,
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
    const pm_filter = b.option(bool, "pm-only", "filter to process_manager killJob test");
    const unit_filter = b.option(
        []const u8,
        "unit-filter",
        "Only run unit tests whose name contains this substring (e.g. -Dunit-filter=settleOnTurnEnd)",
    );
    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = if (pm_filter orelse false)
            &.{"killJob terminates background descendants"}
        else if (unit_filter) |f|
            &.{f}
        else
            &.{},
    });
    const run_tests = b.addRunArtifact(unit_tests);
    // `test-unit` aggregates every suite, so debugging one filter would still
    // build all of them. This narrow step runs only the `src/` unit binary.
    const unit_only_step = b.step("test-unit-only", "Run only src/ unit tests (use -Dunit-filter=... to narrow)");

    // 2. Integration / Security testcases (testcases/test_codeact_security.zig)
    const testcase_tests = b.addTest(.{ .root_module = testcase_mod });
    const run_testcase_tests = b.addRunArtifact(testcase_tests);

    // --- Testcase suites -------------------------------------------------
    // Every testcases/*.zig suite is one declarative row: a module rooted at
    // the `mini` module (src/main.zig). Optional flags:
    //   step_name / desc : expose a dedicated `zig build <step_name>` target
    //   build_info       : inject the build_info options module
    //   link_qjs         : add the QuickJS include path + static lib
    //   metrics_step     : also run under `zig build test-metrics`
    //   inherit          : run as an executable (stdio inherited), not b.addTest
    //   skip_unit        : keep out of the `test-unit` aggregate
    const suites = [_]Suite{
        .{ .file = "test_workspace_context.zig", .link_qjs = true },
        .{ .file = "test_deferred_tool_loading.zig", .link_qjs = true, .step_name = "test-deferred", .desc = "Run deferred tool loading tests only" },
        .{ .file = "test_tool_search_ranking.zig", .link_qjs = true, .step_name = "test-tool-search", .desc = "Run tool_search ranking/limit tests only (issues #56, #57)" },
        .{ .file = "test_skills_lazy_index.zig", .link_qjs = true, .step_name = "test-skills-lazy", .desc = "Run lazy skill index tests only" },
        .{ .file = "test_hook_tool_id.zig", .link_qjs = true, .step_name = "test-hook-tool-id", .desc = "Run hook dispatcher tool_id tests only" },
        .{ .file = "test_connect_interrupt.zig", .link_qjs = true, .step_name = "test-connect", .desc = "Run connect/interrupt regression tests only" },
        .{ .file = "test_leak_turn.zig", .link_qjs = true, .build_info = true, .step_name = "test-leak", .desc = "Run issue #23 memory leak regression tests" },
        .{ .file = "test_capabilities.zig", .link_qjs = true, .build_info = true, .step_name = "test-capabilities", .desc = "Run issue #27 model capabilities tests" },
        .{ .file = "test_decision_protocol.zig", .link_qjs = true, .build_info = true, .step_name = "test-decision", .desc = "Run Issue #1 decision model protocol tests" },
        .{ .file = "test_wire_protocol.zig", .link_qjs = true, .build_info = true, .step_name = "test-wire-proto", .desc = "Run WireProtocol canonical and alias parsing tests" },
        .{ .file = "test_protocol_chat_completions.zig", .link_qjs = true, .build_info = true, .step_name = "test-chat-proto", .desc = "Run Chat Completions wire protocol adapter tests" },
        .{ .file = "test_protocol_responses.zig", .link_qjs = true, .build_info = true, .step_name = "test-responses-proto", .desc = "Run Responses API wire protocol adapter tests" },
        .{ .file = "test_protocol_decisions.zig", .link_qjs = true, .build_info = true, .step_name = "test-decisions-proto", .desc = "Run Decisions API wire protocol adapter tests" },
        .{ .file = "test_protocol_messages.zig", .link_qjs = true, .build_info = true, .step_name = "test-messages-proto", .desc = "Run Messages API wire protocol adapter tests" },
        .{ .file = "test_adaptive_client.zig", .link_qjs = true, .build_info = true, .step_name = "test-adaptive", .desc = "Run AdaptiveClient integration tests" },
        .{ .file = "test_strip_thinking_history.zig", .link_qjs = true, .build_info = true, .step_name = "test-strip-thinking", .desc = "Run strip thinking from history tests" },
        .{ .file = "test_session_identity_and_stats.zig", .link_qjs = true, .step_name = "test-session-identity", .desc = "Run session identity + stats schema regression tests only (mini#62, mini#63)" },
        .{ .file = "test_act_logger.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_args.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_backend_edge_cases.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_backend_error_inplace.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_basic.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_clean_exit_leak.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_codeact_as_tool.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_codeact_security.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_codeact_vm_isolation.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_durable_task.zig", .link_qjs = true, .build_info = true, .step_name = "test-durable", .desc = "Run durable task layer tests only (issues #84-#87)" },
        .{ .file = "test_dynamic_thinking.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_editor.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_editor_multiline.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_exe.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_https_redirect.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_js_provider.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_leak_exit.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_leak_exit2.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_mcp_pipe_race.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_openai_dual_protocol.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_parse.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_parse2.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_plan_executor.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_integration.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_monitor.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_parser.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_prompt_format.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_rfc024_bench.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_plan_store.zig", .link_qjs = true, .build_info = true, .plan_step = true },
        .{ .file = "test_procedural_graph.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_process_parent_death.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_prompts_mod.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_rfc000_validation.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_session_diagnostics.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_signals.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_skills_multitier.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_sse_tls.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_term.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_tool_call_timeout.zig", .link_qjs = true, .build_info = true, .step_name = "test-tool-timeout", .desc = "Run per-tool-call timeout tests only" },
        .{ .file = "test_time.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_ui_chat_stream.zig", .link_qjs = true, .build_info = true },
        .{ .file = "test_provider_profiles.zig", .link_qjs = true, .build_info = true, .step_name = "test-provider-profiles", .desc = "Run provider profile registry tests" },
        .{ .file = "test_layered_context.zig", .link_qjs = true, .build_info = true, .step_name = "test-layered", .desc = "Run layered context (clearing/micro-compact/compaction/policy) tests" },
        .{ .file = "test_metrics_shadow.zig", .metrics_step = true },
        .{ .file = "test_metrics_read.zig", .metrics_step = true },
        .{ .file = "test_metrics_stats.zig", .metrics_step = true },
        .{ .file = "test_metrics_sessions.zig", .metrics_step = true },
        .{ .file = "test_metrics_retention.zig", .metrics_step = true },
        .{ .file = "test_metrics_cutover.zig", .metrics_step = true, .skip_unit = true },
    };

    var unit_deps: std.ArrayListUnmanaged(*std.Build.Step) = .empty;
    defer unit_deps.deinit(b.allocator);
    for ([_]*std.Build.Step{ &run_tests.step, &run_testcase_tests.step }) |dep| {
        unit_deps.append(b.allocator, dep) catch @panic("OOM");
    }

    const test_metrics_step = b.step("test-metrics", "Run metrics store shadow-write tests only");
    const test_plan_step = b.step("test-plan", "Run structured plan suites only (executor/integration/monitor/parser/store/prompt)");

    for (suites) |suite| {
        const artifact_step = buildSuite(b, .{
            .file = suite.file,
            .target = target,
            .optimize = optimize,
            .mini_mod = test_mod,
            .qjs_path = qjs_path,
            .qjs_lib = qjs_lib,
            .build_info = if (suite.build_info) build_info else null,
            .link_qjs = suite.link_qjs,
            .inherit = suite.inherit,
        });

        if (suite.step_name) |name| {
            const s = b.step(name, suite.desc orelse "Run this testcase suite");
            s.dependOn(artifact_step);
        }
        if (suite.metrics_step) test_metrics_step.dependOn(artifact_step);
        if (suite.plan_step) test_plan_step.dependOn(artifact_step);
        if (!suite.skip_unit) unit_deps.append(b.allocator, artifact_step) catch @panic("OOM");
    }

    // Linux parent-death regression for managed process groups
    const parent_death_run = b.addRunArtifact(b.addExecutable(.{
        .name = "test-process-parent-death",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testcases/test_process_parent_death.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    }));
    parent_death_run.addArtifactArg(exe);
    parent_death_run.stdio = .inherit;
    const test_parent_death_step = b.step(
        "test-process-parent-death",
        "Verify managed process groups die with their parent",
    );
    test_parent_death_step.dependOn(&parent_death_run.step);
    unit_deps.append(b.allocator, &parent_death_run.step) catch @panic("OOM");

    // Subagent watchdog-SIGKILL / child.wait BADF regression
    const race_step = buildSuite(b, .{
        .file = "test_subagent_wait_race.zig",
        .target = target,
        .optimize = optimize,
        .mini_mod = test_mod,
        .qjs_path = qjs_path,
        .qjs_lib = qjs_lib,
        .build_info = null,
        .link_qjs = true,
        .inherit = true,
    });
    const test_race_step = b.step("test-race", "Repro subagent force-kill / child.wait BADF race");
    test_race_step.dependOn(race_step);

    // test-unit step: run unit tests and testcases only
    const test_unit_step = b.step("test-unit", "Run unit tests & testcases only (without E2E mock)");
    unit_only_step.dependOn(&run_tests.step);
    for (unit_deps.items) |dep| test_unit_step.dependOn(dep);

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

/// Declarative description of one `testcases/*.zig` suite.
const Suite = struct {
    file: []const u8,
    step_name: ?[]const u8 = null,
    desc: ?[]const u8 = null,
    build_info: bool = false,
    link_qjs: bool = false,
    metrics_step: bool = false,
    plan_step: bool = false,
    inherit: bool = false,
    skip_unit: bool = false,
};

const SuiteOpts = struct {
    file: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mini_mod: *std.Build.Module,
    qjs_path: std.Build.LazyPath,
    qjs_lib: *std.Build.Step.Compile,
    build_info: ?*std.Build.Step.Options,
    link_qjs: bool,
    inherit: bool,
};

/// Build one testcase suite module and return the step that runs it.
/// `inherit` suites become executables (stdio inherited) instead of test
/// binaries, for regressions that spawn child processes.
fn buildSuite(b: *std.Build, opts: SuiteOpts) *std.Build.Step {
    const mod = b.createModule(.{
        .root_source_file = b.path(b.fmt("testcases/{s}", .{opts.file})),
        .target = opts.target,
        .optimize = opts.optimize,
        .link_libc = true,
    });
    mod.addImport("mini", opts.mini_mod);
    if (opts.link_qjs) {
        mod.addIncludePath(opts.qjs_path);
        mod.linkLibrary(opts.qjs_lib);
    }
    if (opts.build_info) |bi| mod.addOptions("build_info", bi);

    if (opts.inherit) {
        const run = b.addRunArtifact(b.addExecutable(.{
            .name = b.fmt("test-{s}", .{std.mem.trim(u8, opts.file, "test_.zig")}),
            .root_module = mod,
        }));
        run.stdio = .inherit;
        return &run.step;
    }
    const run = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    return &run.step;
}
