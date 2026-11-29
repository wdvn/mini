//! core/metrics/sink.zig — mirrors journal events into the metrics store.
//!
//! This is the only place that knows both vocabularies: `journal.ActEvent`
//! (the wire contract, source of truth) and `writer.*` (the row mappers).
//! `journal.zig` deliberately does not import this module, so the dependency
//! runs one way only: journal → callback slot, metrics → journal types.
//!
//! Every mapping is derived from the event alone. Nothing is buffered across
//! events except the open-turn ordinal, which the journal already stamps onto
//! each event (`ActJournal.current_turn_index`), so a dropped event cannot
//! desynchronise later rows.
//!
//! Failure policy (RFC 002 §3.2): a metrics write never propagates. The whole
//! callback body is written so that any error simply returns.

const std = @import("std");
const journal_mod = @import("../journal.zig");
const writer_mod = @import("writer.zig");
const utils = @import("../utils.zig");

pub const Sink = struct {
    writer: *writer_mod.Writer,
    alloc: std.mem.Allocator,
    /// The journal this sink is installed on, so `deinit` can detach itself.
    /// `MirrorSink.ctx` points at this struct, which lives inside `AgentLoop`;
    /// leaving it installed after teardown would hand the journal a dangling
    /// pointer to freed memory.
    journal: ?*journal_mod.ActJournal = null,
    /// True when this Sink allocated `writer` and must free it in `deinit`.
    owns_writer: bool = false,
    /// Turn ordinal of the last `turn_started`, used to attribute events that
    /// arrive before the journal has an open turn (defensive only).
    last_turn: ?usize = null,

    /// Opens `<MINI_HOME>/metrics.db` (default `~/.mini/metrics.db`).
    ///
    /// Returns null when the store cannot be opened, which makes the whole
    /// mirror a no-op. That is the intended degraded mode: a deleted, corrupt
    /// or read-only database must cost history, never an act (RFC 002 §3.2).
    pub fn init(alloc: std.mem.Allocator, io: std.Io) ?Sink {
        _ = io;
        const path = metricsPath(alloc) catch return null;
        defer alloc.free(path);

        const writer = alloc.create(writer_mod.Writer) catch return null;
        writer.* = writer_mod.Writer.init(alloc, path) orelse {
            alloc.destroy(writer);
            return null;
        };
        return Sink{ .writer = writer, .alloc = alloc, .owns_writer = true };
    }

    /// Resolves the database path with the same precedence as every other
    /// store: MINI_HOME first, then HOME/.mini (RFC 002 §3.2).
    fn metricsPath(alloc: std.mem.Allocator) ![]u8 {
        if (utils.getEnvSlice("MINI_HOME")) |mh| {
            if (mh.len > 0) return std.fmt.allocPrint(alloc, "{s}/metrics.db", .{mh});
        }
        const home = utils.getEnvSlice("HOME") orelse ".";
        return std.fmt.allocPrint(alloc, "{s}/.mini/metrics.db", .{home});
    }

    /// Builds the `MirrorSink` handle the journal stores.
    pub fn handle(self: *Sink) journal_mod.ActJournal.MirrorSink {
        return .{ .ctx = self, .on_event = onEvent };
    }

    pub fn deinit(self: *Sink) void {
        // Detach first: the callback context is `self`, which lives inside the
        // AgentLoop being torn down.
        if (self.journal) |j| {
            j.setMirror(null);
            self.journal = null;
        }
        self.writer.deinit();
        if (self.owns_writer) self.alloc.destroy(self.writer);
    }

    fn onEvent(ctx: *anyopaque, _: std.Io, event: journal_mod.ActEvent) void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.dispatch(event) catch {};
    }

    fn dispatch(self: *Sink, event: journal_mod.ActEvent) !void {
        const session_uid = event.session_uid orelse return;

        switch (event.event_type) {
            .session_started => {
                const info = event.session_info orelse return;
                self.writer.sessionStarted(.{
                    .session_uid = session_uid,
                    .pid = event.pid orelse 0,
                    .project_hash = event.project_hash,
                    .cwd = info.cwd,
                    .backend = info.backend,
                    .model = info.model,
                    .protocol = info.protocol,
                    .mode = info.mode,
                    .started_ms = event.timestamp,
                });
            },
            .turn_started => {
                const turn_index = event.turn_index orelse return;
                self.last_turn = turn_index;
                self.writer.turnStarted(.{
                    .session_uid = session_uid,
                    .turn_index = turn_index,
                    // The prompt rides on the event description; this is the
                    // only place turn.user_prompt can come from (RFC 002 G8).
                    .user_prompt = event.description,
                    .prompt_bytes = event.prompt_bytes,
                    .started_ms = event.timestamp,
                });
            },
            .turn_ended => {
                const turn_index = event.turn_index orelse return;
                self.writer.turnEnded(session_uid, turn_index, event.timestamp, event.act_count orelse 0);
            },
            .act_completed, .act_failed, .act_cancelled => {
                const delta = event.delta orelse return;
                const turn_index = event.turn_index orelse return;
                self.writer.actCompleted(.{
                    .session_uid = session_uid,
                    .turn_index = turn_index,
                    .act_id = event.act_id,
                    .ts_ms = event.timestamp,
                    .delta = delta,
                    .is_error = event.event_type == .act_failed,
                });
            },
            .tool_completed => {
                const tool = event.tool orelse return;
                const turn_index = event.turn_index orelse return;
                self.writer.toolCompleted(.{
                    .session_uid = session_uid,
                    .turn_index = turn_index,
                    .act_id = event.act_id,
                    .attempt = deltaAttempt(event),
                    .seq = tool.seq,
                    .tool_name = tool.name,
                    .ok = tool.ok,
                    .dur_ms = tool.dur_ms,
                    .ts_ms = event.timestamp,
                });
            },
            // Error-shaped events: recorded immediately as single rows so a
            // crash mid-act preserves them (RFC 002 §3.4).
            .llm_provider_error,
            .llm_response_invalid,
            .llm_output_malformed,
            .llm_context_overflow,
            .task_failed,
            => {
                const detail = event.error_detail;
                self.writer.errRecorded(.{
                    .session_uid = session_uid,
                    .turn_index = event.turn_index,
                    .act_id = event.act_id,
                    .attempt = null,
                    .ts_ms = event.timestamp,
                    .event_type = @tagName(event.event_type),
                    .error_name = if (detail) |d| d.error_name else null,
                    .http_code = if (detail) |d| d.http_code else null,
                    .server_error = if (detail) |d| d.server_error else null,
                });
            },
            else => {},
        }
    }

    fn deltaAttempt(event: journal_mod.ActEvent) usize {
        // `tool_completed` is emitted during an act, so it carries no delta and
        // therefore no attempt. Attempt 1 is the common case; retries raise
        // `StateDelta.attempt` and are keyed separately on the act rows.
        if (event.delta) |d| return d.attempt;
        return 1;
    }
};

test "sink maps turn_started, act_completed and tool_completed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const db_mod = @import("db.zig");

    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/mini_metrics_sink_test_{d}.db", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    var sink = Sink{ .writer = &w, .alloc = alloc };

    sink.dispatch(.{
        .act_id = 0,
        .event_type = .turn_started,
        .timestamp = 1000,
        .description = "do the thing",
        .session_uid = "7@1000",
        .turn_index = 0,
        .prompt_bytes = 12,
    }) catch {};

    sink.dispatch(.{
        .act_id = 1,
        .event_type = .act_completed,
        .timestamp = 1100,
        .description = "act done",
        .session_uid = "7@1000",
        .turn_index = 0,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .attempt = 1, .gen_ms = 500, .usage = .{
            .input_tokens = 10,
            .output_tokens = 2,
            .cached_tokens = 8,
        } },
    }) catch {};

    sink.dispatch(.{
        .act_id = 1,
        .event_type = .tool_completed,
        .timestamp = 1150,
        .description = "bash",
        .session_uid = "7@1000",
        .turn_index = 0,
        .tool = .{ .seq = 0, .name = "bash", .ok = true, .dur_ms = 33 },
    }) catch {};

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM turn;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM act;"));
    try std.testing.expectEqual(@as(i64, 8), try db.queryInt(alloc, "SELECT cached_tokens FROM usage;"));
    try std.testing.expectEqual(@as(i64, 33), try db.queryInt(alloc, "SELECT dur_ms FROM tool;"));
}
