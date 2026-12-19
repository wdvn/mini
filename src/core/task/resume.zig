//! core/task/resume.zig — Resume flows for the durable task layer (RFC-030 §4.5).
//!
//! `--resume <task_id>`: restore the full history of a specific resumable task
//! and continue the act loop with it.
//! `--continue`: resume the most recent resumable task of this project.
//!
//! Resume restores the *entire* prior conversation (snapshot + deltas) — the
//! model sees the full context and decides the next step itself. Tool dispatch
//! is untouched; an interruption note derived from the journal tail is injected
//! as an ephemeral user message when the last act was incomplete.

const std = @import("std");
const Allocator = std.mem.Allocator;
const task_types = @import("types.zig");
const TaskRecord = task_types.TaskRecord;
const store_mod = @import("store.zig");
const TaskStore = store_mod.TaskStore;
const history_log_mod = @import("history_log.zig");
const HistoryLog = history_log_mod.HistoryLog;
const History = @import("../history.zig").History;
const proto = @import("../protocol.zig");
const utils = @import("../utils.zig");
const prompts_mod = @import("../prompts.zig");

/// Resolves the tasks base dir for the current project
/// (`$MINI_HOME|~/.mini/tasks/<project_hash>`). Caller owns the result.
pub fn resolveTasksBaseDir(alloc: Allocator) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cur_cwd = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |ptr| std.mem.sliceTo(ptr, 0) else ".";
    const prj_hash = std.hash.Fnv1a_64.hash(cur_cwd);
    var base_buf: [512]u8 = undefined;
    const tasks_base: []const u8 = blk: {
        if (utils.getEnvSlice("MINI_HOME")) |mh| break :blk std.fmt.bufPrint(&base_buf, "{s}/tasks", .{mh}) catch "/tmp/mini_tasks";
        const home_dir = utils.getEnvSlice("HOME") orelse ".";
        break :blk std.fmt.bufPrint(&base_buf, "{s}/.mini/tasks", .{home_dir}) catch "/tmp/mini_tasks";
    };
    return std.fmt.allocPrint(alloc, "{s}/{x}", .{ tasks_base, prj_hash });
}

fn isTransientRecoveryAdvisory(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "<system-event>\n")) return false;
    const markers = [_][]const u8{
        prompts_mod.recovery_advisory_thinking_only,
        prompts_mod.recovery_advisory_empty_response,
        prompts_mod.recovery_advisory_missing_terminal,
        prompts_mod.recovery_advisory_stream_aborted,
        prompts_mod.recovery_advisory_stream_deadline,
        prompts_mod.recovery_advisory_provider_error,
        prompts_mod.recovery_advisory_malformed_tool_call,
        prompts_mod.recovery_advisory_truncated_tool_call,
        "The previous response's reasoning was truncated",
    };
    for (markers) |m| {
        if (std.mem.indexOf(u8, text, m) != null) return true;
    }
    return false;
}

/// Remove stale ephemeral recovery `<system-event>` advisories persisted by
/// older sessions so `--resume` does not replay dead retry warnings forever.
pub fn stripStaleRecoveryAdvisories(history: *History) usize {
    // PSEUDOCODE:
    // 1. Walk history with write cursor `w`.
    // 2. Drop user messages holding a single text block matching a transient recovery advisory.
    // 3. Free dropped blocks, compact slice, clamp active_turn_start, return removed count.
    var w: usize = 0;
    var removed: usize = 0;
    for (history.msgs.items) |msg| {
        const drop = msg.role == .user and
            msg.content.len == 1 and
            msg.content[0] == .text and
            isTransientRecoveryAdvisory(msg.content[0].text);
        if (drop) {
            History.freeContentBlocks(history.alloc, msg.content);
            removed += 1;
            continue;
        }
        history.msgs.items[w] = msg;
        w += 1;
    }
    history.msgs.items.len = w;
    if (history.active_turn_start >= w) history.active_turn_start = 0;
    return removed;
}

/// Restores the full history of `task_id` into a freshly allocated History.
/// Caller frees via `HistoryLog.freeRestored`.
pub fn restoreTaskHistory(alloc: Allocator, io: std.Io, tasks_base: []const u8, task_id: []const u8) !*History {
    const restored = try HistoryLog.restoreHistory(alloc, io, tasks_base, task_id);
    _ = stripStaleRecoveryAdvisories(restored);
    return restored;
}

/// Builds the interruption note for a resumed task (§4.3): the TaskRecord
/// status phrased for the model. Journal-tail tool details are appended by the
/// caller when available.
pub fn buildInterruptionNote(alloc: Allocator, rec: *const TaskRecord) ![]u8 {
    const status_line: []const u8 = switch (rec.status) {
        .interrupted => prompts_mod.resume_status_interrupted,
        .failed => prompts_mod.resume_status_failed,
        .stalled => prompts_mod.resume_status_stalled,
        .running => prompts_mod.resume_status_running,
        .completed => prompts_mod.resume_status_completed,
    };
    return std.fmt.allocPrint(alloc, prompts_mod.task_resumed_note_fmt, .{ rec.task_id, status_line });
}

test "stripStaleRecoveryAdvisories removes transient retry notices only" {
    const alloc = std.testing.allocator;
    var history = History.init(alloc);
    defer history.deinit();

    try history.addUser("original prompt");
    try history.addSystemEventObservation(prompts_mod.recovery_advisory_stream_aborted);
    try history.addSystemEventObservation(prompts_mod.recovery_advisory_missing_terminal);
    try history.addSystemEventObservation("Loop guard notice: repeated bash call.");
    try history.addAssistant("working on it");

    const removed = stripStaleRecoveryAdvisories(&history);
    try std.testing.expectEqual(@as(usize, 2), removed);
    try std.testing.expectEqual(@as(usize, 3), history.len());
    try std.testing.expectEqualStrings("original prompt", history.msgs.items[0].content[0].text);
    try std.testing.expect(std.mem.indexOf(u8, history.msgs.items[1].content[0].text, "Loop guard notice") != null);
    try std.testing.expectEqual(proto.Role.assistant, history.msgs.items[2].role);
}
