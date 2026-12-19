//! agent_loop_monitor.zig — Loop monitoring and orbit detection for AgentLoop.
//!
//! Provides stuck turn detection, loop repetition monitoring, and 3D trajectory
//! orbit analysis via procedural graph telemetry.

const std = @import("std");
const json_mod = @import("../json.zig");
const graph_store_mod = @import("../memact/graph_store.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;

pub const CmdCount = struct {
    name_hash: u64,
    args_hash: u64,
    count: usize,
    last_output_hash: u64 = 0,
    has_output_hash: bool = false,
};

pub const LoopGuardNotice = union(enum) {
    repeat: usize,
    readonly_ratio: struct {
        readonly: usize,
        total: usize,
    },
};

/// True when a shell tool call contains a file/repo mutation marker or unsafe redirect.
pub fn isMutatingShellCommand(tool_name: []const u8, input_json: []const u8) bool {
    const is_shell = std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "sh") or
        std.mem.eql(u8, tool_name, "shell") or
        std.mem.eql(u8, tool_name, "terminal");
    if (!is_shell) return false;
    const cmd = json_mod.findString(input_json, "command") orelse
        json_mod.findString(input_json, "cmd") orelse
        json_mod.findString(input_json, "script") orelse return false;
    const full = std.mem.trim(u8, cmd, " \t\r\n");
    if (full.len == 0) return false;
    return hasWriteMarker(full) or hasUnsafeRedirect(full);
}

/// Records one executed tool call for loop-guard tracking (repeat detection +
/// read-only ratio guard). Returns an advisory notice when a guard trips.
pub fn recordLoopGuardToolCall(
    self: *AgentLoop,
    tool_name: []const u8,
    input_json: []const u8,
    repeat_threshold: usize,
    readonly_ratio: f32,
) ?LoopGuardNotice {
    return recordLoopGuardToolCallWithOutput(self, tool_name, input_json, null, repeat_threshold, readonly_ratio);
}

/// Output-aware variant of `recordLoopGuardToolCall`: resets repeat count when
/// identical arguments return a different output hash (e.g. re-rendered images).
// PSEUDOCODE:
// 1. Update total/write/readonly counters for the turn.
// 2. Lookup (name_hash, args_hash) in turn_cmd_counts.
// 3. If found and output_hash differs from last_output_hash, reset count to 1 and update hash.
// 4. Otherwise increment count and update stored output_hash if provided.
// 5. Trigger repeat notice only when count hits a multiple of repeat_threshold.
pub fn recordLoopGuardToolCallWithOutput(
    self: *AgentLoop,
    tool_name: []const u8,
    input_json: []const u8,
    output_hash: ?u64,
    repeat_threshold: usize,
    readonly_ratio: f32,
) ?LoopGuardNotice {
    self.turn_total_tool_calls += 1;
    const is_mut = isMutatingTool(tool_name) or isMutatingShellCommand(tool_name, input_json);
    const is_ro = !is_mut and isExploratoryToolCall(tool_name, input_json);
    if (is_mut) {
        self.turn_write_tool_calls += 1;
    } else if (is_ro) {
        self.turn_readonly_tool_calls += 1;
    }

    const name_hash = std.hash.Wyhash.hash(0, tool_name);
    const args_hash = fuzzyArgsHash(input_json);
    var entry_count: usize = 1;
    var found = false;
    for (self.turn_cmd_counts.items) |*entry| {
        if (entry.name_hash == name_hash and entry.args_hash == args_hash) {
            if (output_hash) |oh| {
                if (entry.has_output_hash and entry.last_output_hash != oh) {
                    entry.count = 1;
                    entry.last_output_hash = oh;
                    entry.has_output_hash = true;
                } else {
                    entry.count += 1;
                    entry.last_output_hash = oh;
                    entry.has_output_hash = true;
                }
            } else {
                entry.count += 1;
            }
            entry_count = entry.count;
            found = true;
            break;
        }
    }
    if (!found) {
        if (self.turn_cmd_counts.items.len >= 128) {
            _ = self.turn_cmd_counts.orderedRemove(0);
        }
        self.turn_cmd_counts.append(self.alloc, .{
            .name_hash = name_hash,
            .args_hash = args_hash,
            .count = 1,
            .last_output_hash = output_hash orelse 0,
            .has_output_hash = output_hash != null,
        }) catch {};
    }

    if (repeat_threshold > 0 and entry_count >= repeat_threshold and (entry_count % repeat_threshold == 0)) {
        return .{ .repeat = entry_count };
    }

    if (readonly_ratio > 0 and self.turn_write_tool_calls == 0 and self.turn_total_tool_calls >= 12) {
        const ratio = @as(f32, @floatFromInt(self.turn_readonly_tool_calls)) /
            @as(f32, @floatFromInt(self.turn_total_tool_calls));
        if (ratio >= readonly_ratio) {
            if (!self.turn_readonly_warned) {
                self.turn_readonly_warned = true;
                return .{ .readonly_ratio = .{
                    .readonly = self.turn_readonly_tool_calls,
                    .total = self.turn_total_tool_calls,
                } };
            }
            if (!self.turn_write_warned and self.turn_total_tool_calls >= 24) {
                self.turn_write_warned = true;
                return .{ .readonly_ratio = .{
                    .readonly = self.turn_readonly_tool_calls,
                    .total = self.turn_total_tool_calls,
                } };
            }
        }
    }
    return null;
}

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

fn unescapeJsonCommandForScan(raw: []const u8, buf: []u8) []const u8 {
    // PSEUDOCODE:
    // 1. Fast path: if no backslash or raw exceeds buf, return raw as-is.
    // 2. Decode common JSON escapes (\", \\, \n, \t, \r) so quote-aware segment
    //    scanning sees real shell quotes instead of JSON-escaped `\"`.
    if (std.mem.indexOfScalar(u8, raw, '\\') == null or raw.len > buf.len) return raw;
    var i: usize = 0;
    var out: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const next = raw[i + 1];
            switch (next) {
                '"' => { buf[out] = '"'; out += 1; i += 1; continue; },
                '\\' => { buf[out] = '\\'; out += 1; i += 1; continue; },
                'n' => { buf[out] = '\n'; out += 1; i += 1; continue; },
                't' => { buf[out] = '\t'; out += 1; i += 1; continue; },
                'r' => { buf[out] = '\r'; out += 1; i += 1; continue; },
                else => {},
            }
        }
        buf[out] = raw[i];
        out += 1;
    }
    return buf[0..out];
}

/// True when the tool call only inspects the workspace (no mutation).
/// Includes read-only shell commands (`bash`/`sh`/`shell`/`terminal`), which are
/// the dominant exploratory action in practice, including `cd <dir> && ...`
/// chains and `VAR=value ` env prefixes.
pub fn isExploratoryToolCall(tool_name: []const u8, input_json: []const u8) bool {
    // PSEUDOCODE:
    // 1. Non-shell read-only tools (file_read, grep, glob, ...) are always exploratory.
    // 2. For shell tools, extract and lightly unescape the command string from JSON.
    // 3. Delegate to isReadOnlyBashCommand() for segment-level read-only analysis.
    if (isReadOnlyTool(tool_name)) return true;

    if (std.mem.eql(u8, tool_name, "http_request")) {
        const method = json_mod.findString(input_json, "method") orelse "GET";
        return std.ascii.eqlIgnoreCase(method, "GET") or std.ascii.eqlIgnoreCase(method, "HEAD");
    }

    const is_shell = std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "sh") or
        std.mem.eql(u8, tool_name, "shell") or
        std.mem.eql(u8, tool_name, "terminal");
    if (!is_shell) return false;

    const raw_cmd = json_mod.findString(input_json, "command") orelse
        json_mod.findString(input_json, "cmd") orelse
        json_mod.findString(input_json, "script") orelse return false;
    var cmd_buf: [4096]u8 = undefined;
    const cmd = unescapeJsonCommandForScan(raw_cmd, &cmd_buf);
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
    "sed -i",   "sed --in-place", "cat <<",       "tee ",   "rm ",     "mv ",
    "cp ",      "mkdir ",         "touch ",       "chmod ", "chown ",  "git add",
    "git commit", "git checkout", "git reset",    "git apply", "git push",
    ".write(",  "write_text(",    "write_bytes(",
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
    "cat",      "sed",      "grep",     "rg",       "head", "tail", "nl",  "awk",  "ls",
    "find",     "wc",       "file",     "stat",     "tree", "pwd",  "which",
    "readlink", "realpath", "du",       "df",       "ps",
    "git status", "git diff", "git log", "git show", "git rev-parse",
};

const readonly_filter_commands = [_][]const u8{
    "head", "tail", "grep", "rg", "sed", "awk", "wc",
    "sort", "uniq", "cut",  "tr", "cat", "nl",  "less", "more",
};

/// Unwrap common read-only shell wrappers (`(...)`, env assignments, loop/branch
/// keywords, and `timeout <duration> <cmd>`) so the inner command is inspected.
fn stripShellWrappers(seg: []const u8) []const u8 {
    // PSEUDOCODE:
    // 1. Trim whitespace and strip matching/unpaired single-level subshell parens.
    // 2. Repeat: strip env assignments, leading loop/branch keywords (do/then/else/if/elif),
    //    and `timeout` options + duration token.
    var s = std.mem.trim(u8, seg, " \t\r\n");
    while (s.len > 0 and s[0] == '(') {
        s = std.mem.trimStart(u8, s[1..], " \t");
    }
    while (s.len > 0 and s[s.len - 1] == ')') {
        s = std.mem.trimEnd(u8, s[0 .. s.len - 1], " \t");
    }
    var iter: usize = 0;
    while (iter < 8) : (iter += 1) {
        const before = s;
        s = stripEnvAssignments(s);
        s = std.mem.trimStart(u8, s, " \t");
        for ([_][]const u8{ "do", "then", "else", "if", "elif" }) |kw| {
            if (startsWithToken(s, kw)) {
                s = std.mem.trimStart(u8, s[kw.len..], " \t");
                break;
            }
        }
        if (startsWithToken(s, "timeout")) {
            var rest = std.mem.trimStart(u8, s["timeout".len..], " \t");
            // Skip timeout flags (-k d, -s sig, --signal=..., -v, etc.)
            while (rest.len > 0 and rest[0] == '-') {
                const sp = std.mem.indexOfAny(u8, rest, " \t") orelse {
                    rest = "";
                    break;
                };
                const flag = rest[0..sp];
                rest = std.mem.trimStart(u8, rest[sp..], " \t");
                if (std.mem.eql(u8, flag, "-k") or std.mem.eql(u8, flag, "--kill-after") or
                    std.mem.eql(u8, flag, "-s") or std.mem.eql(u8, flag, "--signal"))
                {
                    const sp2 = std.mem.indexOfAny(u8, rest, " \t") orelse {
                        rest = "";
                        break;
                    };
                    rest = std.mem.trimStart(u8, rest[sp2..], " \t");
                }
            }
            // Skip duration token (e.g. 10, 5s, 2m)
            if (std.mem.indexOfAny(u8, rest, " \t")) |dur_end| {
                s = std.mem.trimStart(u8, rest[dur_end..], " \t");
            }
        }
        if (s.len == before.len and s.ptr == before.ptr) break;
    }
    return std.mem.trim(u8, s, " \t\r\n");
}

fn isStructuralOrNoopSegment(seg: []const u8) bool {
    if (isNavigationSegment(seg)) return true;
    if (startsWithToken(seg, "for") and std.mem.indexOf(u8, seg, " in ") != null) return true;
    if (std.mem.eql(u8, seg, "done") or std.mem.eql(u8, seg, "fi")) return true;
    for ([_][]const u8{ "echo", "printf", "[", "test", "true", "false" }) |kw| {
        if (startsWithToken(seg, kw)) return true;
    }
    return false;
}

fn isReadOnlyCurlStage(seg: []const u8) bool {
    if (!startsWithToken(seg, "curl")) return false;
    const write_flags = [_][]const u8{
        "-X POST",        "-X PUT",         "-X DELETE",      "-X PATCH",
        "--request POST", "--request PUT",  "--request DELETE", "--request PATCH",
        " -d ",           " --data",        " -F ",           " --form",
        " -T ",           " --upload-file", " -o ",           " -O",
        " --output",
    };
    for (write_flags) |flag| {
        if (std.mem.indexOf(u8, seg, flag) != null) return false;
    }
    return true;
}

fn isHelpOrVersionStage(seg: []const u8) bool {
    const flag_idx = std.mem.indexOf(u8, seg, " --help") orelse
        std.mem.indexOf(u8, seg, " --version") orelse return false;
    var prefix = std.mem.trim(u8, seg[0..flag_idx], " \t");
    if (prefix.len == 0) return false;
    // Allow at most 2 tokens before --help/--version (e.g. `mini --help` or `git diff --help`).
    var tokens: usize = 0;
    while (prefix.len > 0) {
        tokens += 1;
        if (tokens > 2) return false;
        const sp = std.mem.indexOfAny(u8, prefix, " \t") orelse break;
        prefix = std.mem.trimStart(u8, prefix[sp..], " \t");
    }
    return true;
}

fn isReadOnlyCommandStage(seg: []const u8) bool {
    for (readonly_commands) |c| {
        if (startsWithToken(seg, c)) return true;
    }
    return isReadOnlyCurlStage(seg) or isHelpOrVersionStage(seg);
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
    const s = stripShellWrappers(seg);
    if (s.len == 0) return false;
    if (isStructuralOrNoopSegment(s)) return false;
    const pipe_end = scanSegmentEnd(s, 0, true);
    const first = std.mem.trim(u8, s[0..pipe_end], " \t\r\n");
    return isReadOnlyCommandStage(first);
}

/// True when a logical segment is navigation/loop/echo structure or a read-only
/// command whose downstream pipe stages are all read-only filters.
fn segmentIsExploratory(seg: []const u8) bool {
    const s = stripShellWrappers(seg);
    if (s.len == 0) return true;
    const has_pipe = scanSegmentEnd(s, 0, true) < s.len;
    if (!has_pipe and isStructuralOrNoopSegment(s)) return true;

    var pos: usize = 0;
    var stage_idx: usize = 0;
    while (pos < s.len) {
        const end = scanSegmentEnd(s, pos, true);
        const stage = stripShellWrappers(s[pos..end]);
        if (stage.len == 0) return false;
        const ok = if (stage_idx == 0)
            (isReadOnlyCommandStage(stage) or isStructuralOrNoopSegment(stage))
        else
            isReadOnlyFilterStage(stage);
        if (!ok) return false;
        if (end >= s.len) break;
        pos = end + 1;
        stage_idx += 1;
    }
    return stage_idx > 0 or s.len > 0;
}

/// Records tool invocation into turn records and trajectory history.
fn recordToolCallHistory(self: *AgentLoop, tool_name: []const u8, input_json: []const u8, args_hash: u64) !void {
    // PSEUDOCODE:
    // 1. Append to turn records (cap 16) and trajectory (cap 32)
    _ = input_json;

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
    self.turn_cmd_counts.clearRetainingCapacity();
}

pub fn deinitTurnToolRecords(self: *AgentLoop) void {
    self.clearTurnToolRecords();
    self.turn_tool_records.deinit(self.alloc);
    self.turn_tool_trajectory.deinit(self.alloc);
    self.turn_cmd_counts.deinit(self.alloc);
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

test "loop_monitor: isExploratoryToolCall classifies http_request GET/HEAD as exploratory" {
    try std.testing.expect(isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\"}"));
    try std.testing.expect(isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\",\"method\":\"GET\"}"));
    try std.testing.expect(isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\",\"method\":\"head\"}"));
    try std.testing.expect(!isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\",\"method\":\"POST\"}"));
    try std.testing.expect(!isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\",\"method\":\"PUT\"}"));
    try std.testing.expect(!isExploratoryToolCall("http_request", "{\"url\":\"https://example.com\",\"method\":\"DELETE\"}"));
}

test "loop_monitor: isExploratoryToolCall handles loops, subshells, curl, timeout, and rejects writes" {
    // Real PID 37470 read-only patterns
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"for f in a b; do [ -f \\\"$f\\\" ] && echo \\\"=== $f ===\\\" && head -c 500 \\\"$f\\\"; done\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"curl -sL --max-time 20 \\\"https://api.github.com/repos/a/b/contents\\\"\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"cd /repo && (head -60 README.md 2>/dev/null || echo no-readme)\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"cd /repo && ls | head -30; echo \\\"---\\\"; timeout 10 mini --help 2>&1 | head -60\"}"));
    try std.testing.expect(isExploratoryToolCall("bash", "{\"command\":\"ps aux | grep mini\"}"));

    // Negative cases: mutating or non-exploratory commands must stay false
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"curl -sL -o out.txt https://example.com\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"curl -X POST -d '{}' https://example.com\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"timeout 10 zig build test\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"for f in a b; do rm \\\"$f\\\"; done\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"echo hi | tee out.txt\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"echo hi > f.txt\"}"));
    try std.testing.expect(!isExploratoryToolCall("bash", "{\"command\":\"echo hello\"}"));
}

test "loop_monitor: recordLoopGuardToolCallWithOutput resets count when output changes and detects python writes" {
    const alloc = std.testing.allocator;
    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.turn_cmd_counts = .empty;
    agent.turn_readonly_tool_calls = 0;
    agent.turn_write_tool_calls = 0;
    agent.turn_total_tool_calls = 0;
    agent.turn_readonly_warned = false;
    agent.turn_write_warned = false;
    defer agent.turn_cmd_counts.deinit(alloc);

    const args = "{\"path\":\"/tmp/render.png\"}";
    // 3 identical reads returning DIFFERENT output hashes -> must NOT trigger repeat guard.
    try std.testing.expect(recordLoopGuardToolCallWithOutput(&agent, "file_read", args, 101, 3, 0.9) == null);
    try std.testing.expect(recordLoopGuardToolCallWithOutput(&agent, "file_read", args, 202, 3, 0.9) == null);
    try std.testing.expect(recordLoopGuardToolCallWithOutput(&agent, "file_read", args, 303, 3, 0.9) == null);

    // 2 more identical reads with the SAME hash (303) -> count reaches 3 -> MUST trigger repeat guard.
    try std.testing.expect(recordLoopGuardToolCallWithOutput(&agent, "file_read", args, 303, 3, 0.9) == null);
    const hit = recordLoopGuardToolCallWithOutput(&agent, "file_read", args, 303, 3, 0.9).?;
    try std.testing.expectEqual(@as(usize, 3), hit.repeat);

    // Python heredoc / file write markers must classify as mutating shell commands.
    try std.testing.expect(isMutatingShellCommand("bash", "{\"command\":\"python3 - <<'EOF'\\nopen('a.py','w').write('x')\\nEOF\"}"));
    try std.testing.expect(isMutatingShellCommand("bash", "{\"command\":\"python3 -c \\\"Path('a.txt').write_text('hi')\\\"\"}"));
    try std.testing.expect(isMutatingShellCommand("bash", "{\"command\":\"python3 -c \\\"Path('a.bin').write_bytes(b'x')\\\"\"}"));
}
