//! graph_store.zig — Event-Sourced Procedural Graph Storage for MemAct.
//!
//! Manages persistent Procedural Graph storage at `~/.mini/memory/<project_hash>/pgraph.jsonl`.
//! Replays JSONL event stream into `lib.graph.Graph`, tracks tool transitions
//! (PG-2 population pipeline), and generates localized h-hop situational guidance (PG-3).

const std = @import("std");
const Allocator = std.mem.Allocator;
const graph_mod = @import("../../lib/graph.zig");
const Graph = graph_mod.Graph;
const NodeId = graph_mod.NodeId;
const EdgeId = graph_mod.EdgeId;
const RelationType = graph_mod.RelationType;
const NodeType = graph_mod.NodeType;
const EdgeAttributes = graph_mod.EdgeAttributes;
const EdgeRecord = graph_mod.EdgeRecord;
const repairCycles = graph_mod.repairCycles;
const applyEventJson = graph_mod.applyEventJson;
const utils = @import("../utils.zig");
const prompts_mod = @import("../prompts.zig");

pub const PGraphStore = struct {
    alloc: Allocator,
    dir_path: []u8,
    file_path: []u8,
    graph: Graph,
    transitions: std.StringHashMap(u32),
    auto_populate: bool = true,
    id_counter: u64 = 0,

    /// Initialize Procedural Graph store at `dir_path` (e.g. `~/.mini/memory/<project_hash>/`).
    pub fn init(alloc: Allocator, io: std.Io, dir_path: []const u8) !PGraphStore {
        const dir_dup = try alloc.dupe(u8, dir_path);
        errdefer alloc.free(dir_dup);

        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, dir_dup) catch {};

        const file_path = try std.fs.path.join(alloc, &.{ dir_dup, "pgraph.jsonl" });
        errdefer alloc.free(file_path);

        return .{
            .alloc = alloc,
            .dir_path = dir_dup,
            .file_path = file_path,
            .graph = Graph.init(alloc),
            .transitions = std.StringHashMap(u32).init(alloc),
            .auto_populate = true,
            .id_counter = 0,
        };
    }

    pub fn deinit(self: *PGraphStore) void {
        var it = self.transitions.keyIterator();
        while (it.next()) |k| {
            self.alloc.free(k.*);
        }
        self.transitions.deinit();
        self.graph.deinit();
        self.alloc.free(self.file_path);
        self.alloc.free(self.dir_path);
    }

    /// Generate unique event ID: prefix + timestamp hex + counter hex + pid hex.
    fn nextId(self: *PGraphStore, prefix: []const u8) ![]u8 {
        self.id_counter += 1;
        return std.fmt.allocPrint(self.alloc, "{s}_{x}_{x}_{x}", .{
            prefix,
            utils.milliTimestamp(),
            self.id_counter,
            std.c.getpid(),
        });
    }

    /// Load index from `pgraph.jsonl`.
    /// If file does not exist, seed foundational default tools and procedural transitions.
    pub fn loadIndex(self: *PGraphStore, io: std.Io) !void {
        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(io, self.file_path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                try self.seedDefaults(io);
                return;
            }
            return err;
        };
        defer file.close(io);

        const stat = try file.stat(io);
        if (stat.size == 0) {
            try self.seedDefaults(io);
            return;
        }

        const buf = try self.alloc.alloc(u8, @intCast(stat.size));
        defer self.alloc.free(buf);
        const n = try utils.readAll(io, file, buf);

        var it = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            applyEventJson(&self.graph, line) catch continue;
        }

        // Repair any detected cycle to ensure DAG invariant
        _ = repairCycles(&self.graph, self.alloc) catch 0;
    }

    /// Append a single event line to `pgraph.jsonl` and update in-memory graph.
    pub fn appendEvent(self: *PGraphStore, io: std.Io, line: []const u8) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;

        // 1. Update in-memory graph
        try applyEventJson(&self.graph, trimmed);

        // 2. Append to disk
        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(io, self.file_path, .{ .mode = .read_write }) catch |err| blk: {
            if (err == error.FileNotFound) {
                break :blk try cwd.createFile(io, self.file_path, .{});
            }
            return err;
        };
        defer file.close(io);

        const end_offset = try file.length(io);
        var write_buf = try self.alloc.alloc(u8, trimmed.len + 1);
        defer self.alloc.free(write_buf);
        @memcpy(write_buf[0..trimmed.len], trimmed);
        write_buf[trimmed.len] = '\n';

        try file.writePositionalAll(io, write_buf, end_offset);
    }

    const default_tool_names = [_][]const u8{
        "bash",
        "file_read",
        "file_write",
        "file_edit",
        "multi_file_edit",
        "glob",
        "grep",
        "list_dir",
        "session_diagnostics",
        "subagent",
    };

    const DefaultEdgeSeed = struct {
        src: []const u8,
        rel: []const u8,
        dst: []const u8,
    };

    const default_edge_seeds = [_]DefaultEdgeSeed{
        .{ .src = "grep", .rel = "LEADS_TO", .dst = "file_read" },
        .{ .src = "glob", .rel = "LEADS_TO", .dst = "file_read" },
        .{ .src = "file_edit", .rel = "LEADS_TO", .dst = "bash" },
        .{ .src = "multi_file_edit", .rel = "LEADS_TO", .dst = "bash" },
        .{ .src = "file_write", .rel = "LEADS_TO", .dst = "bash" },
        .{ .src = "bash", .rel = "TRIGGERS", .dst = "grep" },
        .{ .src = "bash", .rel = "TRIGGERS", .dst = "session_diagnostics" },
    };

    fn seedDefaultNodes(self: *PGraphStore, io: std.Io) !void {
        // PSEUDOCODE: Append default core tool nodes structurally without behavioral rules.
        for (default_tool_names) |name| {
            const nid = try self.nextId("pgn");
            defer self.alloc.free(nid);
            const line = try std.fmt.allocPrint(self.alloc,
                \\{{"ev":"add_node","id":"{s}","node":{{"name":"{s}","type":"tool_action"}}}}
            , .{ nid, name });
            defer self.alloc.free(line);
            try self.appendEvent(io, line);
        }
    }

    fn seedDefaultEdges(self: *PGraphStore, io: std.Io) !void {
        // PSEUDOCODE: Append default procedural edge topology without behavioral rules.
        for (default_edge_seeds) |de| {
            const eid = try self.nextId("pge");
            defer self.alloc.free(eid);
            const line = try std.fmt.allocPrint(self.alloc,
                \\{{"ev":"add_edge","id":"{s}","edge":{{"src":"{s}","rel":"{s}","dst":"{s}"}}}}
            , .{ eid, de.src, de.rel, de.dst });
            defer self.alloc.free(line);
            try self.appendEvent(io, line);
        }
    }

    /// Pre-seed foundational tool nodes and common developer workflow transitions.
    pub fn seedDefaults(self: *PGraphStore, io: std.Io) !void {
        // PSEUDOCODE:
        // 1. Pre-seed default core tool nodes.
        // 2. Pre-seed standard procedural transitions between tools.
        try self.seedDefaultNodes(io);
        try self.seedDefaultEdges(io);
    }

    /// Render a compact 2-hop causal chain for a node by
    /// its Node ID (from a memory entry's `node_ref`). Returns the node name,
    /// up to `max` cause/effect neighbors with LEADS_TO guidance. `null` when
    /// the id is dangling (node missing or no active edges) — the record then
    /// renders without graph context.
    pub fn enrichNode(
        self: *PGraphStore,
        alloc: Allocator,
        node_id: NodeId,
        max: usize,
    ) !?[]u8 {
        // PSEUDOCODE:
        // 1. Null-guard: node id must be within the active graph.
        // 2. Collect active out (effects) and in (causes) edges, cap at `max`.
        // 3. Render "[Procedural Context (name)]" header + edge lines.
        //    Empty (no active edges) -> null, so the record renders plain.
        if (node_id >= self.graph.nodes.items.len) return null;
        const node_name = self.graph.nodes.items[node_id].name;

        var body = utils.BufWriter.init(alloc);
        errdefer body.deinit();

        var emitted: usize = 0;
        // Outgoing effects: node -> next.
        for (self.graph.edges.items) |edge| {
            if (emitted >= max) break;
            if (!edge.is_active or edge.src != node_id) continue;
            if (edge.dst >= self.graph.nodes.items.len) continue;
            try self.formatSuggestedEdge(&body, edge);
            emitted += 1;
        }
        // Incoming causes: prev -> node.
        for (self.graph.edges.items) |edge| {
            if (emitted >= max) break;
            if (!edge.is_active or edge.dst != node_id) continue;
            if (edge.src >= self.graph.nodes.items.len) continue;
            try self.formatSuggestedEdge(&body, edge);
            emitted += 1;
        }

        if (emitted == 0) return null;

        // `toOwnedSlice` empties `body` (its `deinit` is then a no-op).
        const body_text = try body.toOwnedSlice();
        defer alloc.free(body_text);
        return std.fmt.allocPrint(alloc, prompts_mod.pg_context_header_fmt, .{ node_name, body_text }) catch return null;
    }

    /// Match tool action string to known node ID (with common alias normalization).
    pub fn matchNode(self: *const PGraphStore, action_name: []const u8) ?NodeId {
        const normalized = if (std.mem.eql(u8, action_name, "run_command") or std.mem.eql(u8, action_name, "sh"))
            "bash"
        else if (std.mem.eql(u8, action_name, "read_file") or std.mem.eql(u8, action_name, "view_file") or std.mem.eql(u8, action_name, "read"))
            "file_read"
        else if (std.mem.eql(u8, action_name, "write_to_file") or std.mem.eql(u8, action_name, "write"))
            "file_write"
        else if (std.mem.eql(u8, action_name, "replace_file_content") or std.mem.eql(u8, action_name, "patch"))
            "file_edit"
        else if (std.mem.eql(u8, action_name, "multi_replace_file_content"))
            "multi_file_edit"
        else if (std.mem.eql(u8, action_name, "grep_search"))
            "grep"
        else
            action_name;

        return self.graph.findNodeByName(normalized);
    }

    /// Check whether `to` node is reachable from `from` node via active directed edges.
    fn isReachable(graph: *const Graph, from: NodeId, to: NodeId, alloc: Allocator) bool {
        if (from == to) return true;
        var visited = std.AutoHashMap(NodeId, void).init(alloc);
        defer visited.deinit();
        var queue = std.ArrayList(NodeId).empty;
        defer queue.deinit(alloc);

        queue.append(alloc, from) catch return false;
        visited.put(from, {}) catch return false;

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const curr = queue.items[head];
            if (curr == to) return true;
            if (curr >= graph.out_adj.items.len) continue;
            for (graph.out_adj.items[curr].items) |eid| {
                if (eid >= graph.edges.items.len) continue;
                const edge = graph.edges.items[eid];
                if (!edge.is_active) continue;
                if (!visited.contains(edge.dst)) {
                    if (edge.dst == to) return true;
                    visited.put(edge.dst, {}) catch continue;
                    queue.append(alloc, edge.dst) catch continue;
                }
            }
        }
        return false;
    }

    fn isObservationalOrGeneric(name: []const u8) bool {
        return std.mem.eql(u8, name, "bash") or
            std.mem.eql(u8, name, "file_read") or
            std.mem.eql(u8, name, "session_diagnostics");
    }

    fn formatSuggestedEdge(self: *PGraphStore, bw: *utils.BufWriter, edge: EdgeRecord) !void {
        const src_name = self.graph.nodes.items[edge.src].name;
        const dst_name = self.graph.nodes.items[edge.dst].name;
        try bw.print("- `{s}` → `{s}` ({s})\n", .{ src_name, dst_name, edge.rel.toString() });
        if (edge.attr.condition) |cond| {
            if (cond.len > 0) try bw.print("  - Condition: {s}\n", .{cond});
        }
        if (edge.attr.guidance) |guid| {
            if (guid.len > 0) try bw.print("  - Suggestion: {s}\n", .{guid});
        }
        if (edge.attr.pitfalls) |pit| {
            if (pit.len > 0) try bw.print("  - Pitfalls: {s}\n", .{pit});
        }
    }

    fn hasActiveEdge(graph: *const Graph, src_id: usize, dst_id: usize) bool {
        // PSEUDOCODE: Check if active directed edge exists between src_id and dst_id.
        const edges = if (src_id < graph.out_adj.items.len) graph.out_adj.items[src_id].items else &.{};
        for (edges) |eid| {
            if (eid < graph.edges.items.len) {
                const edge = graph.edges.items[eid];
                if (edge.is_active and edge.dst == dst_id) return true;
            }
        }
        return false;
    }

    fn promoteCandidateEdge(self: *PGraphStore, io: std.Io, src_name: []const u8, dst_name: []const u8) !void {
        // PSEUDOCODE: Generate edge ID and append add_edge event to JSONL, then repair cycles.
        const eid = try self.nextId("pge");
        defer self.alloc.free(eid);

        const line = try std.fmt.allocPrint(self.alloc,
            \\{{"ev":"add_edge","id":"{s}","edge":{{"src":"{s}","rel":"LEADS_TO","dst":"{s}"}}}}
        , .{ eid, src_name, dst_name });
        defer self.alloc.free(line);

        try self.appendEvent(io, line);
        _ = repairCycles(&self.graph, self.alloc) catch 0;
    }

    /// Record a transition between two tool actions.
    /// If transition frequency reaches threshold N=3, automatically persists candidate edge.
    pub fn recordTransition(self: *PGraphStore, io: std.Io, src_action: []const u8, dst_action: []const u8) !void {
        // PSEUDOCODE:
        // 1. Guard against self-transitions or generic tool pairs.
        // 2. Validate nodes exist and no active or reverse edges exist.
        // 3. Increment transition counter and promote if threshold N=3 reached.
        if (!self.auto_populate or std.mem.eql(u8, src_action, dst_action)) return;

        const src_id = self.matchNode(src_action) orelse return;
        const dst_id = self.matchNode(dst_action) orelse return;
        const src_name = self.graph.nodes.items[src_id].name;
        const dst_name = self.graph.nodes.items[dst_id].name;

        if (isObservationalOrGeneric(src_name) and isObservationalOrGeneric(dst_name)) return;
        if (hasActiveEdge(&self.graph, src_id, dst_id)) return;
        if (hasActiveEdge(&self.graph, dst_id, src_id)) return;
        if (isReachable(&self.graph, dst_id, src_id, self.alloc)) return;

        const key = try std.fmt.allocPrint(self.alloc, "{s}->{s}", .{ src_name, dst_name });
        defer self.alloc.free(key);

        if (self.transitions.getPtr(key)) |count_ptr| {
            count_ptr.* += 1;
            if (count_ptr.* >= 3) {
                try self.promoteCandidateEdge(io, src_name, dst_name);
            }
        } else {
            const owned_key = try self.alloc.dupe(u8, key);
            try self.transitions.put(owned_key, 1);
        }
    }
};
