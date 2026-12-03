//! tools/session_diagnostics.zig — Process diagnostics & session telemetry tool.
//!
//! Provides system inspection capabilities for LLMs:
//!   - operation="list": List sessions/subagents, PID, alive status, mode (REPL vs Subagent), state.
//!   - operation="detail": Inspect journal details, executed acts, current state, error history.
//!   - operation="stats": Aggregate telemetry from the metrics store (RFC 002 Phase 2.1).
//!   - operation="kill": Safely or forcefully terminate a hanging process.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const metrics_mod = @import("../core/metrics.zig");
const process_manager = @import("../runtime/process_manager.zig");

extern fn kill(pid: std.c.pid_t, sig: c_int) c_int;

fn getSessionsDir(alloc: Allocator) ![]u8 {
    if (utils.getEnvSlice("MINI_HOME")) |mh| {
        if (mh.len > 0) return std.fmt.allocPrint(alloc, "{s}/sessions", .{mh});
    }
    if (utils.getEnvSlice("HOME")) |h| {
        return std.fmt.allocPrint(alloc, "{s}/.mini/sessions", .{h});
    }
    return alloc.dupe(u8, "./.mini/sessions");
}

pub const SessionMode = enum {
    repl,
    single_shot,
    subagent,
    unknown,
};

pub const SessionState = enum {
    idle_waiting_input,
    executing_act,
    between_acts,
    throttled,
    context_overflow,
    cancelled,
    completed,
    crashed,
    finished,
    unknown,
};

pub const SessionSummary = struct {
    pid: i32,
    is_alive: bool,
    mode: SessionMode,
    state: SessionState,
    description: []const u8,
    last_act_id: usize = 0,
    last_event_buf: [64]u8 = [_]u8{0} ** 64,
    last_event_len: usize = 0,
    last_timestamp: i64 = 0,
    error_count: usize = 0,
    total_events: usize = 0,
    last_error_code: u32 = 0,
    last_error_name_buf: [48]u8 = [_]u8{0} ** 48,
    last_error_name_len: usize = 0,
    last_error_msg_buf: [256]u8 = [_]u8{0} ** 256,
    last_error_msg_len: usize = 0,

    // Plan-methodology event counts (scanned from journal lines).
    plan_phase_changed: usize = 0,
    plan_step_verified: usize = 0,
    plan_review_outcome: usize = 0,
    skill_loaded: usize = 0,
    post_compact_reinject: usize = 0,

    pub fn lastEvent(self: *const SessionSummary) []const u8 {
        if (self.last_event_len == 0) return "unknown";
        return self.last_event_buf[0..self.last_event_len];
    }

    pub fn setLastEvent(self: *SessionSummary, ev: []const u8) void {
        const copy_len = @min(ev.len, self.last_event_buf.len);
        @memcpy(self.last_event_buf[0..copy_len], ev[0..copy_len]);
        self.last_event_len = copy_len;
    }

    pub fn lastErrorName(self: *const SessionSummary) []const u8 {
        if (self.last_error_name_len == 0) return "";
        return self.last_error_name_buf[0..self.last_error_name_len];
    }

    pub fn lastErrorMessage(self: *const SessionSummary) []const u8 {
        if (self.last_error_msg_len == 0) return "";
        return self.last_error_msg_buf[0..self.last_error_msg_len];
    }
};

/// Liveness probe for a session PID.
///
/// Delegates to `process_manager.isProcessAlive`, which rejects zombies by
/// reading the process state from `/proc/<pid>/stat`. A bare `kill(pid, 0)`
/// succeeds for zombie processes (they still own their PID slot until reaped),
/// so a finished-but-unreaped session would be reported as "running" forever
/// and never swept — the leak described in wdvn/mini#75.
fn checkIsAlive(io: std.Io, pid: i32) bool {
    if (pid <= 0) return false;
    return process_manager.isProcessAlive(io, pid);
}

fn detectSessionMode(alloc: Allocator, io: std.Io, pid: i32) SessionMode {
    var proc_buf: [64]u8 = undefined;
    const cmdline_path = std.fmt.bufPrint(&proc_buf, "/proc/{d}/cmdline", .{pid}) catch return .unknown;

    const file = std.Io.Dir.cwd().openFile(io, cmdline_path, .{}) catch return .unknown;
    defer file.close(io);

    var buf: [512]u8 = undefined;
    const n = file.readStreaming(io, &.{&buf}) catch return .unknown;
    const cmdline = buf[0..n];

    _ = alloc;
    if (std.mem.indexOf(u8, cmdline, "-e") != null or std.mem.indexOf(u8, cmdline, "--exec") != null) {
        return .single_shot;
    }
    if (std.mem.indexOf(u8, cmdline, "mini") != null) {
        return .repl;
    }
    return .unknown;
}

fn extractRecentErrorDetails(summary: *SessionSummary, err_line: []const u8) void {
    // PSEUDOCODE: Parse http_code, error_name, and error message into summary buffers.
    if (json.findInt(err_line, "http_code", u32)) |code| {
        summary.last_error_code = code;
    }
    if (json.findString(err_line, "error_name")) |name| {
        const copy_len = @min(name.len, summary.last_error_name_buf.len);
        @memcpy(summary.last_error_name_buf[0..copy_len], name[0..copy_len]);
        summary.last_error_name_len = copy_len;
    }
    if (json.findString(err_line, "server_error") orelse json.findString(err_line, "message")) |msg| {
        const copy_len = @min(msg.len, summary.last_error_msg_buf.len);
        @memcpy(summary.last_error_msg_buf[0..copy_len], msg[0..copy_len]);
        summary.last_error_msg_len = copy_len;
    }
}

fn evaluateAliveState(summary: *SessionSummary, last_ev: []const u8) void {
    // PSEUDOCODE: Determine operational state for running process based on last event.
    if (std.mem.eql(u8, last_ev, "task_completed")) {
        if (summary.mode == .repl) {
            summary.state = .idle_waiting_input;
            summary.description = "REPL session idle, waiting for command at You >";
        } else {
            summary.state = .completed;
            summary.description = "Task completed successfully.";
        }
    } else if (std.mem.eql(u8, last_ev, "task_interrupted")) {
        summary.state = .cancelled;
        summary.description = "Task interrupted by user (Ctrl+C).";
    } else if (std.mem.eql(u8, last_ev, "llm_call_throttled")) {
        summary.state = .throttled;
        summary.description = "Backend rate limited (429/503), waiting for retry";
    } else if (std.mem.eql(u8, last_ev, "llm_context_overflow")) {
        summary.state = .context_overflow;
        summary.description = "Context limit exceeded, compressing context via MemAct";
    } else if (std.mem.eql(u8, last_ev, "act_started")) {
        summary.state = .executing_act;
        summary.description = "Executing Act (waiting for LLM stream or tool execution)";
    } else if (std.mem.eql(u8, last_ev, "act_completed")) {
        summary.state = .between_acts;
        summary.description = "Latest Act completed, preparing for next Act";
    } else if (std.mem.eql(u8, last_ev, "act_failed")) {
        summary.state = .crashed;
        summary.description = "Act encountered an error";
    } else {
        summary.state = .executing_act;
        summary.description = "Operating normally";
    }
}

fn evaluateExitedState(summary: *SessionSummary, last_ev: []const u8) void {
    // PSEUDOCODE: Determine final state for terminated process based on last event.
    if (std.mem.eql(u8, last_ev, "task_completed")) {
        summary.state = .completed;
        summary.description = "Process completed and exited normally.";
    } else if (std.mem.eql(u8, last_ev, "task_interrupted")) {
        summary.state = .cancelled;
        summary.description = "Process stopped due to user interruption (Ctrl+C).";
    } else if (std.mem.eql(u8, last_ev, "act_failed") or std.mem.eql(u8, last_ev, "llm_call_throttled")) {
        summary.state = .crashed;
        summary.description = "Process stopped due to backend error / retry limit reached.";
    } else {
        summary.state = .finished;
        summary.description = "Process finished / stopped.";
    }
}

fn scanJournalLines(summary: *SessionSummary, content: []const u8) struct { last_line: ?[]const u8, err_line: ?[]const u8 } {
    // PSEUDOCODE: Scan lines to count events, errors, and extract last lines.
    // Also count plan-methodology events by matching "event_type":"<name>".
    var line_it = std.mem.splitScalar(u8, content, '\n');
    var last_non_empty: ?[]const u8 = null;
    var last_err: ?[]const u8 = null;

    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        summary.total_events += 1;
        last_non_empty = trimmed;

        if (std.mem.indexOf(u8, trimmed, "\"error_detail\":null") == null and std.mem.indexOf(u8, trimmed, "\"error_detail\":") != null) {
            summary.error_count += 1;
            last_err = trimmed;
        }

        // Tally plan-methodology events for the diagnostics section.
        if (std.mem.indexOf(u8, trimmed, "\"event_type\":\"plan_phase_changed\"") != null) summary.plan_phase_changed += 1;
        if (std.mem.indexOf(u8, trimmed, "\"event_type\":\"plan_step_verified\"") != null) summary.plan_step_verified += 1;
        if (std.mem.indexOf(u8, trimmed, "\"event_type\":\"plan_review_outcome\"") != null) summary.plan_review_outcome += 1;
        if (std.mem.indexOf(u8, trimmed, "\"event_type\":\"skill_loaded\"") != null) summary.skill_loaded += 1;
        if (std.mem.indexOf(u8, trimmed, "\"event_type\":\"post_compact_reinject\"") != null) summary.post_compact_reinject += 1;
    }
    return .{ .last_line = last_non_empty, .err_line = last_err };
}

fn applyScannedJournal(summary: *SessionSummary, scanned: anytype, is_alive: bool) void {
    if (scanned.last_line) |last_line| {
        if (json.findString(last_line, "event_type")) |ev| summary.setLastEvent(ev);
        if (json.findInt(last_line, "act_id", usize)) |act_id| summary.last_act_id = act_id;
        if (json.findInt(last_line, "timestamp", i64)) |ts| summary.last_timestamp = ts;
    }
    if (scanned.err_line) |err_line| {
        extractRecentErrorDetails(summary, err_line);
    }
    if (is_alive) {
        evaluateAliveState(summary, summary.lastEvent());
    } else {
        evaluateExitedState(summary, summary.lastEvent());
    }
}

pub fn analyzeJournal(alloc: Allocator, io: std.Io, file_path: []const u8, pid: i32) !SessionSummary {
    // PSEUDOCODE:
    // 1. Detect process liveness and execution mode.
    // 2. Open journal file and handle empty file.
    // 3. Scan lines for event counts, timestamps, and error details.
    // 4. Evaluate operational state and description.
    const is_alive = checkIsAlive(io, pid);
    const mode = if (is_alive) detectSessionMode(alloc, io, pid) else .unknown;

    const file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    const file_size: usize = @intCast(stat.size);

    var summary = SessionSummary{
        .pid = pid,
        .is_alive = is_alive,
        .mode = mode,
        .state = .unknown,
        .description = "",
        .last_act_id = 0,
        .last_timestamp = 0,
        .error_count = 0,
        .total_events = 0,
    };

    if (file_size == 0) {
        summary.state = if (is_alive) .executing_act else .finished;
        summary.description = if (is_alive) "Process is starting up..." else "Empty log file.";
        return summary;
    }

    const read_size = @min(file_size, 512 * 1024);
    const buf = try alloc.alloc(u8, read_size);
    defer alloc.free(buf);

    const n = try utils.readAll(io, file, buf);
    const scanned = scanJournalLines(&summary, buf[0..n]);
    applyScannedJournal(&summary, scanned, is_alive);
    return summary;
}

/// Builds a `SessionSummary` from the metrics store instead of the journal.
///
/// This is the Phase 2.2 read path for `list`/`detail`. It is a *mapping*, not a
/// second implementation: every field it fills comes from the same event or the
/// same `err` row the JSONL scan would have read, and the state/description text
/// is produced by the very same `evaluateAliveState`/`evaluateExitedState` — so
/// the two sources cannot disagree about what "between acts" means.
///
/// What stays outside the database, deliberately:
///   - **Liveness.** `kill(pid, 0)` is the only truthful answer and PID reuse
///     makes a stored one wrong in both directions.
///   - **Mode.** `/proc/<pid>/cmdline` knows whether this is a REPL, a `-e` run
///     or a subagent; `session.mode` records what the *backend* was started as
///     and is stale the moment the process exits.
fn summaryFromStore(alloc: Allocator, io: std.Io, pid: i32, stored: *const metrics_mod.sessions.StoreSession) SessionSummary {
    const is_alive = checkIsAlive(io, pid);
    const mode: SessionMode = if (is_alive) detectSessionMode(alloc, io, pid) else .unknown;

    var summary = SessionSummary{
        .pid = pid,
        .is_alive = is_alive,
        .mode = mode,
        .state = .unknown,
        .description = "",
        .last_act_id = if (stored.last_act_id) |a| @intCast(@max(a, 0)) else 0,
        .last_timestamp = stored.last_ts orelse 0,
        .error_count = @intCast(@max(stored.error_count, 0)),
        .total_events = @intCast(@max(stored.total_events, 0)),
        .plan_phase_changed = @intCast(@max(stored.plan_phase_changed, 0)),
        .plan_step_verified = @intCast(@max(stored.plan_step_verified, 0)),
        .plan_review_outcome = @intCast(@max(stored.plan_review_outcome, 0)),
        .skill_loaded = @intCast(@max(stored.skill_loaded, 0)),
        .post_compact_reinject = @intCast(@max(stored.post_compact_reinject, 0)),
    };
    if (stored.last_event) |ev| summary.setLastEvent(ev);
    if (stored.last_error_name) |n| {
        const copy_len = @min(n.len, summary.last_error_name_buf.len);
        @memcpy(summary.last_error_name_buf[0..copy_len], n[0..copy_len]);
        summary.last_error_name_len = copy_len;
    }
    if (stored.last_error_msg) |m| {
        const copy_len = @min(m.len, summary.last_error_msg_buf.len);
        @memcpy(summary.last_error_msg_buf[0..copy_len], m[0..copy_len]);
        summary.last_error_msg_len = copy_len;
    }
    if (stored.last_error_http) |code| summary.last_error_code = @intCast(@max(code, 0));

    if (is_alive) {
        evaluateAliveState(&summary, summary.lastEvent());
    } else {
        evaluateExitedState(&summary, summary.lastEvent());
    }
    return summary;
}

/// Loads one session's summary, preferring the metrics store.
///
/// Returns null only when *neither* source knows the session, which is the one
/// case where the caller must render "not found". The fallback is decided per
/// PID rather than globally because the store is a shadow that started empty
/// (no backfill, decision 11): a journal-only session from last week and a
/// mirrored session from today coexist, and `list` must show both.
///
/// `store` is opened once by the caller and reused across the whole listing: a
/// `list` over 30 journals must not open 30 SQLite connections.
fn loadSummary(
    alloc: Allocator,
    io: std.Io,
    store: ?*metrics_mod.db.Db,
    journal_path: []const u8,
    pid: i32,
) ?SessionSummary {
    if (store) |db| {
        var maybe = metrics_mod.sessions.loadSession(db, alloc, pid) catch null;
        if (maybe) |*stored| {
            defer stored.deinit();
            return summaryFromStore(alloc, io, pid, stored);
        }
    }
    return analyzeJournal(alloc, io, journal_path, pid) catch null;
}

fn formatSessionTableRow(alloc: Allocator, w: *utils.BufWriter, summary: SessionSummary) !void {
    // PSEUDOCODE: Format session properties into a markdown table row.
    const alive_str = if (summary.is_alive) "🟢 **ALIVE**" else "⚪ DEAD";
    const mode_str = switch (summary.mode) {
        .repl => "REPL (interactive)",
        .single_shot => "Single-shot (-e)",
        .subagent => "Sub-agent",
        .unknown => "Unknown",
    };
    const state_str = switch (summary.state) {
        .idle_waiting_input => "💤 `idle`",
        .executing_act => "⚡ `running`",
        .between_acts => "⏳ `between`",
        .throttled => "⚠️ `throttled`",
        .context_overflow => "🔄 `overflow`",
        .cancelled => "⏹ `cancelled`",
        .completed => "✓ `completed`",
        .crashed => "❌ `crashed`",
        .finished => "⚪ `finished`",
        .unknown => "`unknown`",
    };

    const err_str = if (summary.error_count > 0)
        try std.fmt.allocPrint(alloc, "🔴 {d}", .{summary.error_count})
    else
        try alloc.dupe(u8, "0");
    defer alloc.free(err_str);

    try w.print("| `{d}` | {s} | {s} | {s} | Act {d} | {s} | {s} |\n", .{
        summary.pid,
        alive_str,
        mode_str,
        state_str,
        summary.last_act_id,
        err_str,
        summary.description,
    });
}

/// List all recent sessions.
///
/// The index is whatever the authoritative backend knows (RFC 002 Phase 3.1):
/// with `MINI_LEDGER_BACKEND=sqlite` (default) the `session` table names the PIDs
/// and the store fills every row; with `jsonl` the journal directory does, which
/// is the pre-Phase-3 behaviour unchanged.
///
/// Both are needed, even after the flip. No backfill (decision 11) means the
/// store starts empty and a journal from last week must still be listed, so the
/// directory is merged in — but only as a *supplement*, and only for PIDs the
/// store does not answer for. That ordering is what keeps the listing correct
/// once Phase 3.2 deletes journals: a deleted journal no longer removes a
/// session from the list, because the store was already the index.
pub fn listSessions(alloc: Allocator, io: std.Io) ![]u8 {
    // PSEUDOCODE:
    // 1. Open the store when the active backend is sqlite.
    // 2. Seed the PID list from the store's `session` table (newest first).
    // 3. Merge in PIDs that only have a journal on disk (store absent, pre-3.1
    //    history, or a session whose stream was evicted).
    // 4. Fill one row per PID through `loadSummary` (store first, journal else).
    const sessions_dir = try getSessionsDir(alloc);
    defer alloc.free(sessions_dir);

    var store = switch (metrics_mod.backend.active()) {
        .sqlite => metrics_mod.sessions.openStore(alloc, io),
        // The pre-Phase-3 path must not even open the file: on a machine without
        // one, `openStore` correctly returns null, but the flag is also the way
        // to prove the two paths differ, so it must not touch the store at all.
        .jsonl => null,
    };
    defer if (store) |*db| db.close();

    var w = utils.BufWriter.init(alloc);
    defer w.deinit();

    try w.print("## Sessions & Subprocesses List (~/.mini/sessions)\n\n", .{});
    try w.print("| PID | Alive | Mode | State | Last Act | Errors | Details |\n|---|---|---|---|---|---|---|\n", .{});

    var pids: std.ArrayList(i32) = .empty;
    defer pids.deinit(alloc);

    if (store) |*db| {
        const stored_pids = metrics_mod.sessions.listPids(db, alloc) catch &.{};
        defer alloc.free(stored_pids);
        try pids.appendSlice(alloc, stored_pids);
    }

    // Supplement: PIDs with a journal on disk that the store did not name.
    if (std.Io.Dir.cwd().openDir(io, sessions_dir, .{ .iterate = true })) |dir_value| {
        var dir = dir_value;
        defer dir.close(io);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "journal_") or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const pid = std.fmt.parseInt(i32, entry.name[8 .. entry.name.len - 6], 10) catch continue;
            // A store-named PID is already listed at its newest session; adding
            // the file again would print the same PID twice.
            if (std.mem.indexOfScalar(i32, pids.items, pid) != null) continue;
            try pids.append(alloc, pid);
        }
    } else |err| {
        // With the store authoritative, an unreadable directory is only the loss
        // of the legacy supplement, so it stays quiet — that is also the state a
        // `--vacuum-legacy`'d install is in. Under `jsonl` the directory *is* the
        // index, so an unreadable one is the same hard error it always was.
        if (store == null) return std.fmt.allocPrint(alloc, "Could not open sessions directory: {s} ({s})", .{ sessions_dir, @errorName(err) });
    }

    var count: usize = 0;
    for (pids.items) |pid| {
        var path_buf: [512]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "{s}/journal_{d}.jsonl", .{ sessions_dir, pid }) catch continue;

        const summary = loadSummary(alloc, io, if (store) |*db| db else null, full_path, pid) orelse continue;
        count += 1;
        try formatSessionTableRow(alloc, &w, summary);
    }

    if (count == 0) {
        try w.writeAll("\n*(No sessions found in the metrics store or the journals directory)*\n");
    }

    return alloc.dupe(u8, w.list.items);
}

fn formatEventLine(w: *utils.BufWriter, line: []const u8) !void {
    // PSEUDOCODE: Format single journal event line with status icon and error metadata.
    const act_id = json.findInt(line, "act_id", usize) orelse 0;
    const ev = json.findString(line, "event_type") orelse "event";
    const desc = json.findString(line, "description") orelse "";
    const has_err = std.mem.indexOf(u8, line, "\"error_detail\":null") == null and
        std.mem.indexOf(u8, line, "\"error_detail\":") != null;

    const icon = if (std.mem.eql(u8, ev, "act_completed") or std.mem.eql(u8, ev, "task_completed"))
        "✓"
    else if (std.mem.eql(u8, ev, "task_interrupted"))
        "⏹"
    else if (has_err or std.mem.eql(u8, ev, "act_failed"))
        "⚠️"
    else
        "⚡";

    if (has_err) {
        const http_code = json.findInt(line, "http_code", u32) orelse 0;
        const err_msg = json.findString(line, "server_error") orelse json.findString(line, "message");
        if (http_code > 0 and err_msg != null) {
            try w.print("- {s} `[Act {d}]` **`{s}`**: {s} *(HTTP {d}: {s})*\n", .{ icon, act_id, ev, desc, http_code, err_msg.? });
            return;
        }
    }
    try w.print("- {s} `[Act {d}]` **`{s}`**: {s}\n", .{ icon, act_id, ev, desc });
}

fn printRecentEventsTail(alloc: Allocator, io: std.Io, w: *utils.BufWriter, full_path: []const u8) !void {
    // PSEUDOCODE: Read file tail and print up to 10 recent events via formatEventLine.
    try w.print("### Recent Events (Journal Tail):\n\n", .{});
    const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch return;
    defer file.close(io);

    const stat = file.stat(io) catch return;
    const size: usize = @intCast(stat.size);
    const read_sz = @min(size, 512 * 1024);
    const buf = alloc.alloc(u8, read_sz) catch return;
    defer alloc.free(buf);

    const n = utils.readAll(io, file, buf) catch 0;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    var lines = std.ArrayListUnmanaged([]const u8).empty;
    defer lines.deinit(alloc);

    while (it.next()) |l| {
        const trimmed = std.mem.trim(u8, l, " \r\t");
        if (trimmed.len > 0) lines.append(alloc, trimmed) catch {};
    }

    const start_idx = if (lines.items.len > 10) lines.items.len - 10 else 0;
    for (lines.items[start_idx..]) |line| {
        try formatEventLine(w, line);
    }
}

/// Renders the same tail as `printRecentEventsTail`, from `event_log`.
///
/// Ten rows, oldest first, one `formatEventLine`-shaped line each — the format is
/// duplicated rather than shared with the JSONL renderer on purpose: that one
/// takes a raw journal line and re-parses it, while these values already arrived
/// as columns. Forcing one signature on both would mean serialising rows back
/// into JSON so the other renderer could parse them again.
fn printTailFromStore(alloc: Allocator, db: *metrics_mod.db.Db, w: *utils.BufWriter, session_uid: []const u8) !void {
    try w.print("### Recent Events (Journal Tail):\n\n", .{});
    const rows = metrics_mod.sessions.loadTail(db, alloc, session_uid, 10) catch return;
    defer {
        for (rows) |*r| r.deinit(alloc);
        alloc.free(rows);
    }

    for (rows) |row| {
        const ev = row.event_type;
        const desc = row.description orelse "";
        // Same icon rules as `formatEventLine`: a completed act or task is a
        // tick, an interruption is a stop, an act with an HTTP error is a
        // warning, everything else is a step.
        const icon = if (std.mem.eql(u8, ev, "act_completed") or std.mem.eql(u8, ev, "task_completed"))
            "✓"
        else if (std.mem.eql(u8, ev, "task_interrupted"))
            "⏹"
        else if (std.mem.eql(u8, ev, "act_failed"))
            "⚠️"
        else
            "⚡";

        if (row.http_code) |code| {
            try w.print("- {s} `[Act {d}]` **`{s}`**: {s} *(HTTP {d}: {s})*\n", .{
                icon,
                row.act_id,
                ev,
                desc,
                code,
                row.server_error orelse "",
            });
            continue;
        }
        try w.print("- {s} `[Act {d}]` **`{s}`**: {s}\n", .{ icon, row.act_id, ev, desc });
    }
}

pub const SlowestAct = struct {
    act_id: usize,
    duration_s: f64,
};

pub const ThinkingProfile = struct {
    total_acts: usize = 0,
    thinking_only_count: usize = 0,
    retry_acts_count: usize = 0,
    acts_over_60s: usize = 0,
    p50_s: f64 = 0.0,
    p95_s: f64 = 0.0,
    max_s: f64 = 0.0,
    slowest_acts: [5]SlowestAct = [_]SlowestAct{.{ .act_id = 0, .duration_s = 0.0 }} ** 5,
    slowest_count: usize = 0,
};

const ActTrack = struct {
    act_id: usize,
    first_start_ts: ?i64 = null,
    last_end_ts: ?i64 = null,
    is_thinking_only: bool = false,
    max_attempt: usize = 1,
};

/// Aggregates one thinking profile from event rows.
///
/// This is the whole profile logic, and it is the *only* place it lives: the
/// JSONL reader below and the SQL reader (`metrics.sessions.loadProfileRows`)
/// both reduce their format to `ActEventRow`, so the two paths cannot drift into
/// two slightly different percentile definitions. RFC 002 decision 20 is what
/// this shape exists to satisfy — `detail` may not lose its thinking profile at
/// the cutover, so the profile had to become source-agnostic rather than be
/// re-implemented against SQLite.
///
/// PSEUDOCODE:
///   1. Fold rows into per-act tracks (first start, last end, thinking-only,
///      max attempt). Rows must be in journal order: `first_start_ts` is "first
///      seen", which only means "first" for an ordered scan.
///   2. Duration = last end - first start, per act.
///   3. p50/p95/max and the top-5 slowest acts over those durations.
pub fn profileFromRows(alloc: Allocator, rows: []const metrics_mod.sessions.ActEventRow) !ThinkingProfile {
    var profile = ThinkingProfile{};
    var map = std.AutoHashMap(usize, ActTrack).init(alloc);
    defer map.deinit();

    for (rows) |row| {
        switch (row.kind) {
            .started => {
                const entry = try map.getOrPut(row.act_id);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .act_id = row.act_id, .first_start_ts = row.ts_ms };
                } else if (entry.value_ptr.first_start_ts == null) {
                    entry.value_ptr.first_start_ts = row.ts_ms;
                }
            },
            .generation_ended => {
                const entry = try map.getOrPut(row.act_id);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .act_id = row.act_id, .last_end_ts = row.ts_ms };
                } else {
                    entry.value_ptr.last_end_ts = row.ts_ms;
                }
            },
            .completed => {
                const entry = try map.getOrPut(row.act_id);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .act_id = row.act_id, .last_end_ts = row.ts_ms };
                } else if (entry.value_ptr.last_end_ts == null) {
                    entry.value_ptr.last_end_ts = row.ts_ms;
                }
                if (row.thinking_only) entry.value_ptr.is_thinking_only = true;
                if (row.attempt) |att| {
                    if (att > entry.value_ptr.max_attempt) entry.value_ptr.max_attempt = att;
                }
            },
        }
    }

    var durations = std.ArrayList(f64).empty;
    defer durations.deinit(alloc);

    var slowest_list = std.ArrayList(SlowestAct).empty;
    defer slowest_list.deinit(alloc);

    var iter = map.valueIterator();
    while (iter.next()) |item| {
        profile.total_acts += 1;
        if (item.is_thinking_only) profile.thinking_only_count += 1;
        if (item.max_attempt > 1) profile.retry_acts_count += 1;

        if (item.first_start_ts) |st| {
            if (item.last_end_ts) |et| {
                if (et >= st) {
                    const dur_s = @as(f64, @floatFromInt(et - st)) / 1000.0;
                    if (dur_s > 60.0) {
                        profile.acts_over_60s += 1;
                    }
                    try durations.append(alloc, dur_s);
                    try slowest_list.append(alloc, .{
                        .act_id = item.act_id,
                        .duration_s = dur_s,
                    });
                }
            }
        }
    }

    if (durations.items.len > 0) {
        std.mem.sort(f64, durations.items, {}, struct {
            fn lt(_: void, a: f64, b: f64) bool {
                return a < b;
            }
        }.lt);

        profile.max_s = durations.items[durations.items.len - 1];
        const p50_idx = (durations.items.len * 50) / 100;
        profile.p50_s = durations.items[@min(p50_idx, durations.items.len - 1)];
        const p95_idx = (durations.items.len * 95) / 100;
        profile.p95_s = durations.items[@min(p95_idx, durations.items.len - 1)];

        std.mem.sort(SlowestAct, slowest_list.items, {}, struct {
            fn lt(_: void, a: SlowestAct, b: SlowestAct) bool {
                return a.duration_s > b.duration_s;
            }
        }.lt);

        const count = @min(5, slowest_list.items.len);
        for (slowest_list.items[0..count], 0..) |s, i| {
            profile.slowest_acts[i] = s;
        }
        profile.slowest_count = count;
    }

    return profile;
}

/// Parses a whole journal into profile rows and aggregates it.
///
/// Kept as the JSONL entry point so `detail`'s fallback path and the existing
/// tests keep one call site; the arithmetic is `profileFromRows`'.
pub fn computeThinkingProfile(alloc: Allocator, content: []const u8) !ThinkingProfile {
    var rows = std.ArrayList(metrics_mod.sessions.ActEventRow).empty;
    defer rows.deinit(alloc);
    try parseProfileRows(alloc, content, &rows);
    return profileFromRows(alloc, rows.items);
}

/// Extracts the profile inputs from journal JSONL.
///
/// The reduction to `ActEventRow` is the whole point: it drops the prose
/// (`"response_validity":"thinking_only"` as a substring match) into a boolean,
/// so the same aggregator serves the store without either side re-parsing text.
fn parseProfileRows(alloc: Allocator, content: []const u8, out: *std.ArrayList(metrics_mod.sessions.ActEventRow)) !void {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;

        const ev = json.findString(trimmed, "event_type") orelse continue;
        const kind = metrics_mod.sessions.ActEventRow.kindOf(ev) orelse continue;
        const act_id = json.findInt(trimmed, "act_id", usize) orelse continue;
        const ts = json.findInt(trimmed, "timestamp", i64) orelse continue;

        var thinking_only = false;
        var attempt: ?usize = null;
        if (kind == .completed) {
            thinking_only = std.mem.indexOf(u8, trimmed, "\"response_validity\":\"thinking_only\"") != null or
                std.mem.indexOf(u8, trimmed, "\"recovery_class\":\"thinking_loop\"") != null;
            attempt = json.findInt(trimmed, "attempt", usize);
        }
        try out.append(alloc, .{
            .kind = kind,
            .act_id = act_id,
            .ts_ms = ts,
            .thinking_only = thinking_only,
            .attempt = attempt,
        });
    }
}

pub fn formatThinkingProfile(w: *utils.BufWriter, profile: ThinkingProfile) !void {
    try w.writeAll("## Thinking Profile\n");
    if (profile.total_acts == 0) {
        try w.writeAll("- **Total acts**: 0 *(No act events recorded)*\n\n");
        return;
    }

    const th_rate = if (profile.total_acts > 0)
        (@as(f64, @floatFromInt(profile.thinking_only_count)) / @as(f64, @floatFromInt(profile.total_acts))) * 100.0
    else
        0.0;
    const over60_rate = if (profile.total_acts > 0)
        (@as(f64, @floatFromInt(profile.acts_over_60s)) / @as(f64, @floatFromInt(profile.total_acts))) * 100.0
    else
        0.0;

    try w.print("- **Total acts**: {d}\n", .{profile.total_acts});
    try w.print("- **Thinking-only rate**: {d}/{d} ({d:.1}%)\n", .{ profile.thinking_only_count, profile.total_acts, th_rate });
    try w.print("- **Generation latency (p50 / p95 / max)**: {d:.1}s / {d:.1}s / {d:.1}s\n", .{ profile.p50_s, profile.p95_s, profile.max_s });
    try w.print("- **Acts > 60s**: {d} ({d:.1}%)\n", .{ profile.acts_over_60s, over60_rate });
    try w.print("- **Retried acts (attempt > 1)**: {d}\n", .{profile.retry_acts_count});

    if (profile.slowest_count > 0) {
        try w.writeAll("- **Top slowest acts**:\n");
        for (profile.slowest_acts[0..profile.slowest_count]) |item| {
            try w.print("  - `Act {d}`: {d:.1}s\n", .{ item.act_id, item.duration_s });
        }
    }
    try w.writeAll("\n");
}

fn printThinkingProfile(alloc: Allocator, io: std.Io, w: *utils.BufWriter, full_path: []const u8) !void {
    const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch return;
    defer file.close(io);

    const stat = file.stat(io) catch return;
    const size: usize = @intCast(stat.size);
    if (size == 0) return;

    const read_sz = @min(size, 10 * 1024 * 1024);
    const buf = alloc.alloc(u8, read_sz) catch return;
    defer alloc.free(buf);

    const n = utils.readAll(io, file, buf) catch 0;
    const profile = computeThinkingProfile(alloc, buf[0..n]) catch return;
    try formatThinkingProfile(w, profile);
}

/// Renders the thinking profile from `event_log` (Phase 2.2).
///
/// This is decision 20's condition met, not bypassed: the profile is *not*
/// dropped and not re-derived here — `loadProfileRows` supplies the same three
/// event types the JSONL scan reads, reduced to the same `ActEventRow`, and
/// `profileFromRows` does the arithmetic for both sources. A session the store
/// never mirrored still goes through the JSONL path.
fn printThinkingProfileFromStore(alloc: Allocator, db: *metrics_mod.db.Db, w: *utils.BufWriter, session_uid: []const u8) !void {
    const rows = metrics_mod.sessions.loadProfileRows(db, alloc, session_uid) catch return;
    defer alloc.free(rows);
    const profile = profileFromRows(alloc, rows) catch return;
    try formatThinkingProfile(w, profile);
}

/// Inspect detailed session state by PID
pub fn detailSession(alloc: Allocator, io: std.Io, pid: i32) ![]u8 {
    // PSEUDOCODE:
    // 1. Locate the journal path (still the fallback and the reported path).
    // 2. Open the metrics store once; take the summary from it when it knows
    //    this PID, else scan the journal.
    // 3. Render the same report from either source: the thinking profile and
    //    the event tail read the same source as the summary, so a detail view
    //    never mixes a stale header with a fresh tail.
    const sessions_dir = try getSessionsDir(alloc);
    defer alloc.free(sessions_dir);

    var path_buf: [512]u8 = undefined;
    const full_path = std.fmt.bufPrint(&path_buf, "{s}/journal_{d}.jsonl", .{ sessions_dir, pid }) catch return error.BufferTooSmall;

    var store = metrics_mod.sessions.openStore(alloc, io);
    defer if (store) |*db| db.close();

    // Resolved together with the summary: a non-null `stored` means every
    // section of this report can come from the store.
    var stored_owned: ?metrics_mod.sessions.StoreSession = null;
    if (store) |*db| {
        stored_owned = metrics_mod.sessions.loadSession(db, alloc, pid) catch null;
    }
    defer if (stored_owned) |*s| s.deinit();

    const summary: SessionSummary = if (stored_owned) |*stored|
        summaryFromStore(alloc, io, pid, stored)
    else
        analyzeJournal(alloc, io, full_path, pid) catch |e| {
            return std.fmt.allocPrint(alloc, "Session not found for PID {d} (error: {s}) at {s}", .{ pid, @errorName(e), full_path });
        };

    var w = utils.BufWriter.init(alloc);
    defer w.deinit();

    try w.print("## Session Diagnostic Report PID `{d}`\n\n", .{pid});
    try w.print("- **Process status**: {s}\n", .{if (summary.is_alive) "🟢 Running (ALIVE)" else "⚪ Exited (EXITED)"});
    try w.print("- **Execution mode**: `{s}`\n", .{@tagName(summary.mode)});
    try w.print("- **Operational state**: `{s}`\n", .{@tagName(summary.state)});
    try w.print("- **Assessment**: **{s}**\n", .{summary.description});
    try w.print("- **Latest Act**: `{d}` (Event: `{s}`)\n", .{ summary.last_act_id, summary.lastEvent() });
    try w.print("- **Total events**: `{d}` (Recorded errors: `{d}`)\n", .{ summary.total_events, summary.error_count });

    if (summary.last_error_code > 0 or summary.lastErrorName().len > 0 or summary.lastErrorMessage().len > 0) {
        try w.print("- **Most recent error**: `HTTP {d}` [{s}]: {s}\n", .{
            summary.last_error_code,
            if (summary.lastErrorName().len > 0) summary.lastErrorName() else "Error",
            if (summary.lastErrorMessage().len > 0) summary.lastErrorMessage() else "No error details",
        });
    }
    try w.print("- **Journal path**: `{s}`\n\n", .{full_path});

    // Plan-methodology telemetry section. Only shown when the session has any
    // plan/skill/reinject activity, so legacy sessions stay unchanged.
    const has_plan_activity = summary.plan_phase_changed > 0 or
        summary.plan_step_verified > 0 or
        summary.plan_review_outcome > 0 or
        summary.skill_loaded > 0 or
        summary.post_compact_reinject > 0;
    if (has_plan_activity) {
        try w.writeAll("## Plan Methodology\n");
        try w.print("- **Plan phase changes**: {d}\n", .{summary.plan_phase_changed});
        try w.print("- **Step verifications**: {d}\n", .{summary.plan_step_verified});
        try w.print("- **Review outcomes**: {d}\n", .{summary.plan_review_outcome});
        try w.print("- **Skills read**: {d}\n", .{summary.skill_loaded});
        try w.print("- **Post-compact reinjections**: {d}\n\n", .{summary.post_compact_reinject});
    }

    // Sections 2.2 must not lose (decision 20): the thinking profile and the
    // event tail. Both take the source the summary came from.
    if (stored_owned) |*stored| {
        const db = if (store) |*d| d else unreachable;
        try printThinkingProfileFromStore(alloc, db, &w, stored.session_uid);
        try printTailFromStore(alloc, db, &w, stored.session_uid);
    } else {
        try printThinkingProfile(alloc, io, &w, full_path);
        try printRecentEventsTail(alloc, io, &w, full_path);
    }
    return alloc.dupe(u8, w.list.items);
}

/// Terminate a session / process by PID.
/// `io` is required only for the liveness probe (zombie-aware, see #75).
pub fn killSession(alloc: Allocator, io: std.Io, pid: i32, signal: ?[]const u8) ![]u8 {
    if (pid <= 0) {
        return std.fmt.allocPrint(alloc, "Invalid PID: {d}", .{pid});
    }

    if (!checkIsAlive(io, pid)) {
        return std.fmt.allocPrint(alloc, "Process PID {d} already terminated (no longer active).", .{pid});
    }

    const sig_num: c_int = if (signal) |s| blk: {
        if (std.mem.eql(u8, s, "SIGKILL") or std.mem.eql(u8, s, "9")) break :blk 9;
        if (std.mem.eql(u8, s, "SIGINT") or std.mem.eql(u8, s, "2")) break :blk 2;
        break :blk 15; // SIGTERM default
    } else 15;

    const rc = kill(pid, sig_num);
    if (rc == 0) {
        return std.fmt.allocPrint(alloc, "Successfully sent termination signal (signal {d}) to PID {d}.", .{ sig_num, pid });
    } else {
        return std.fmt.allocPrint(alloc, "Failed to stop PID {d} (errno: {d}).", .{ pid, rc });
    }
}

/// Parses the optional `stats` filters out of the tool input.
///
/// `since` accepts the same shorthand `/stats` does (`7d`, `24h`, `90m`) and is
/// converted to an absolute epoch-ms bound here, so the SQL layer only ever sees
/// one representation. Amounts without a unit are rejected rather than guessed:
/// `since: 7` would otherwise silently mean "7 ms ago", i.e. no rows.
fn parseStatsFilter(alloc: Allocator, input_json: []const u8) metrics_mod.stats.Filter {
    _ = alloc;
    var filter = metrics_mod.stats.Filter{};
    if (json.findString(input_json, "model")) |m| filter.model = m;
    if (json.findString(input_json, "tool")) |t| filter.tool = t;
    if (json.findInt(input_json, "project_hash", i64)) |h| filter.project_hash = @bitCast(h);
    if (json.findString(input_json, "since")) |spec| {
        if (metrics_mod.stats.parseSince(spec)) |cutoff| filter.since_ms = cutoff;
    }
    return filter;
}

/// Renders the metrics report, or explains why SQLite could not serve it.
///
/// The JSONL fallback of RFC 002 §3.5 is deliberately *not* a second
/// implementation here: the fallback exists so `/stats` degrades, and the honest
/// degradation for an aggregate over a store that is absent is to say so and
/// point at the store, not to silently scan one journal and print a
/// single-session number that looks global.
pub fn statsReport(alloc: Allocator, io: std.Io, filter: metrics_mod.stats.Filter) ![]u8 {
    // The flag governs every read path, not just `list`/`detail`: with
    // `MINI_LEDGER_BACKEND=jsonl` the aggregate must be computed from the
    // journals exactly as before Phase 3, or "run it both ways and diff" would
    // compare a SQL number against a SQL number and prove nothing.
    var report = switch (metrics_mod.backend.active()) {
        .jsonl => metrics_mod.stats.collectJsonl(alloc, io, filter) catch |e| return std.fmt.allocPrint(
            alloc,
            "Error: journal fallback failed ({s}).\n",
            .{@errorName(e)},
        ),
        .sqlite => metrics_mod.stats.collectSql(alloc, io, filter),
    } catch |err| switch (err) {
        // Store absent or unreadable: fall back to the journals, which are still
        // the source of truth (RFC 002 §3.5). The rendered header names the
        // source, so a reader can tell the two apart without being told.
        error.NoStore => metrics_mod.stats.collectJsonl(alloc, io, filter) catch |e|
            return alloc.dupe(u8, try std.fmt.allocPrint(alloc,
                "Error: no metrics store and the journal fallback failed ({s}).\n", .{@errorName(e)})),
        else => return std.fmt.allocPrint(alloc,
            "Error: metrics store could not be read ({s}). The database is a shadow copy: " ++
                "deleting it costs history, not correctness, and the next run recreates it.\n", .{@errorName(err)}),
    };
    defer report.deinit();
    return metrics_mod.stats.format(alloc, &report);
}

pub fn executeTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    const op = (try json.findStringOwned(alloc, input_json, "operation")) orelse "list";
    defer alloc.free(op);

    if (std.mem.eql(u8, op, "list")) {
        return listSessions(alloc, io);
    } else if (std.mem.eql(u8, op, "detail")) {
        const pid = json.findInt(input_json, "pid", i32) orelse
            return std.fmt.allocPrint(alloc, "Error: operation='detail' requires integer 'pid' parameter.", .{});
        return detailSession(alloc, io, pid);
    } else if (std.mem.eql(u8, op, "kill") or std.mem.eql(u8, op, "stop")) {
        const pid = json.findInt(input_json, "pid", i32) orelse
            return std.fmt.allocPrint(alloc, "Error: operation='kill' requires integer 'pid' parameter.", .{});
        const sig = json.findString(input_json, "signal");
        return killSession(alloc, io, pid, sig);
    } else if (std.mem.eql(u8, op, "stats")) {
        return statsReport(alloc, io, parseStatsFilter(alloc, input_json));
    }

    return std.fmt.allocPrint(alloc, "Error: invalid operation '{s}'. Valid values: list, detail, kill, stats.", .{op});
}
