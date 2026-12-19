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
    /// Timestamp of the most recent `act_started`. Remembered here rather than
    /// stored as its own row: the event carries no `attempt`, so inserting on
    /// it would fabricate an attempt-1 row for every retry. A failure that
    /// arrives with no delta can still pick up its real start time from this.
    last_act_started_ms: i64 = 0,
    /// Tracks active act_id and retry attempt ordinal (incremented on each act_started)
    /// so mid-act events without a delta (e.g. tool_completed) record the real attempt.
    current_act_id: usize = 0,
    current_act_attempt: usize = 0,
    /// Own copy of the session identity, captured from the first event that
    /// carries it. It is deliberately NOT borrowed from `journal.session_uid`:
    /// `AgentLoop.deinit` frees the journal *before* tearing the sink down, so
    /// a borrowed pointer would be freed memory by the time `deinit` wants to
    /// write `closed_ms` — which silently updated zero rows.
    session_uid: ?[]u8 = null,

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
        // Close the session row before tearing the writer down: `sessionClosed`
        // is the only writer of `closed_ms`, and without it every session looked
        // permanently open to any "is this run finished?" query (2.A.5).
        if (self.session_uid) |u| {
            self.writer.sessionClosed(u, utils.milliTimestamp());
            self.alloc.free(u);
            self.session_uid = null;
        }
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
        // Capture the identity once, while the event's slices are still valid.
        if (self.session_uid == null) {
            if (event.session_uid) |u| {
                self.session_uid = self.alloc.dupe(u8, u) catch null;
            }
        }
        self.dispatch(event) catch {};
        // Phase 2.2: the same event also lands in `event_log` as a stream row.
        // Called for *every* event, not from inside the switch, because the
        // switch is a row *mapper* (one row per act, per turn, per error) while
        // `detail` renders the event *sequence*; keeping them separate is what
        // stops a new event type from silently vanishing from `detail`.
        self.logEvent(event) catch {};
    }

    /// Mirrors one event into `event_log` (Phase 2.2).
    ///
    /// Cheap by construction: a single-row insert with no transaction and no
    /// joins, and the only derived values are the three fields `detail` needs to
    /// make its thinking profile a query (`response_validity`, `recovery_class`,
    /// `attempt`). Those live on `StateDelta`, so they are null on every event
    /// that has no delta — which is most of them.
    fn logEvent(self: *Sink, event: journal_mod.ActEvent) !void {
        const session_uid = event.session_uid orelse return;
        const delta = event.delta;
        self.writer.eventLogged(.{
            .session_uid = session_uid,
            .ts_ms = event.timestamp,
            .act_id = event.act_id,
            .event_type = @tagName(event.event_type),
            .description = event.description,
            .response_validity = if (delta) |d| d.response_validity else null,
            .recovery_class = if (delta) |d| d.recovery_class else null,
            .attempt = if (delta) |d| d.attempt else null,
        });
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
                self.current_act_id = 0;
                self.current_act_attempt = 0;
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
            .act_started => {
                self.last_act_started_ms = event.timestamp;
                if (event.act_id == self.current_act_id) {
                    self.current_act_attempt += 1;
                } else {
                    self.current_act_id = event.act_id;
                    self.current_act_attempt = 1;
                }
            },
            .act_completed, .act_failed, .act_cancelled => {
                const is_error = event.event_type != .act_completed;
                // The failure shapes belong in `err` *before* the turn check
                // below: `err` does not need a turn index (its column is
                // nullable) while the `act` row does, so recording it after the
                // `orelse return` dropped the error row of every failure that
                // happened outside an open turn — which is exactly what
                // `recordError` does when the journal has no current turn.
                // Measured symptom: a fixture with two provider failures
                // mirrored `err = 1` while its journal held two
                // `error_detail != null` lines, and the `detail` fallback
                // reported a different error count than the store.
                if (is_error) {
                    if (event.error_detail) |d| {
                        self.writer.errRecorded(.{
                            .session_uid = session_uid,
                            .turn_index = event.turn_index,
                            .act_id = event.act_id,
                            .attempt = if (d.attempt > 0) d.attempt else null,
                            .ts_ms = event.timestamp,
                            .event_type = @tagName(event.event_type),
                            .error_name = d.error_name,
                            .http_code = d.http_code,
                            .server_error = d.server_error,
                        });
                    }
                }
                // The `act` row genuinely requires a turn: the primary key is
                // the 4-part `(session_uid, turn_index, act_id, attempt)` and a
                // missing turn cannot be invented without fabricating a
                // collision (decision 12). `last_turn` covers the defensive
                // case where the event was stamped before the journal opened a
                // turn; otherwise the row is skipped and only `err` survives.
                const turn_index = event.turn_index orelse self.last_turn orelse {
                    self.last_act_started_ms = 0;
                    return;
                };
                // `act_completed` always carries a delta; the two failure
                // shapes come from `recordError` and never do. Falling through
                // to `actEndedWithoutDelta` is what keeps failed acts in the
                // store at all (RFC 002 D1) — the previous `orelse return`
                // silently discarded every one of them.
                if (event.delta) |delta| {
                    self.writer.actCompleted(.{
                        .session_uid = session_uid,
                        .turn_index = turn_index,
                        .act_id = event.act_id,
                        .ts_ms = event.timestamp,
                        .delta = delta,
                        .is_error = is_error,
                    });
                } else {
                    self.writer.actEndedWithoutDelta(.{
                        .session_uid = session_uid,
                        .turn_index = turn_index,
                        .act_id = event.act_id,
                        .ts_ms = event.timestamp,
                        .is_error = is_error,
                        .started_ms = self.last_act_started_ms,
                    });
                }
                self.last_act_started_ms = 0;
            },
            .tool_completed => {
                const tool = event.tool orelse return;
                const turn_index = event.turn_index orelse return;
                self.writer.toolCompleted(.{
                    .session_uid = session_uid,
                    .turn_index = turn_index,
                    .act_id = event.act_id,
                    .attempt = self.deltaAttempt(event),
                    .seq = tool.seq,
                    .tool_name = tool.name,
                    .ok = tool.ok,
                    .dur_ms = tool.dur_ms,
                    .ts_ms = event.timestamp,
                });
            },
            // Error-shaped events: recorded immediately as single rows so a
            // crash mid-act preserves them (RFC 002 §3.4).
            //
            // `llm_call_throttled` belongs here and was missing until 2.2: it
            // carries a full `error_detail` (HTTP 429 + the provider's message)
            // and is the one error shape a user sees most often, so the `/stats`
            // provider-error table counted every failure except the rate limits.
            // `recordThrottledJournal` emits it through the same `recordError`
            // funnel as the rest.
            .llm_provider_error,
            .llm_call_throttled,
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
                    .attempt = if (detail) |d| (if (d.attempt > 0) d.attempt else null) else null,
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

    fn deltaAttempt(self: *const Sink, event: journal_mod.ActEvent) usize {
        // `tool_completed` is emitted during an act, so it carries no delta.
        // Fall back to the live retry ordinal observed via `act_started`.
        if (event.delta) |d| return d.attempt;
        if (self.current_act_id == event.act_id and self.current_act_attempt > 0) {
            return self.current_act_attempt;
        }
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

test "sink tracks retry attempt for tool_completed and preserves err attempt" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const db_mod = @import("db.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const path = try std.fs.path.join(alloc, &.{ dir, "metrics.db" });
    defer alloc.free(path);

    var writer = writer_mod.Writer.init(alloc, path) orelse return error.SkipZigTest;
    var sink = Sink{ .writer = &writer, .alloc = alloc, .owns_writer = false };
    defer sink.deinit();

    sink.dispatch(.{ .act_id = 0, .event_type = .session_started, .timestamp = 1000, .description = "start", .session_uid = "8@1000", .session_info = .{ .cwd = "/tmp", .backend = "adaptive", .model = "m", .protocol = "responses", .mode = "repl" } }) catch {};
    sink.dispatch(.{ .act_id = 0, .event_type = .turn_started, .timestamp = 1001, .description = "hi", .session_uid = "8@1000", .turn_index = 0, .prompt_bytes = 2 }) catch {};

    for (0..3) |i| {
        const ts: i64 = @intCast(1010 + i * 100);
        sink.dispatch(.{ .act_id = 1, .event_type = .act_started, .timestamp = ts, .description = "Act started", .session_uid = "8@1000", .turn_index = 0 }) catch {};
        if (i < 2) {
            sink.dispatch(.{
                .act_id = 1,
                .event_type = .llm_response_invalid,
                .timestamp = ts + 50,
                .description = "Invalid LLM response payload",
                .session_uid = "8@1000",
                .turn_index = 0,
                .error_detail = .{ .backend = "adaptive", .model = "m", .error_name = "empty", .http_code = 200, .attempt = i + 1 },
            }) catch {};
        }
    }

    sink.dispatch(.{
        .act_id = 1,
        .event_type = .tool_completed,
        .timestamp = 1300,
        .description = "http_request",
        .session_uid = "8@1000",
        .turn_index = 0,
        .tool = .{ .seq = 0, .name = "http_request", .ok = true, .dur_ms = 25 },
    }) catch {};

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 3), try db.queryInt(alloc, "SELECT attempt FROM tool;"));
    try std.testing.expectEqual(@as(i64, 2), try db.queryInt(alloc, "SELECT max(attempt) FROM err;"));
}
