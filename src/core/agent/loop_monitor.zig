//! agent_loop_monitor.zig — Loop monitoring and orbit detection for AgentLoop.
//!
//! Provides stuck turn detection, loop repetition monitoring, and 3D trajectory
//! orbit analysis via procedural graph telemetry.

const std = @import("std");
const json_mod = @import("../json.zig");
const graph_store_mod = @import("../memact/graph_store.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;

pub fn isReadOnlyTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "file_read") or
        std.mem.eql(u8, name, "read") or
        std.mem.eql(u8, name, "grep") or
        std.mem.eql(u8, name, "glob") or
        std.mem.eql(u8, name, "list_dir") or
        std.mem.eql(u8, name, "session_diagnostics");
}

pub fn isMutatingTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "file_edit") or
        std.mem.eql(u8, name, "edit") or
        std.mem.eql(u8, name, "multi_file_edit") or
        std.mem.eql(u8, name, "file_write") or
        std.mem.eql(u8, name, "write");
}

/// True when the tool call only inspects the workspace (no mutation).
/// Includes read-only shell commands (`bash`/`sh`/`shell`/`terminal`), which are
/// the dominant exploratory action in practice, including `cd <dir> && ...`
/// chains and `VAR=value ` env prefixes.
pub fn isExploratoryToolCall(tool_name: []const u8, input_json: []const u8) bool {
    // PSEUDOCODE:
    // 1. Non-shell read-only tools (file_read, grep, glob, ...) are always exploratory.
    // 2. For shell tools, extract the command string from the tool input JSON.
    // 3. Delegate to isReadOnlyBashCommand() for segment-level read-only analysis.
    if (isReadOnlyTool(tool_name)) return true;

    const is_shell = std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "sh") or
        std.mem.eql(u8, tool_name, "shell") or
        std.mem.eql(u8, tool_name, "terminal");
    if (!is_shell) return false;

    const cmd = json_mod.findString(input_json, "command") orelse
        json_mod.findString(input_json, "cmd") orelse
        json_mod.findString(input_json, "script") orelse return false;
    return isReadOnlyBashCommand(cmd);
}

/// PSEUDOCODE:
/// 1. Reject commands containing write/mutation markers (sed -i, rm, git commit...).
/// 2. Reject output redirections, except harmless null/stderr redirects.
/// 3. Split into logical segments on &&, ||, ; (quote-aware).
/// 4. Each segment must be navigation (cd) or a read-only command (pipe-aware).
/// 5. Return true iff at least one non-navigation read-only command was seen.
fn isReadOnlyBashCommand(cmd: []const u8) bool {
    const full = std.mem.trim(u8, cmd, " \t\r\n");
    if (full.len == 0) return false;
    if (hasWriteMarker(full)) return false;
    if (hasUnsafeRedirect(full)) return false;

    var saw_readonly = false;
    var pos: usize = 0;
    while (pos < full.len) {
        const end = scanSegmentEnd(full, pos, false);
        const seg = full[pos..end];
        if (!segmentIsExploratory(seg)) return false;
        if (segmentHasReadOnlyCommand(seg)) saw_readonly = true;
        if (end >= full.len) break;
        pos = if (full[end] == ';') end + 1 else end + 2;
    }
    return saw_readonly;
}

const write_markers = [_][]const u8{
    "sed -i",  "sed --in-place", "cat <<",       "tee ",   "rm ",     "mv ",
    "cp ",     "mkdir ",         "touch ",       "chmod ", "chown ",  "git add",
    "git commit", "git checkout", "git reset",   "git apply", "git push",
};

fn hasWriteMarker(cmd: []const u8) bool {
    for (write_markers) |m| {
        if (std.mem.indexOf(u8, cmd, m) != null) return true;
    }
    return false;
}

/// Rejects `>` / `>>` redirections outside quotes while allowing null/stderr sinks
/// (`2>&1`, `2>/dev/null`, `1>/dev/null`, `>/dev/null`, `&>/dev/null`).
fn hasUnsafeRedirect(cmd: []const u8) bool {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        if (quote != 0) {
            if (c == '\\' and quote == '"' and i + 1 < cmd.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c != '>') continue;
        if (i + 1 < cmd.len and cmd[i + 1] == '>') return true;
        if (std.mem.startsWith(u8, cmd[i..], ">/dev/null")) continue;
        // "2>&1" / ">&1"
        if (i + 1 < cmd.len and cmd[i + 1] == '&') {
            if (i + 2 < cmd.len and cmd[i + 2] == '1') continue;
        }
        return true;
    }
    return false;
}

/// Returns the end index of a segment starting at `start`, respecting quotes.
/// Logical mode splits on `&&`, `||`, `;`; pipe mode splits on `|`.
fn scanSegmentEnd(cmd: []const u8, start: usize, pipe_mode: bool) usize {
    var i = start;
    var quote: u8 = 0;
    while (i < cmd.len) {
        const c = cmd[i];
        if (quote != 0) {
            if (c == '\\' and quote == '"' and i + 1 < cmd.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            i += 1;
            continue;
        }
        if (pipe_mode) {
            if (c == '|') return i;
        } else {
            if (c == '&' and i + 1 < cmd.len and cmd[i + 1] == '&') return i;
            if (c == '|' and i + 1 < cmd.len and cmd[i + 1] == '|') return i;
            if (c == ';') return i;
        }
        i += 1;
    }
    return cmd.len;
}

/// Strips leading `KEY=VALUE ` env assignments from a segment.
fn stripEnvAssignments(seg: []const u8) []const u8 {
    var s = seg;
    while (s.len > 0) {
        const sp = std.mem.indexOfAny(u8, s, " \t") orelse return s;
        const token = s[0..sp];
        if (std.mem.indexOfScalar(u8, token, '=') == null) return s;
        if (std.mem.indexOfScalar(u8, token, '"') != null or std.mem.indexOfScalar(u8, token, '\'') != null) return s;
        s = std.mem.trimStart(u8, s[sp..], " \t");
    }
    return s;
}

fn startsWithToken(seg: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, seg, name)) return false;
    if (seg.len == name.len) return true;
    const c = seg[name.len];
    return c == ' ' or c == '\t';
}

const readonly_commands = [_][]const u8{
    "cat",  "sed",  "grep",  "rg",   "head", "tail", "nl",  "awk",  "ls",
    "find", "wc",   "file",  "stat", "tree", "pwd",  "which",
    "git status", "git diff", "git log", "git show", "git rev-parse",
};

const readonly_filter_commands = [_][]const u8{
    "head", "tail", "grep", "rg", "sed", "awk", "wc",
    "sort", "uniq", "cut",  "tr", "cat", "nl",  "less", "more",
};

fn isReadOnlyCommandStage(seg: []const u8) bool {
    for (readonly_commands) |c| {
        if (startsWithToken(seg, c)) return true;
    }
    return false;
}

fn isReadOnlyFilterStage(seg: []const u8) bool {
    for (readonly_filter_commands) |c| {
        if (startsWithToken(seg, c)) return true;
    }
    return false;
}

fn isNavigationSegment(seg: []const u8) bool {
    return std.mem.eql(u8, seg, "cd") or startsWithToken(seg, "cd");
}

/// True when the logical segment contains at least one read-only command,
/// inspecting the first pipe stage only.
fn segmentHasReadOnlyCommand(seg: []const u8) bool {
    var s = std.mem.trim(u8, seg, " \t\r\n");
    s = stripEnvAssignments(s);
    s = std.mem.trim(u8, s, " \t\r\n");
    if (s.len == 0) return false;
    if (isNavigationSegment(s)) return false;
    const pipe_end = scanSegmentEnd(s, 0, true);
    const first = std.mem.trim(u8, s[0..pipe_end], " \t\r\n");
    return isReadOnlyCommandStage(first);
}

/// True when a logical segment is navigation (`cd ...`) or a read-only
/// command whose downstream pipe stages are all read-only filters.
fn segmentIsExploratory(seg: []const u8) bool {
    var s = std.mem.trim(u8, seg, " \t\r\n");
    s = stripEnvAssignments(s);
    s = std.mem.trim(u8, s, " \t\r\n");
    if (s.len == 0) return true;
    if (isNavigationSegment(s)) return true;

    var pos: usize = 0;
    var stage_idx: usize = 0;
    while (pos < s.len) {
        const end = scanSegmentEnd(s, pos, true);
        const stage = std.mem.trim(u8, s[pos..end], " \t\r\n");
        if (stage.len == 0) return false;
        const ok = if (stage_idx == 0) isReadOnlyCommandStage(stage) else isReadOnlyFilterStage(stage);
        if (!ok) return false;
        if (end >= s.len) break;
        pos = end + 1;
        stage_idx += 1;
    }
    return stage_idx > 0 or s.len > 0;
}

pub const MacroCycle = struct {
    period: usize,
    repetitions: usize,
};

/// Detects repeating patterns in tool name sequence:
/// - 2-cycle: [A, B, A, B] (period = 2)
/// - 3-cycle: [A, B, C, A, B, C] (period = 3)
pub fn detectMacroCycle(records: []const AgentLoop.ToolCallRecord, current_name: []const u8) ?MacroCycle {
    const len = records.len;
    // Check period 2: [A, B, A, B]
    if (len >= 3) {
        const b = current_name;
        const a = records[len - 1].name;
        if (!std.mem.eql(u8, a, b)) {
            if (std.mem.eql(u8, records[len - 2].name, b) and std.mem.eql(u8, records[len - 3].name, a)) {
                var reps: usize = 2;
                if (len >= 5 and std.mem.eql(u8, records[len - 4].name, b) and std.mem.eql(u8, records[len - 5].name, a)) {
                    reps = 3;
                }
                return .{ .period = 2, .repetitions = reps };
            }
        }
    }

    // Check period 3: [A, B, C, A, B, C]
    if (len >= 5) {
        const c = current_name;
        const b = records[len - 1].name;
        const a = records[len - 2].name;
        if (!std.mem.eql(u8, a, b) and !std.mem.eql(u8, b, c) and !std.mem.eql(u8, a, c)) {
            if (std.mem.eql(u8, records[len - 3].name, c) and
                std.mem.eql(u8, records[len - 4].name, b) and
                std.mem.eql(u8, records[len - 5].name, a))
            {
                var reps: usize = 2;
                if (len >= 8 and
                    std.mem.eql(u8, records[len - 6].name, c) and
                    std.mem.eql(u8, records[len - 7].name, b) and
                    std.mem.eql(u8, records[len - 8].name, a))
                {
                    reps = 3;
                }
                return .{ .period = 3, .repetitions = reps };
            }
        }
    }

    return null;
}

/// Gate 2: true when the most recent tool call this turn was a
/// mutating tool (file write/edit) and the act did not fail — indicating
/// the last mutation was verified successful, so a text-only turn is a
/// legitimate Final Answer rather than plan stalling.
pub fn hasRecentVerifiedMutation(self: *AgentLoop) bool {
    if (self.last_act_failed) return false;
    const recs = self.turn_tool_records.items;
    if (recs.len == 0) return false;
    const last = recs[recs.len - 1].name;
    return std.mem.startsWith(u8, last, "file_write") or
        std.mem.startsWith(u8, last, "file_edit") or
        std.mem.startsWith(u8, last, "edit") or
        std.mem.startsWith(u8, last, "write");
}

/// Records tool invocation into turn records and trajectory history, returning sliding window occurrences.
fn recordToolCallHistory(self: *AgentLoop, tool_name: []const u8, input_json: []const u8, args_hash: u64) !usize {
    // PSEUDOCODE:
    // 1. Update read-only counter (read-only tools AND read-only bash commands)
    // 2. Update consecutive duplicate counter
    // 3. Count occurrences in sliding window (max 10 recent items)
    // 4. Append to turn records (cap 16) and trajectory (cap 32)
    if (isExploratoryToolCall(tool_name, input_json)) {
        self.consecutive_readonly_count += 1;
    } else {
        self.consecutive_readonly_count = 0;
    }

    if (self.turn_tool_records.items.len > 0) {
        const last = self.turn_tool_records.items[self.turn_tool_records.items.len - 1];
        if (std.mem.eql(u8, last.name, tool_name) and last.args_hash == args_hash) {
            self.consecutive_dup_tool_count += 1;
        } else {
            self.consecutive_dup_tool_count = 1;
        }
    } else {
        self.consecutive_dup_tool_count = 1;
    }

    var window_count: usize = 1;
    const window_size = @min(self.turn_tool_records.items.len, 10);
    const start_idx = self.turn_tool_records.items.len - window_size;
    for (self.turn_tool_records.items[start_idx..]) |rec| {
        if (std.mem.eql(u8, rec.name, tool_name) and rec.args_hash == args_hash) {
            window_count += 1;
        }
    }

    if (self.turn_tool_records.items.len >= 16) {
        const oldest = self.turn_tool_records.orderedRemove(0);
        self.alloc.free(oldest.name);
    }
    const dup_name = try self.alloc.dupe(u8, tool_name);
    errdefer self.alloc.free(dup_name);
    try self.turn_tool_records.append(self.alloc, .{ .name = dup_name, .args_hash = args_hash });

    if (self.turn_tool_trajectory.items.len >= 32) {
        const oldest_t = self.turn_tool_trajectory.orderedRemove(0);
        self.alloc.free(oldest_t);
    }
    const dup_traj = try self.alloc.dupe(u8, tool_name);
    errdefer self.alloc.free(dup_traj);
    try self.turn_tool_trajectory.append(self.alloc, dup_traj);

    return window_count;
}

/// Evaluates circuit-breaker trip thresholds across repetitions, macro-cycles, and orbits.
fn evaluateLoopTrip(
    self: *AgentLoop,
    window_count: usize,
    macro_cycle: ?MacroCycle,
    traj_orbit: ?graph_store_mod.PGraphStore.OrbitInfo,
) bool {
    // PSEUDOCODE: Check consecutive or window caps -> macro-cycle >= 3 -> orbit >= orbit_cap
    if (self.consecutive_dup_tool_count >= self.config.action_loop_consecutive_cap or
        window_count >= self.config.action_loop_window_cap)
    {
        self.action_loop_tripped = true;
        self.last_loop_reason = if (self.consecutive_dup_tool_count >= self.config.action_loop_consecutive_cap)
            .identical_repeat
        else
            .window_repeat;
        return true;
    }
    if (macro_cycle) |mc| {
        if (mc.repetitions >= 3) {
            self.action_loop_tripped = true;
            self.last_loop_reason = if (mc.period == 2) .macro_cycle_2 else .macro_cycle_3;
            return true;
        }
    }
    if (traj_orbit) |orbit| {
        if (orbit.revolutions >= self.config.action_loop_orbit_cap) {
            self.action_loop_tripped = true;
            self.last_loop_reason = .orbit_cycle;
            return true;
        }
    }
    if (self.config.action_loop_readonly_trip_cap > 0 and
        self.consecutive_readonly_count >= self.config.action_loop_readonly_trip_cap)
    {
        self.action_loop_tripped = true;
        self.last_loop_reason = .readonly_budget;
        return true;
    }
    return false;
}

/// Evaluates warning thresholds across repetitions, macro-cycles, orbits, and read-only budgets.
fn evaluateLoopWarn(
    self: *AgentLoop,
    window_count: usize,
    macro_cycle: ?MacroCycle,
    traj_orbit: ?graph_store_mod.PGraphStore.OrbitInfo,
) bool {
    // PSEUDOCODE: Check consecutive >= 2 or window >= 3 -> macro-cycle cap -> orbit >= 1 -> readonly warn cap
    if (self.consecutive_dup_tool_count >= 2 or window_count >= 3) {
        self.last_loop_reason = if (self.consecutive_dup_tool_count >= 2) .identical_repeat else .window_repeat;
        return true;
    }
    if (macro_cycle) |mc| {
        if (mc.repetitions >= self.config.action_loop_macro_cycle_cap) {
            self.last_loop_reason = if (mc.period == 2) .macro_cycle_2 else .macro_cycle_3;
            return true;
        }
    }
    if (traj_orbit) |orbit| {
        if (orbit.revolutions >= 1) {
            self.last_loop_reason = .orbit_cycle;
            return true;
        }
    }
    if (self.consecutive_readonly_count >= self.config.action_loop_readonly_warn_cap) {
        self.last_loop_reason = .readonly_budget;
        return true;
    }
    return false;
}

/// Evaluates whether a tool call constitutes an action loop (consecutive identical, sliding window repeat,
/// macro-cycle alternating sequence, or read-only exploratory budget exceeded).
pub fn checkActionLoop(self: *AgentLoop, tool_name: []const u8, input_json: []const u8) !AgentLoop.LoopCheckResult {
    // PSEUDOCODE:
    // 1. Hash trimmed arguments and record tool call telemetry
    // 2. Detect macro-cycles and 3D trajectory orbits
    // 3. Early-return .trip if circuit breaker trips
    // 4. Early-return .warn if warning threshold met
    // 5. Otherwise return .allow
    const trimmed = std.mem.trim(u8, input_json, " \t\r\n");
    const args_hash = fuzzyArgsHash(trimmed);
    const macro_cycle = detectMacroCycle(self.turn_tool_records.items, tool_name);
    const window_count = try recordToolCallHistory(self, tool_name, input_json, args_hash);
    const traj_orbit = graph_store_mod.PGraphStore.detectTrajectoryOrbit(self.turn_tool_trajectory.items, tool_name);

    if (evaluateLoopTrip(self, window_count, macro_cycle, traj_orbit)) return .trip;
    if (evaluateLoopWarn(self, window_count, macro_cycle, traj_orbit)) return .warn;

    self.last_loop_reason = .none;
    return .allow;
}

pub fn clearTurnToolRecords(self: *AgentLoop) void {
    for (self.turn_tool_records.items) |rec| {
        self.alloc.free(rec.name);
    }
    self.turn_tool_records.clearRetainingCapacity();
    self.clearToolCache();
    for (self.turn_tool_trajectory.items) |t| {
        self.alloc.free(t);
    }
    self.turn_tool_trajectory.clearRetainingCapacity();
    self.consecutive_dup_tool_count = 0;
    self.consecutive_readonly_count = 0;
    self.last_loop_reason = .none;
}

pub fn deinitTurnToolRecords(self: *AgentLoop) void {
    self.clearTurnToolRecords();
    self.turn_tool_records.deinit(self.alloc);
    self.turn_tool_trajectory.deinit(self.alloc);
    self.clearToolCache();
    self.tool_cache.deinit(self.alloc);
}

/// Frees all cached tool results (called on turn reset and deinit).
pub fn clearToolCache(self: *AgentLoop) void {
    for (self.tool_cache.items) |entry| {
        self.alloc.free(entry.name);
        self.alloc.free(entry.result);
    }
    self.tool_cache.clearRetainingCapacity();
}

/// Whitespace-insensitive args hash: collapses runs of whitespace outside of
/// nothing (JSON args are compact strings; escaping keeps structure intact) so
/// that a replayed tool call with re-serialized JSON still matches the original
/// signature. Falls back to exact bytes when normalization is unnecessary.
pub fn fuzzyArgsHash(input_json: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    var i: usize = 0;
    var in_string = false;
    var prev_space = false;
    while (i < input_json.len) : (i += 1) {
        const c = input_json[i];
        if (in_string) {
            h.update(&[_]u8{c});
            if (c == '\\' and i + 1 < input_json.len) {
                i += 1;
                h.update(&[_]u8{input_json[i]});
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            prev_space = false;
            h.update(&[_]u8{c});
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            // Collapse whitespace runs outside strings into a single marker.
            if (!prev_space) h.update(&[_]u8{' '});
            prev_space = true;
            continue;
        }
        prev_space = false;
        h.update(&[_]u8{c});
    }
    return h.final();
}

/// Looks up a cached result for a read-only tool call with matching args.
/// Returns the cached result slice (owned by tool_cache, valid until clearToolCache).
pub fn lookupToolCache(self: *AgentLoop, tool_name: []const u8, args_hash: u64) ?[]const u8 {
    for (self.tool_cache.items) |entry| {
        if (entry.args_hash == args_hash and std.mem.eql(u8, entry.name, tool_name)) {
            return entry.result;
        }
    }
    return null;
}

/// Stores a tool result in the per-turn dedupe cache (cap 8 entries, FIFO eviction).
pub fn storeToolCache(self: *AgentLoop, tool_name: []const u8, args_hash: u64, result: []const u8) !void {
    if (self.tool_cache.items.len >= 8) {
        const oldest = self.tool_cache.orderedRemove(0);
        self.alloc.free(oldest.name);
        self.alloc.free(oldest.result);
    }
    try self.tool_cache.append(self.alloc, .{
        .name = try self.alloc.dupe(u8, tool_name),
        .args_hash = args_hash,
        .result = try self.alloc.dupe(u8, result),
    });
}

test "loop_monitor: isExploratoryToolCall detects read-only bash commands with prefixes" {
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"cd /repo && sed -n '1,50p' a.gd\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"cd '/my repo' && grep -n foo b.gd\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"LC_ALL=C rg pat src/\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"git diff --stat\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"nl -ba file.zig | head -n 40\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"grep foo a.gd 2>/dev/null\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"grep -n '->' a.zig 2>&1\"}"));

    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"sed -i 's/a/b/' f.txt\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"echo x > f.txt\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"cd /repo && zig build test\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"cd /repo && sed -n '1,10p' a.gd && zig build\"}"));
    try std.testing.expect(!isExploratoryToolCall("file_edit", "{\"path\":\"a.gd\"}"));
}

test "loop_monitor: readonly_budget trips on repeated read-only bash commands and resets on file_edit" {
    const alloc = std.testing.allocator;
    const config_mod = @import("../config.zig");
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 10;
    cfg.action_loop_window_cap = 10;
    cfg.action_loop_readonly_warn_cap = 2;
    cfg.action_loop_readonly_trip_cap = 3;
    cfg.action_loop_macro_cycle_cap = 5;
    cfg.action_loop_orbit_cap = 5;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.pg_store = null;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.action_loop_tripped = false;
    agent.last_loop_reason = .none;
    defer deinitTurnToolRecords(&agent);

    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, try checkActionLoop(&agent, "bash", "{\"command\":\"cd /repo && sed -n '1,20p' a.gd\"}"));
    try std.testing.expectEqual(@as(usize, 1), agent.consecutive_readonly_count);

    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, try checkActionLoop(&agent, "bash", "{\"command\":\"cd /repo && grep -n foo b.gd\"}"));
    try std.testing.expectEqual(@as(usize, 2), agent.consecutive_readonly_count);

    // Mutating call resets counter.
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, try checkActionLoop(&agent, "file_edit", "{\"path\":\"a.gd\",\"old_string\":\"x\",\"new_string\":\"y\"}"));
    try std.testing.expectEqual(@as(usize, 0), agent.consecutive_readonly_count);

    // Three consecutive read-only bash calls trip readonly_budget.
    _ = try checkActionLoop(&agent, "bash", "{\"command\":\"cd /repo && head -n 30 c.gd\"}");
    _ = try checkActionLoop(&agent, "bash", "{\"command\":\"cd /repo && tail -n 30 d.gd\"}");
    const trip_res = try checkActionLoop(&agent, "bash", "{\"command\":\"cd /repo && cat e.gd\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, trip_res);
    try std.testing.expectEqual(AgentLoop.LoopReason.readonly_budget, agent.last_loop_reason);
}
