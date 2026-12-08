//! test_durable_task.zig — Unit tests for the durable task layer (RFC-030).
//!
//! Validates:
//! 1. TaskStore append / latest-wins restore / compact (fold to one line per task_id)
//! 2. HistoryLog delta append + restore round-trip (full-context preservation)
//! 3. Snapshot line pins baseline; deltas apply on top
//! 4. Torn last line (crash mid-write) is truncated and ignored
//! 5. Retention GC removes expired terminal task directories

const std = @import("std");
const mini = @import("mini");
const task_types = mini.task_types_mod;
const task_store_mod = mini.task_store_mod;
const history_log_mod = mini.task_history_log_mod;
const retention_mod = mini.task_retention_mod;
const ui_repl = mini.ui_repl;

const TaskStore = task_store_mod.TaskStore;
const HistoryLog = history_log_mod.HistoryLog;

// PSEUDOCODE:
// 1. Set up temp directories under /tmp, cleaned via deleteTree
// 2. Exercise TaskStore append/restore/compact
// 3. Exercise HistoryLog delta/snapshot/restore/torn-line
// 4. Exercise retention GC
// 5. Free all resources; verify no leaks (testing.allocator)

test "task store: append and latest-wins restore" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_store";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    var rec1 = task_types.TaskRecord.default("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    rec1.status = .running;
    var rec2 = task_types.TaskRecord.default("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    rec2.status = .interrupted;
    try store.append(io, &rec1);
    try store.append(io, &rec2);

    var loaded = (try store.readLatest(alloc, io, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")).?;
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.status == .interrupted);
}

test "task store: compact folds to one line per task_id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_store_compact";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    var rec1 = task_types.TaskRecord.default("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    rec1.status = .running;
    var rec2 = task_types.TaskRecord.default("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
    rec2.status = .completed;
    try store.append(io, &rec1);
    try store.append(io, &rec2);
    try store.compact(io);

    // Re-open and verify the folded file still restores the latest state.
    var store2 = try TaskStore.init(alloc, io, dir);
    defer store2.deinit();
    var loaded = (try store2.readLatest(alloc, io, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")).?;
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.status == .completed);
}

test "history log: delta restore round-trip preserves full context" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_hlog";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var log = try HistoryLog.init(alloc, io, dir, "cccccccccccccccccccccccccccccccc");
    defer log.deinit();

    const msgs1 = [_]mini.protocol_mod.Message{
        try textMessage(alloc, "hello"),
        try textMessage(alloc, "hi there"),
    };
    defer freeMessages(alloc, &msgs1);
    try log.appendDelta(io, &msgs1);

    const msgs2 = [_]mini.protocol_mod.Message{
        try textMessage(alloc, "more"),
    };
    defer freeMessages(alloc, &msgs2);
    try log.appendDelta(io, &msgs2);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, "cccccccccccccccccccccccccccccccc");
    defer HistoryLog.freeRestored(alloc, restored);
    try std.testing.expectEqual(@as(usize, 3), restored.len());
    try std.testing.expectEqual(mini.protocol_mod.Role.user, restored.messages()[0].role);
    try std.testing.expectEqualStrings("hello", restored.messages()[0].content[0].text);
    try std.testing.expectEqualStrings("hi there", restored.messages()[1].content[0].text);
    try std.testing.expectEqualStrings("more", restored.messages()[2].content[0].text);
}

test "history log: snapshot line pins baseline and deltas apply on top" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_snap";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var log = try HistoryLog.init(alloc, io, dir, "dddddddddddddddddddddddddddddddd");
    defer log.deinit();

    const base = [_]mini.protocol_mod.Message{
        try textMessage(alloc, "orig"),
    };
    defer freeMessages(alloc, &base);
    try log.writeSnapshot(io, &base);

    const more = [_]mini.protocol_mod.Message{
        try textMessage(alloc, "reply"),
    };
    defer freeMessages(alloc, &more);
    try log.appendDelta(io, &more);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, "dddddddddddddddddddddddddddddddd");
    defer HistoryLog.freeRestored(alloc, restored);
    try std.testing.expectEqual(@as(usize, 2), restored.len());
    try std.testing.expectEqualStrings("orig", restored.messages()[0].content[0].text);
    try std.testing.expectEqualStrings("reply", restored.messages()[1].content[0].text);
}

test "history log: torn last line is truncated and ignored" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_torn";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var log = try HistoryLog.init(alloc, io, dir, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee");
    defer log.deinit();

    const m = [_]mini.protocol_mod.Message{
        try textMessage(alloc, "good line"),
    };
    defer freeMessages(alloc, &m);
    try log.appendDelta(io, &m);

    // Simulate a crash mid-write: append a partial JSON line.
    const f = try cwd.openFile(io, log.file_path, .{ .mode = .read_write });
    defer f.close(io);
    const tail_offset = try f.length(io);
    try f.writePositionalAll(io, "\n{\"type\": \"delta\", \"seq\": 99, \"mess", tail_offset);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee");
    defer HistoryLog.freeRestored(alloc, restored);
    try std.testing.expectEqual(@as(usize, 1), restored.len());
    try std.testing.expectEqualStrings("good line", restored.messages()[0].content[0].text);
}

test "retention: old terminal task directories are removed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_retain";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    var rec = task_types.TaskRecord.default("ffffffffffffffffffffffffffffffff");
    rec.status = .completed;
    rec.updated_at = mini.utils.milliTimestamp() - (15 * 24 * 3600 * 1000); // 15 days old (ms)
    try store.append(io, &rec);

    // Create the task directory so retention has something to remove.
    var log = try HistoryLog.init(alloc, io, dir, "ffffffffffffffffffffffffffffffff");
    defer log.deinit();

    try retention_mod.applyRetention(alloc, io, dir, 14);

    // TaskRecord line is kept for analytics...
    var store2 = try TaskStore.init(alloc, io, dir);
    defer store2.deinit();
    var loaded = (try store2.readLatest(alloc, io, "ffffffffffffffffffffffffffffffff")).?;
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.status == .completed);

    // ...but the task directory is gone.
    var exists = true;
    if (cwd.openDir(io, log.task_dir, .{})) |d| {
        var dd = d;
        dd.close(io);
        exists = true;
    } else |_| {
        exists = false;
    }
    try std.testing.expect(!exists);
}

test "resume: task manager full cycle persists and restores equivalent history" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_resume_cycle";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    // Phase 1: run a task, append deltas like the agent loop would.
    {
        var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
        defer mgr.deinit();
        mgr.ensureTask(io, "fix the bug");
        try std.testing.expect(mgr.record != null);

        var h = mini.history_mod.History.init(alloc);
        defer h.deinit();
        try h.addUser("fix the bug");
        try h.addAssistantText("looking into it");
        mgr.appendActDelta(io, &h);
        try h.addUser("[Task Resumed — note]");
        mgr.appendActDelta(io, &h);
        mgr.finish(io, .interrupted);
    }

    // Phase 2: resume — restore must equal the persisted message sequence.
    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();
    var rec = (try store.readLatestResumable(alloc, io)).?;
    defer rec.deinit(alloc);
    try std.testing.expect(rec.status == .interrupted);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, rec.task_id);
    defer HistoryLog.freeRestored(alloc, restored);
    // 3 messages persisted: user, assistant, resumed-note user.
    try std.testing.expectEqual(@as(usize, 3), restored.len());
    try std.testing.expectEqualStrings("fix the bug", restored.messages()[0].content[0].text);
    try std.testing.expectEqualStrings("looking into it", restored.messages()[1].content[0].text);
    try std.testing.expectEqualStrings("[Task Resumed — note]", restored.messages()[2].content[0].text);
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn textMessage(alloc: std.mem.Allocator, text: []const u8) !mini.protocol_mod.Message {
    const blocks = try alloc.alloc(mini.protocol_mod.ContentBlock, 1);
    blocks[0] = .{ .text = try alloc.dupe(u8, text) };
    return .{ .role = .user, .content = blocks };
}


test "repl: renderRestoredHistory renders resumed messages with role labels" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_resume_render";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    // Create a task with a few messages.
    {
        var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
        defer mgr.deinit();
        mgr.ensureTask(io, "render test");
        var h = mini.history_mod.History.init(alloc);
        defer h.deinit();
        try h.addUser("fix the bug");
        try h.addAssistantText("looking into it");
        try h.addUser("second question");
        mgr.appendActDelta(io, &h);
        mgr.finish(io, .interrupted);
    }

    // Restore history
    var store = try mini.task_store_mod.TaskStore.init(alloc, io, dir);
    defer store.deinit();
    var rec = (try store.readLatestResumable(alloc, io)).?;
    defer rec.deinit(alloc);
    var restored = try mini.task_history_log_mod.HistoryLog.restoreHistory(alloc, io, dir, rec.task_id);
    defer mini.task_history_log_mod.HistoryLog.freeRestored(alloc, restored);

    // PSEUDOCODE:
    // 1. Initialize environment map and load Config via Config.load.
    // 2. Initialize AgentLoop with loaded Config.
    // 3. Populate agent history with restored messages.
    // 4. Call ui_repl.renderRestoredHistory and verify history length is 3.
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_COMPAT_URL", "http://127.0.0.1:1/v1");
    var cfg = try mini.config_mod.Config.load(alloc, &env_map, io);
    defer cfg.deinit(alloc);

    var agent = try mini.agent_mod.AgentLoop.init(alloc, io, &cfg);
    defer agent.deinit();
    agent.history.deinit();
    agent.history = mini.history_mod.History{
        .alloc = alloc,
        .msgs = .empty,
        .max_messages = restored.max_messages,
        .last_compaction_act_id = restored.last_compaction_act_id,
    };
    for (restored.messages()) |msg| {
        const content_copy = try mini.history_mod.History.cloneContent(alloc, msg.content);
        try agent.history.msgs.append(alloc, .{
            .role = msg.role,
            .content = content_copy,
            .tier = msg.tier,
        });
    }

    ui_repl.renderRestoredHistory(io, &agent);
    try std.testing.expectEqual(@as(usize, 3), agent.history.messages().len);
}

test "task store: readLatestResumable returns latest task including completed" {
    // PSEUDOCODE:
    // 1. Append an older interrupted task and a newer completed task to TaskStore
    // 2. Call readLatestResumable and verify it picks the newer completed task
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_task_store_completed_resume";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    var rec1 = task_types.TaskRecord.default("11111111111111111111111111111111");
    rec1.status = .interrupted;
    rec1.updated_at = 1000;
    try store.append(io, &rec1);

    var rec2 = task_types.TaskRecord.default("22222222222222222222222222222222");
    rec2.status = .completed;
    rec2.updated_at = 2000;
    try store.append(io, &rec2);

    var latest = (try store.readLatestResumable(alloc, io)).?;
    defer latest.deinit(alloc);
    try std.testing.expectEqualStrings("22222222222222222222222222222222", latest.task_id);
    try std.testing.expect(latest.status == .completed);
}


fn freeMessages(alloc: std.mem.Allocator, msgs: []const mini.protocol_mod.Message) void {
    for (msgs) |msg| {
        for (msg.content) |block| {
            switch (block) {
                .text => |t| alloc.free(t),
                else => {},
            }
        }
        alloc.free(msg.content);
    }
}

// ---------------------------------------------------------------------------
// #87 — a failed/torn write must not burn a sequence number.
// ---------------------------------------------------------------------------

test "#87: seq is committed only after the write, so a torn tail does not burn a number" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_87_seq";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    const tid = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1";
    var log = try HistoryLog.init(alloc, io, dir, tid);
    defer log.deinit();
    try std.testing.expectEqual(@as(u64, 0), log.seq);

    const m = [_]mini.protocol_mod.Message{ try textMessage(alloc, "one") };
    defer freeMessages(alloc, &m);
    try log.appendDelta(io, &m);
    try std.testing.expectEqual(@as(u64, 1), log.seq);
    const path = try alloc.dupe(u8, log.file_path);
    defer alloc.free(path);

    // Simulate a crash mid-write: a partial JSON line lands on disk and the
    // process dies before `self.seq` is committed. On the pre-#87 code the
    // counter had already advanced, so this line cost a sequence number.
    {
        const f = try cwd.openFile(io, path, .{ .mode = .read_write });
        defer f.close(io);
        const off = try f.length(io);
        try f.writePositionalAll(io, "\n{\"type\": \"delta\", \"seq\": 2, \"mess", off);
    }

    // Reopening must count only the *intact* lines, i.e. exactly 1.
    var reopened = try HistoryLog.init(alloc, io, dir, tid);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), reopened.seq);

    // And the next successful append takes number 2 — no gap.
    try reopened.appendDelta(io, &m);
    try std.testing.expectEqual(@as(u64, 2), reopened.seq);

    const content = blk: {
        const f = try cwd.openFile(io, path, .{});
        defer f.close(io);
        const n = try f.length(io);
        const b = try alloc.alloc(u8, @intCast(n));
        defer alloc.free(b);
        const got = try mini.utils.readAll(io, f, b);
        break :blk try alloc.dupe(u8, b[0..got]);
    };
    defer alloc.free(content);

    // The torn line was truncated away, and seq numbers are contiguous 1,2.
    try std.testing.expect(std.mem.indexOf(u8, content, "\"seq\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"seq\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"mess\n") == null);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, tid);
    defer HistoryLog.freeRestored(alloc, restored);
    try std.testing.expectEqual(@as(usize, 2), restored.len());
}

test "#87: torn tail is truncated before seq is counted (no inflated counter)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_87_inflate";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    const tid = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2";
    var log = try HistoryLog.init(alloc, io, dir, tid);
    defer log.deinit();

    const m = [_]mini.protocol_mod.Message{ try textMessage(alloc, "x") };
    defer freeMessages(alloc, &m);
    try log.appendDelta(io, &m);
    try log.appendDelta(io, &m);
    try std.testing.expectEqual(@as(u64, 2), log.seq);

    // Garbage tail that is NOT a newline-terminated complete line.
    {
        const f = try cwd.openFile(io, log.file_path, .{ .mode = .read_write });
        defer f.close(io);
        const off = try f.length(io);
        try f.writePositionalAll(io, "{\"type\":\"delta\",\"seq\":3,\"messages\":[", off);
    }

    var reopened = try HistoryLog.init(alloc, io, dir, tid);
    defer reopened.deinit();
    // Old code counted 3 lines (2 good + 1 torn) while the file only had 2.
    try std.testing.expectEqual(@as(u64, 2), reopened.seq);

    var restored = try HistoryLog.restoreHistory(alloc, io, dir, tid);
    defer HistoryLog.freeRestored(alloc, restored);
    try std.testing.expectEqual(@as(usize, 2), restored.len());
}
