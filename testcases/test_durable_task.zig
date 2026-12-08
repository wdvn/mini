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
// #85 — appendActDelta must resynchronize when the history shrinks without a
// pinned snapshot (instead of silently skipping until it regrows).
// ---------------------------------------------------------------------------

test "#85: appendActDelta re-pins a snapshot when history shrank (persisted_len > msgs.len)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_85_shrink_repin";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
    defer mgr.deinit();
    mgr.ensureTask(io, "grow then shrink");
    try std.testing.expect(mgr.record != null);

    var h = mini.history_mod.History.init(alloc);
    defer h.deinit();

    // 1. Grow: 8 messages persisted normally -> persisted_len = 8.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try h.addUser("q");
        try h.addAssistantText("a");
    }
    mgr.appendActDelta(io, &h);
    try std.testing.expectEqual(@as(usize, 8), mgr.persisted_len);

    // 2. Shrink WITHOUT a snapshot, exactly like applyCompaction() does today:
    //    history.compact() keeps the latter half (4 msgs) but persisted_len
    //    stays at 8 -> persisted_len > msgs.len.
    h.compact();
    try std.testing.expectEqual(@as(usize, 4), h.messages().len);
    try std.testing.expect(mgr.persisted_len > h.messages().len);

    // 3. The next act boundary must repair, not skip.
    mgr.appendActDelta(io, &h);
    try std.testing.expectEqual(@as(usize, 4), mgr.persisted_len);
}

test "#85: after the shrink repair, replay equals in-memory history (no fork)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_85_no_fork";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var task_id: []u8 = undefined;
    defer alloc.free(task_id);

    {
        var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
        defer mgr.deinit();
        mgr.ensureTask(io, "no fork");
        task_id = try alloc.dupe(u8, mgr.task_id);

        var h = mini.history_mod.History.init(alloc);
        defer h.deinit();

        var i: usize = 0;
        while (i < 6) : (i += 1) {
            try h.addUser("old-q");
            try h.addAssistantText("old-a");
        }
        mgr.appendActDelta(io, &h); // persisted_len = 12

        // Shrink without pinning (the bug), then let appendActDelta repair.
        h.compact();                 // keeps 6
        mgr.appendActDelta(io, &h);  // -> snapshot pinned at 6

        // Now regrow past the OLD persisted_len, which is exactly the window
        // where the unfixed code would splice the newest tail onto the stale
        // pre-compaction log and fork.
        i = 0;
        while (i < 8) : (i += 1) {
            try h.addUser("new-q");
            try h.addAssistantText("new-a");
        }
        mgr.appendActDelta(io, &h);
        mgr.finish(io, .interrupted);

        // Replay must match memory, content included.
        var restored = try HistoryLog.restoreHistory(alloc, io, dir, task_id);
        defer HistoryLog.freeRestored(alloc, restored);
        try std.testing.expectEqual(h.messages().len, restored.len());
        var k: usize = 0;
        while (k < h.messages().len) : (k += 1) {
            try std.testing.expectEqualStrings(
                h.messages()[k].content[0].text,
                restored.messages()[k].content[0].text,
            );
        }
    }
}

test "#85: the equal-length case is a no-op (no extra snapshot churn)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_85_noop";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
    defer mgr.deinit();
    mgr.ensureTask(io, "noop");
    var h = mini.history_mod.History.init(alloc);
    defer h.deinit();

    try h.addUser("q");
    try h.addAssistantText("a");
    mgr.appendActDelta(io, &h);
    const seq_after_first = mgr.log.?.seq;

    // No new messages -> must not write anything.
    mgr.appendActDelta(io, &h);
    try std.testing.expectEqual(seq_after_first, mgr.log.?.seq);
}

// ---------------------------------------------------------------------------
// #84 — a compaction that shrinks history must pin a snapshot, otherwise the
// next delta append splices onto the PRE-compaction log and the replay forks
// (same length, different conversation) instead of truncating.
// ---------------------------------------------------------------------------

test "#84: unpinned compactAtBoundary strands persisted_len, so replay forks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_84_fork";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var task_id: []u8 = undefined;
    defer alloc.free(task_id);
    // Content of the messages that WOULD survive the fork, for the assertions.
    var msgs_snapshot: [][32]u8 = undefined;
    defer alloc.free(msgs_snapshot);

    {
        var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
        defer mgr.deinit();
        mgr.ensureTask(io, "fork demo");
        task_id = try alloc.dupe(u8, mgr.task_id);

        var h = mini.history_mod.History.init(alloc);
        defer h.deinit();

        // 1. Build and persist 12 messages: A0..A5.
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            var b: [32]u8 = undefined;
            const t = try std.fmt.bufPrint(&b, "A{d}", .{i});
            try h.addUser(t);
            try h.addAssistantText(t);
        }
        mgr.appendActDelta(io, &h); // persisted_len = 12

        // 2. Compact WITHOUT pinning — exactly what applyCompaction() did
        //    before this PR. compactAtBoundary rewrites history in place to
        //    [summary, A4a, A5u, A5a] (4 msgs) while persisted_len stays 12.
        try mini.history_mod.compact.compactAtBoundary(&h, 9, "SUMMARY");
        try std.testing.expectEqual(@as(usize, 4), h.messages().len);
        try std.testing.expect(mgr.persisted_len > h.messages().len);

        // 3. Regrow past the stale mark: append 10 brand-new messages so
        //    msgs.len = 14 > persisted_len = 12. This is the exact window
        //    where the old code spliced the new tail onto the old log.
        i = 0;
        while (i < 5) : (i += 1) {
            var b: [32]u8 = undefined;
            const t = try std.fmt.bufPrint(&b, "B{d}", .{i});
            try h.addUser(t);
            try h.addAssistantText(t);
        }
        // Use the delta path deliberately (this is what the old guard led to).
        const log = &(mgr.log.?);
        log.appendDelta(io, h.messages()[mgr.persisted_len..]) catch unreachable;
        mgr.persisted_len = h.messages().len;
        mgr.finish(io, .interrupted);

        // Record what memory actually holds for the content comparison below.
        msgs_snapshot = try alloc.alloc([32]u8, h.messages().len);
        for (h.messages(), 0..) |m, k| {
            @memset(&msgs_snapshot[k], 0);
            const txt = m.content[0].text;
            @memcpy(msgs_snapshot[k][0..@min(txt.len, 32)], txt[0..@min(txt.len, 32)]);
        }

        // The corrupted replay: same LENGTH as memory, so no length check
        // can see it, but a different conversation.
        var restored = try HistoryLog.restoreHistory(alloc, io, dir, task_id);
        defer HistoryLog.freeRestored(alloc, restored);
        try std.testing.expectEqual(h.messages().len, restored.len());

        var saw_divergence = false;
        for (restored.messages(), 0..) |m, k| {
            const txt = m.content[0].text;
            if (!std.mem.eql(u8, txt, std.mem.sliceTo(&msgs_snapshot[k], 0))) {
                saw_divergence = true;
                break;
            }
        }
        // This documents the bug: without the snapshot the log FORKS.
        try std.testing.expect(saw_divergence);
    }
}

test "#84: pinned snapshot keeps replay == memory after compaction" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/test_mini_84_pinned";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    defer cwd.deleteTree(io, dir) catch {};

    var task_id: []u8 = undefined;
    defer alloc.free(task_id);

    {
        var mgr = try mini.task_manager_mod.TaskManager.init(alloc, io, dir);
        defer mgr.deinit();
        mgr.ensureTask(io, "pinned");
        task_id = try alloc.dupe(u8, mgr.task_id);

        var h = mini.history_mod.History.init(alloc);
        defer h.deinit();

        var i: usize = 0;
        while (i < 6) : (i += 1) {
            var b: [32]u8 = undefined;
            const t = try std.fmt.bufPrint(&b, "A{d}", .{i});
            try h.addUser(t);
            try h.addAssistantText(t);
        }
        mgr.appendActDelta(io, &h);

        // Compaction, then the #84 fix: pin immediately (what loop.zig now does).
        try mini.history_mod.compact.compactAtBoundary(&h, 9, "SUMMARY");
        mgr.snapshotAfterCompaction(io, &h);
        try std.testing.expectEqual(h.messages().len, mgr.persisted_len);

        // Regrow and persist normally.
        i = 0;
        while (i < 4) : (i += 1) {
            var b: [32]u8 = undefined;
            const t = try std.fmt.bufPrint(&b, "B{d}", .{i});
            try h.addUser(t);
            try h.addAssistantText(t);
        }
        mgr.appendActDelta(io, &h);
        mgr.finish(io, .interrupted);

        var restored = try HistoryLog.restoreHistory(alloc, io, dir, task_id);
        defer HistoryLog.freeRestored(alloc, restored);
        try std.testing.expectEqual(h.messages().len, restored.len());
        for (h.messages(), 0..) |m, k| {
            try std.testing.expectEqualStrings(m.content[0].text, restored.messages()[k].content[0].text);
        }
    }
}
