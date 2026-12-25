//! test_memact_tools.zig — Integration tests for MemAct tools, registry wiring,
//! policy enforcement, and CodeAct `mini.memory*` bindings.

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");

const agent_mod = mini.agent_mod;
const config_mod = mini.config_mod;
const hooks_mod = mini.hooks_mod;
const memory_store_mod = mini.memory_store_mod;
const quickjs = mini.quickjs_engine;
const registry = mini.tools_mod;
const tokens_mod = mini.tokens_mod;
const tool_timeout = mini.tool_timeout_mod;

fn defaultTestConfig() config_mod.Config {
    var cfg: config_mod.Config = undefined;
    cfg.memact_enabled = true;
    cfg.memact_top_k = 8;
    cfg.memact_memory_budget = 2000;
    cfg.memact_extract = "off";
    cfg.memact_expansion = false;
    cfg.memact_pg_w = 3;
    cfg.memory_max_entry_tokens = 800;
    cfg.memory_max_writes_per_session = 10;
    cfg.memory_dedup_similarity = 0.90;
    return cfg;
}

fn initTestAgent(
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: *const config_mod.Config,
    store: ?*memory_store_mod.MemoryStore,
) agent_mod.AgentLoop {
    var agent: agent_mod.AgentLoop = undefined;
    agent.alloc = alloc;
    agent.io = io;
    agent.config = cfg;
    agent.memory_store = store;
    agent.pg_store = null;
    agent.last_executed_tool = null;
    agent.recent_tools = .empty;
    agent.read_skills = .empty;
    agent.coordinator = mini.act_queue_mod.ActCoordinator.init(alloc);
    agent.token_estimator = tokens_mod.TokenEstimator.init(alloc);
    agent.memory_writes_this_session = 0;
    agent.current_act_id = 1;
    agent.journal = null;
    agent.last_act_failed = false;
    return agent;
}

fn deinitTestAgent(agent: *agent_mod.AgentLoop) void {
    if (agent.last_executed_tool) |t| agent.alloc.free(t);
    for (agent.recent_tools.items) |t| agent.alloc.free(t);
    agent.recent_tools.deinit(agent.alloc);
    for (agent.read_skills.items) |s| agent.alloc.free(s);
    agent.read_skills.deinit(agent.alloc);
    agent.coordinator.deinit();
    agent.token_estimator.deinit();
}

fn extractId(text: []const u8) ?[]const u8 {
    const marker = "id=";
    const start = (std.mem.indexOf(u8, text, marker) orelse return null) + marker.len;
    var end = start;
    while (end < text.len) : (end += 1) {
        const ch = text[end];
        if (ch == ',' or ch == ')' or ch == ' ' or ch == '|' or ch == ']' or ch == '\n') break;
    }
    if (end <= start) return null;
    return text[start..end];
}

fn countJsonlLines(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !usize {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try alloc.alloc(u8, @intCast(stat.size));
    defer alloc.free(buf);
    const n = try mini.utils.readAll(io, file, buf);
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
}

const HookTracker = struct {
    var post_error_count: usize = 0;
    var last_tool: [64]u8 = undefined;
    var last_tool_len: usize = 0;

    fn reset() void {
        post_error_count = 0;
        last_tool_len = 0;
    }

    fn listener(payload: hooks_mod.HookPayload) void {
        if (std.mem.eql(u8, payload.event, "post-tool-use") and payload.is_error) {
            post_error_count += 1;
            if (payload.tool_name) |tn| {
                const n = @min(tn.len, last_tool.len);
                @memcpy(last_tool[0..n], tn[0..n]);
                last_tool_len = n;
            }
        }
    }
};

test "memact registry: definitions, tiers, aliases, and timeout classification" {
    const required = [_][]const u8{
        "memory_write",
        "memory_recall",
        "memory_read",
        "memory_delete",
    };

    const defs = registry.getDefinitions();
    for (required) |name| {
        var found = false;
        for (defs) |td| {
            if (std.mem.eql(u8, td.name, name)) {
                found = true;
                try testing.expect(std.mem.indexOf(u8, td.input_schema_json, "\"timeout_ms\"") != null);
                break;
            }
        }
        try testing.expect(found);
        try testing.expect(registry.isEssentialTool(name));
        try testing.expect(registry.isCoreTool(name));
        try testing.expect(!registry.isDeferredTool(name));
        try testing.expectEqual(tool_timeout.Kind.inline_fast, tool_timeout.classifyTool(name));
    }

    try testing.expectEqualStrings("memory_delete", registry.normalizeToolName("memory_forget"));
    try testing.expectEqualStrings("memory_recall", registry.normalizeToolName("memory_search"));
    try testing.expectEqualStrings("memory_read", registry.normalizeToolName("memory_list"));
    try testing.expectEqual(tool_timeout.Kind.inline_fast, tool_timeout.classifyTool("memory_forget"));
    try testing.expectEqual(tool_timeout.Kind.inline_fast, tool_timeout.classifyTool("memory_search"));
    try testing.expectEqual(tool_timeout.Kind.inline_fast, tool_timeout.classifyTool("memory_list"));
}

test "memact tools: write persistence, recall, read, delete, and aliases" {
    const alloc = testing.allocator;
    const io = testing.io;
    registry.setPolicy(null, null);

    var path_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, "/tmp/test_mini_memact_crud_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var store = try memory_store_mod.MemoryStore.init(alloc, io, dir);
    defer store.deinit();

    var cfg = defaultTestConfig();
    var agent = initTestAgent(alloc, io, &cfg, &store);
    defer deinitTestAgent(&agent);
    agent_mod.activateTurnHooks(&agent);
    defer agent_mod.deactivateTurnHooks();

    // 1. Persist semantic entry with keywords.
    const w1 = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"Zig 0.16 std.http replaces libcurl for all HTTP calls","kind":"decision","keywords":["zig","http","networking"]}
        ,
    );
    defer alloc.free(w1.output);
    try testing.expect(!w1.is_error);
    const id1 = try alloc.dupe(u8, extractId(w1.output).?);
    defer alloc.free(id1);

    // 2. Persist project_state entry via kind="file_state".
    const w2 = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"Active refactor touches src/tools/memory.zig and registry","kind":"file_state","keywords":["refactor","memory"]}
        ,
    );
    defer alloc.free(w2.output);
    try testing.expect(!w2.is_error);
    const id2 = try alloc.dupe(u8, extractId(w2.output).?);
    defer alloc.free(id2);

    // Confirm real persistence on disk.
    const persisted = try store.loadIndex(io);
    defer memory_store_mod.MemoryStore.freeEntries(alloc, persisted);
    try testing.expectEqual(@as(usize, 2), persisted.len);
    try testing.expectEqualStrings("semantic", persisted[0].type);
    try testing.expectEqualStrings("project_state", persisted[1].type);

    // 3. memory_read list mode (newest-first, pagination, type filter).
    const list_all = try registry.executeToolDetailed(alloc, io, "memory_read", "{}");
    defer alloc.free(list_all.output);
    try testing.expect(!list_all.is_error);
    const pos_id2 = std.mem.indexOf(u8, list_all.output, id2).?;
    const pos_id1 = std.mem.indexOf(u8, list_all.output, id1).?;
    try testing.expect(pos_id2 < pos_id1);

    const list_page = try registry.executeToolDetailed(alloc, io, "memory_read", "{\"limit\":1,\"offset\":1}");
    defer alloc.free(list_page.output);
    try testing.expect(!list_page.is_error);
    try testing.expect(std.mem.indexOf(u8, list_page.output, id1) != null);
    try testing.expect(std.mem.indexOf(u8, list_page.output, id2) == null);

    const list_alias = try registry.executeToolDetailed(alloc, io, "memory_list", "{\"type\":\"project_state\"}");
    defer alloc.free(list_alias.output);
    try testing.expect(!list_alias.is_error);
    try testing.expect(std.mem.indexOf(u8, list_alias.output, id2) != null);
    try testing.expect(std.mem.indexOf(u8, list_alias.output, id1) == null);

    // 4. memory_read by ID and missing ID.
    const read_in = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\"}}", .{id1});
    defer alloc.free(read_in);
    const read_one = try registry.executeToolDetailed(alloc, io, "memory_read", read_in);
    defer alloc.free(read_one.output);
    try testing.expect(!read_one.is_error);
    try testing.expect(std.mem.indexOf(u8, read_one.output, "Zig 0.16 std.http") != null);

    const read_miss = try registry.executeToolDetailed(alloc, io, "memory_read", "{\"id\":\"mem_missing\"}");
    defer alloc.free(read_miss.output);
    try testing.expect(read_miss.is_error);

    // 5. memory_recall BM25 + substring fallback + type filter + no match.
    const recall_bm25 = try registry.executeToolDetailed(alloc, io, "memory_recall", "{\"query\":\"libcurl http\",\"limit\":1}");
    defer alloc.free(recall_bm25.output);
    try testing.expect(!recall_bm25.is_error);
    try testing.expect(std.mem.indexOf(u8, recall_bm25.output, id1) != null);

    const recall_sub = try registry.executeToolDetailed(alloc, io, "memory_recall", "{\"query\":\"tools/memory\"}");
    defer alloc.free(recall_sub.output);
    try testing.expect(!recall_sub.is_error);
    try testing.expect(std.mem.indexOf(u8, recall_sub.output, id2) != null);

    const recall_alias = try registry.executeToolDetailed(alloc, io, "memory_search", "{\"query\":\"zig\",\"type\":\"semantic\"}");
    defer alloc.free(recall_alias.output);
    try testing.expect(!recall_alias.is_error);
    try testing.expect(std.mem.indexOf(u8, recall_alias.output, id1) != null);

    const recall_none = try registry.executeToolDetailed(alloc, io, "memory_recall", "{\"query\":\"completely_unmatched_xyz\"}");
    defer alloc.free(recall_none.output);
    try testing.expect(!recall_none.is_error);
    try testing.expect(std.mem.indexOf(u8, recall_none.output, "No matching memories") != null);

    // 6. memory_delete and memory_forget alias append tombstones and preserve audit trail.
    const del_in1 = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\"}}", .{id1});
    defer alloc.free(del_in1);
    const d1 = try registry.executeToolDetailed(alloc, io, "memory_delete", del_in1);
    defer alloc.free(d1.output);
    try testing.expect(!d1.is_error);

    const d1_again = try registry.executeToolDetailed(alloc, io, "memory_delete", del_in1);
    defer alloc.free(d1_again.output);
    try testing.expect(d1_again.is_error);

    const del_in2 = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\"}}", .{id2});
    defer alloc.free(del_in2);
    const d2 = try registry.executeToolDetailed(alloc, io, "memory_forget", del_in2);
    defer alloc.free(d2.output);
    try testing.expect(!d2.is_error);

    const remaining = try store.loadIndex(io);
    defer memory_store_mod.MemoryStore.freeEntries(alloc, remaining);
    try testing.expectEqual(@as(usize, 0), remaining.len);
    try testing.expectEqual(@as(usize, 4), try countJsonlLines(alloc, io, store.file_path));
}

test "memact policy: secret reject, oversize, exact skip, near-dup supersedes, explicit supersedes, and cap" {
    const alloc = testing.allocator;
    const io = testing.io;
    registry.setPolicy(null, null);

    var path_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, "/tmp/test_mini_memact_policy_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var store = try memory_store_mod.MemoryStore.init(alloc, io, dir);
    defer store.deinit();

    var cfg = defaultTestConfig();
    cfg.memory_max_entry_tokens = 25;
    cfg.memory_max_writes_per_session = 3;
    var agent = initTestAgent(alloc, io, &cfg, &store);
    defer deinitTestAgent(&agent);
    agent_mod.activateTurnHooks(&agent);
    defer agent_mod.deactivateTurnHooks();

    // 1. Secret rejected with is_error=true, nothing persisted.
    const sec = try registry.executeToolDetailed(alloc, io, "memory_write", "{\"content\":\"token is sk-test-12345\"}");
    defer alloc.free(sec.output);
    try testing.expect(sec.is_error);
    try testing.expect(std.mem.indexOf(u8, sec.output, "credential") != null);

    // 2. Oversize entry rejected.
    const big = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"This entry is deliberately much longer than twenty five estimated tokens so that the policy engine rejects it outright without silently truncating any critical architectural detail."}
        ,
    );
    defer alloc.free(big.output);
    try testing.expect(big.is_error);
    try testing.expect(std.mem.indexOf(u8, big.output, "token cap") != null);

    // 3. Valid write.
    const w1 = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"Decided to use Zig for runtime layer"}
        ,
    );
    defer alloc.free(w1.output);
    try testing.expect(!w1.is_error);
    try testing.expectEqual(@as(usize, 1), agent.memory_writes_this_session);

    // 4. Exact duplicate (case/whitespace variant) skipped with is_error=false, counter unchanged.
    const dup = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"decided   to USE zig  for runtime layer"}
        ,
    );
    defer alloc.free(dup.output);
    try testing.expect(!dup.is_error);
    try testing.expect(std.mem.indexOf(u8, dup.output, "skipped") != null);
    try testing.expectEqual(@as(usize, 1), agent.memory_writes_this_session);

    // 5. Near-duplicate deduplicates via supersedes: index stays 1 entry, JSONL has 2 lines.
    const near = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"For runtime layer decided to use Zig"}
        ,
    );
    defer alloc.free(near.output);
    try testing.expect(!near.is_error);
    try testing.expect(std.mem.indexOf(u8, near.output, "deduplicated") != null);
    const id_after_near = try alloc.dupe(u8, extractId(near.output).?);
    defer alloc.free(id_after_near);

    const idx_near = try store.loadIndex(io);
    defer memory_store_mod.MemoryStore.freeEntries(alloc, idx_near);
    try testing.expectEqual(@as(usize, 1), idx_near.len);
    try testing.expectEqual(@as(usize, 2), try countJsonlLines(alloc, io, store.file_path));

    // 6. Explicit supersedes with non-existent ID fails.
    const bad_sup = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"Switched to pure Zig std.http","supersedes":"mem_nope"}
        ,
    );
    defer alloc.free(bad_sup.output);
    try testing.expect(bad_sup.is_error);

    // 7. Explicit supersedes with valid ID updates (write #3 hits cap).
    const sup_json = try std.fmt.allocPrint(
        alloc,
        "{{\"content\":\"Switched runtime build to Zig 0.16\",\"supersedes\":\"{s}\"}}",
        .{id_after_near},
    );
    defer alloc.free(sup_json);
    const w3 = try registry.executeToolDetailed(alloc, io, "memory_write", sup_json);
    defer alloc.free(w3.output);
    try testing.expect(!w3.is_error);
    try testing.expectEqual(@as(usize, 3), agent.memory_writes_this_session);

    // 8. Session write cap reached.
    const capped = try registry.executeToolDetailed(
        alloc,
        io,
        "memory_write",
        \\{"content":"Another independent durable fact"}
        ,
    );
    defer alloc.free(capped.output);
    try testing.expect(capped.is_error);
    try testing.expect(std.mem.indexOf(u8, capped.output, "write cap") != null);
}

test "memact tools: unavailable agent and disabled store return is_error=true" {
    const alloc = testing.allocator;
    const io = testing.io;
    registry.setPolicy(null, null);
    agent_mod.deactivateTurnHooks();

    // No active agent.
    inline for (.{
        .{ "memory_write", "{\"content\":\"x\"}" },
        .{ "memory_recall", "{\"query\":\"x\"}" },
        .{ "memory_read", "{}" },
        .{ "memory_delete", "{\"id\":\"mem_1\"}" },
    }) |pair| {
        const res = try registry.executeToolDetailed(alloc, io, pair[0], pair[1]);
        defer alloc.free(res.output);
        try testing.expect(res.is_error);
    }

    // Active agent with memory_store = null.
    var cfg = defaultTestConfig();
    cfg.memact_enabled = false;
    var agent = initTestAgent(alloc, io, &cfg, null);
    defer deinitTestAgent(&agent);
    agent_mod.activateTurnHooks(&agent);
    defer agent_mod.deactivateTurnHooks();

    inline for (.{
        .{ "memory_write", "{\"content\":\"x\"}" },
        .{ "memory_recall", "{\"query\":\"x\"}" },
        .{ "memory_read", "{}" },
        .{ "memory_delete", "{\"id\":\"mem_1\"}" },
    }) |pair| {
        const res = try registry.executeToolDetailed(alloc, io, pair[0], pair[1]);
        defer alloc.free(res.output);
        try testing.expect(res.is_error);
        try testing.expect(std.mem.indexOf(u8, res.output, "disabled") != null);
    }
}

test "memact CodeAct bindings: read->write->read->recall->delete->read and policy/hooks" {
    const alloc = testing.allocator;
    const io = testing.io;
    registry.setPolicy(null, null);
    defer registry.setPolicy(null, null);

    var path_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&path_buf, "/tmp/test_mini_memact_js_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var store = try memory_store_mod.MemoryStore.init(alloc, io, dir);
    defer store.deinit();

    var cfg = defaultTestConfig();
    var agent = initTestAgent(alloc, io, &cfg, &store);
    defer deinitTestAgent(&agent);
    agent_mod.activateTurnHooks(&agent);
    defer agent_mod.deactivateTurnHooks();

    // 1. Single script calling read -> write -> read -> recall -> delete -> read (no false dedup error).
    var engine = try quickjs.Engine.init(alloc, io);
    defer engine.deinit();

    var res = try engine.eval(
        \\const before = mini.memoryRead();
        \\const wr = mini.memoryWrite("CodeAct stores durable architecture notes", { kind: "decision", keywords: ["codeact", "notes"] });
        \\const m = wr.message.match(/id=([^,\)\s]+)/);
        \\const id = m ? m[1] : "";
        \\const afterWrite = mini.memoryRead();
        \\const recalled = mini.memoryRecall("architecture notes", { limit: 3, type: "semantic" });
        \\const del = mini.memoryDelete(id);
        \\const afterDelete = mini.memoryRead();
        \\console.log(JSON.stringify({
        \\  beforeEmpty: before.indexOf("No active memories") !== -1,
        \\  writeOk: wr.ok,
        \\  hasIdAfterWrite: afterWrite.indexOf(id) !== -1,
        \\  recalledMatch: recalled.indexOf(id) !== -1,
        \\  delOk: del.ok,
        \\  afterEmpty: afterDelete.indexOf("No active memories") !== -1
        \\}));
    , "memact_flow.js");
    defer res.deinit();

    try testing.expect(!res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"beforeEmpty\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"writeOk\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"hasIdAfterWrite\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"recalledMatch\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"delOk\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "\"afterEmpty\":true") != null);

    // 2. Blocklist blocks mini.memoryWrite and fires post-tool-use error hook.
    HookTracker.reset();
    hooks_mod.setHookListener(&HookTracker.listener);
    defer hooks_mod.setHookListener(null);

    registry.setPolicy(null, "memory_write");
    var engine2 = try quickjs.Engine.init(alloc, io);
    defer engine2.deinit();

    var blk_res = try engine2.eval(
        \\mini.memoryWrite("should be blocked");
    , "memact_blk.js");
    defer blk_res.deinit();

    try testing.expect(blk_res.is_error);
    try testing.expect(std.mem.indexOf(u8, blk_res.error_message.?, "Security Policy Error") != null);
    try testing.expectEqual(@as(usize, 1), HookTracker.post_error_count);
    try testing.expectEqualStrings("memory_write", HookTracker.last_tool[0..HookTracker.last_tool_len]);

    const after_blk = try store.loadIndex(io);
    defer memory_store_mod.MemoryStore.freeEntries(alloc, after_blk);
    try testing.expectEqual(@as(usize, 0), after_blk.len);

    // 3. Allowlist allows mini.memoryRead and blocks mini.memoryDelete.
    registry.setPolicy("memory_read,memory_recall", null);
    var engine3 = try quickjs.Engine.init(alloc, io);
    defer engine3.deinit();

    var allow_ok = try engine3.eval(
        \\mini.memoryRead();
    , "memact_allow_ok.js");
    defer allow_ok.deinit();
    try testing.expect(!allow_ok.is_error);

    var allow_blk = try engine3.eval(
        \\mini.memoryDelete("mem_1");
    , "memact_allow_blk.js");
    defer allow_blk.deinit();
    try testing.expect(allow_blk.is_error);
    try testing.expect(std.mem.indexOf(u8, allow_blk.error_message.?, "Security Policy Error") != null);
}
