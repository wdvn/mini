//! core/metrics/writer.zig — domain events → SQLite rows (RFC 002 §3.4).
//!
//! Phase 1 is a **shadow write**: the JSONL journal stays the source of truth
//! and every row here is recomputable from it. Two consequences drive the
//! design:
//!
//!   - **Never abort an act.** All public methods are infallible; errors drop
//!     the row. A read-only, corrupt, or locked `metrics.db` degrades the
//!     metrics, never the agent.
//!   - **One transaction per act.** `act` + `usage` land together, so a crash
//!     cannot leave a usage row pointing at a missing act.
//!
//! Prepared statements are cached per database rather than prepared per call:
//! the journal already fsyncs once per event, and a second prepare per write
//! would stack avoidable work on the hot path.

const std = @import("std");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");
const journal_mod = @import("../journal.zig");
const utils = @import("../utils.zig");

pub const Writer = struct {
    alloc: std.mem.Allocator,
    db: db_mod.Db,
    /// Cached statements, prepared on first use (see `stmt()`).
    st_session: ?db_mod.Stmt = null,
    st_turn: ?db_mod.Stmt = null,
    st_turn_end: ?db_mod.Stmt = null,
    st_act: ?db_mod.Stmt = null,
    st_act_ended: ?db_mod.Stmt = null,
    st_usage: ?db_mod.Stmt = null,
    st_tool: ?db_mod.Stmt = null,
    st_err: ?db_mod.Stmt = null,
    st_snapshot: ?db_mod.Stmt = null,
    st_plan: ?db_mod.Stmt = null,
    st_event: ?db_mod.Stmt = null,

    /// Opens (and migrates) the metrics database.
    /// Returns null when the path cannot be opened — a missing metrics store is
    /// a degraded mode, not a fatal one.
    pub fn init(alloc: std.mem.Allocator, path: []const u8) ?Writer {
        const db = schema.openAndMigrate(path, alloc) catch return null;
        return Writer{ .alloc = alloc, .db = db };
    }

    pub fn deinit(self: *Writer) void {
        inline for (.{
            &self.st_session, &self.st_turn,    &self.st_turn_end,
            &self.st_act,     &self.st_act_ended, &self.st_usage,
            &self.st_tool,    &self.st_err,     &self.st_snapshot,
            &self.st_plan,    &self.st_event,
        }) |slot| {
            if (slot.*) |s| self.db.finalize(s);
            slot.* = null;
        }
        self.db.close();
    }

    /// Lazily prepares `sql` into `slot`. Returns null if preparation fails,
    /// which the caller turns into "drop the row".
    fn stmt(self: *Writer, slot: *?db_mod.Stmt, sql: []const u8) ?db_mod.Stmt {
        if (slot.*) |s| {
            s.reset();
            return s;
        }
        const s = self.db.prepare(sql, self.alloc) catch return null;
        slot.* = s;
        return s;
    }

    /// Records a session row. Called once per process from `sessionStarted`.
    pub fn sessionStarted(self: *Writer, rec: SessionRecord) void {
        const s = self.stmt(&self.st_session,
            "INSERT OR REPLACE INTO session " ++
            "(session_uid, pid, project_hash, cwd, backend, model, protocol, mode, started_ms) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, @intCast(rec.pid)) catch return;
        s.bindIntOpt(3, if (rec.project_hash) |h| @as(i64, @bitCast(h)) else null) catch return;
        s.bindTextOpt(4, rec.cwd) catch return;
        s.bindTextOpt(5, rec.backend) catch return;
        s.bindTextOpt(6, rec.model) catch return;
        s.bindTextOpt(7, rec.protocol) catch return;
        s.bindTextOpt(8, rec.mode) catch return;
        s.bindInt(9, rec.started_ms) catch return;
        s.stepDone() catch {};

        // Retention runs here, once per process launch. The session count is the
        // one quantity that can push this table past its cap, and it grows by
        // exactly one here. It cannot be tracked with a per-writer counter: every
        // process opens its own `Writer`, so a counter would never reach 100 and
        // the prune would be dead code. Nor does it belong on the event path —
        // re-running this grouped scan for each of a session's ~300 events would
        // answer the same question 300 times. One grouped scan over at most
        // `event_log_retention_sessions` sessions per launch is cheap, and is the
        // same shape as the task-GC lesson in `core/task/retention.zig`, where
        // doing the work per event instead of once was a two-minute stall.
        self.pruneEventLog(schema.event_log_retention_sessions);
    }

    /// Closes the session row so "still running" is queryable.
    pub fn sessionClosed(self: *Writer, session_uid: []const u8, closed_ms: i64) void {
        const s = self.db.prepare("UPDATE session SET closed_ms = ? WHERE session_uid = ?;", self.alloc) catch return;
        defer self.db.finalize(s);
        s.bindInt(1, closed_ms) catch return;
        s.bindText(2, session_uid) catch return;
        s.stepDone() catch {};
    }

    /// Records a turn, including the full user prompt (decision 8).
    pub fn turnStarted(self: *Writer, rec: TurnRecord) void {
        const s = self.stmt(&self.st_turn,
            "INSERT OR REPLACE INTO turn " ++
            "(session_uid, turn_index, user_prompt, prompt_bytes, started_ms) " ++
            "VALUES (?, ?, ?, ?, ?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, @intCast(rec.turn_index)) catch return;
        s.bindTextOpt(3, rec.user_prompt) catch return;
        s.bindIntOpt(4, if (rec.prompt_bytes) |b| @as(i64, @intCast(b)) else null) catch return;
        s.bindInt(5, rec.started_ms) catch return;
        s.stepDone() catch {};
    }

    pub fn turnEnded(self: *Writer, session_uid: []const u8, turn_index: usize, ended_ms: i64, act_count: usize) void {
        const s = self.stmt(&self.st_turn_end,
            "UPDATE turn SET ended_ms = ?, act_count = ? WHERE session_uid = ? AND turn_index = ?;") orelse return;
        s.bindInt(1, ended_ms) catch return;
        s.bindInt(2, @intCast(act_count)) catch return;
        s.bindText(3, session_uid) catch return;
        s.bindInt(4, @intCast(turn_index)) catch return;
        s.stepDone() catch {};
    }

    /// Records an act that ended **without** a `StateDelta`.
    ///
    /// `act_failed` / `act_cancelled` arrive through `ActJournal.recordError`,
    /// which emits no delta, so `actCompleted` cannot serve them — before this
    /// method existed, every failed act was dropped from both `act` and `err`
    /// and an error-rate query returned 0 % over 12 real failures (RFC 002 D1).
    ///
    /// The row is deliberately sparse: the delta is where `stop_reason`,
    /// `attempt`, timings and `usage` live, so those stay NULL rather than being
    /// invented. The act identity, its timestamp and `is_error` are all the
    /// event itself can support.
    pub fn actEndedWithoutDelta(self: *Writer, rec: ActEndRecord) void {
        // PSEUDOCODE:
        //   1. Insert-or-ignore so a later `act_completed` for the same key
        //      (a retry that succeeded) still owns the row and its richer data.
        //   2. Bind only what the event carries; leave delta-derived columns NULL.
        const s = self.stmt(&self.st_act_ended,
            "INSERT OR IGNORE INTO act (session_uid, turn_index, act_id, attempt, ts_ms, is_error, started_ms) " ++
            "VALUES (?,?,?,?,?,?,?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, @intCast(rec.turn_index)) catch return;
        s.bindInt(3, @intCast(rec.act_id)) catch return;
        s.bindInt(4, @intCast(rec.attempt)) catch return;
        s.bindInt(5, rec.ts_ms) catch return;
        s.bindInt(6, if (rec.is_error) 1 else 0) catch return;
        s.bindIntOpt(7, if (rec.started_ms > 0) rec.started_ms else null) catch return;
        s.stepDone() catch {};
    }

    /// Records one completed act: `act` + `usage` in a single transaction.
    ///
    /// PSEUDOCODE:
    ///   1. BEGIN IMMEDIATE (one writer at a time, retry-free: we just drop on
    ///      failure rather than stalling a turn).
    ///   2. Upsert `act`.
    ///   3. If the delta carried usage, upsert `usage`.
    ///   4. COMMIT; on any error ROLLBACK and drop the row.
    pub fn actCompleted(self: *Writer, rec: ActRecord) void {
        const usage = rec.delta.usage;

        self.db.begin() catch return;
        var ok = false;
        defer if (!ok) self.db.rollbackQuiet();

        {
            const s = self.stmt(&self.st_act,
                "INSERT OR REPLACE INTO act (session_uid, turn_index, act_id, attempt, ts_ms, " ++
                "stop_reason, generation_stop, response_validity, agent_decision, recovery_class, " ++
                "gen_ms, exec_ms, ctx_tokens, is_error, started_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);") orelse return;
            s.bindText(1, rec.session_uid) catch return;
            s.bindInt(2, @intCast(rec.turn_index)) catch return;
            s.bindInt(3, @intCast(rec.act_id)) catch return;
            s.bindInt(4, @intCast(rec.delta.attempt)) catch return;
            s.bindInt(5, rec.ts_ms) catch return;
            s.bindTextOpt(6, rec.delta.stop_reason) catch return;
            s.bindTextOpt(7, rec.delta.generation_stop) catch return;
            s.bindTextOpt(8, rec.delta.response_validity) catch return;
            s.bindTextOpt(9, rec.delta.agent_decision) catch return;
            s.bindTextOpt(10, rec.delta.recovery_class) catch return;
            s.bindIntOpt(11, if (rec.delta.gen_ms > 0) @as(i64, @intCast(rec.delta.gen_ms)) else null) catch return;
            s.bindIntOpt(12, if (rec.delta.exec_ms > 0) @as(i64, @intCast(rec.delta.exec_ms)) else null) catch return;
            s.bindIntOpt(13, if (rec.delta.context_tokens) |t| @as(i64, @intCast(t)) else null) catch return;
            s.bindInt(14, if (rec.is_error) 1 else 0) catch return;
            // Null when unknown, so a missing start time is distinguishable from
            // "started at epoch" rather than silently reading as 1970.
            s.bindIntOpt(15, if (rec.delta.started_ms > 0) rec.delta.started_ms else null) catch return;
            s.stepDone() catch return;
        }

        if (usage) |u| {
            const s = self.stmt(&self.st_usage,
                "INSERT OR REPLACE INTO usage (session_uid, turn_index, act_id, attempt, " ++
                "in_tokens, out_tokens, cached_tokens, reasoning_tokens, total_tokens) " ++
                "VALUES (?,?,?,?,?,?,?,?,?);") orelse return;
            s.bindText(1, rec.session_uid) catch return;
            s.bindInt(2, @intCast(rec.turn_index)) catch return;
            s.bindInt(3, @intCast(rec.act_id)) catch return;
            s.bindInt(4, @intCast(rec.delta.attempt)) catch return;
            s.bindInt(5, @intCast(u.input_tokens)) catch return;
            s.bindInt(6, @intCast(u.output_tokens)) catch return;
            s.bindInt(7, @intCast(u.cached_tokens)) catch return;
            s.bindInt(8, @intCast(u.reasoning_tokens)) catch return;
            // Decision 9: store the wire total verbatim, synthesising only when
            // the provider sends 0. Recomputing unconditionally would erase
            // real provider divergence (e.g. cached tokens double-counted, or a
            // Responses total that includes reasoning the prompt+completion
            // fields do not sum to).
            const total: u64 = if (u.total_tokens > 0)
                u.total_tokens
            else
                u.input_tokens + u.output_tokens;
            s.bindInt(9, @intCast(total)) catch return;
            s.stepDone() catch return;
        }

        // Decision 16 closed: `file_snapshot` now has a row source. Snapshots
        // ride the same transaction as the act so a snapshot can never outlive
        // the act row it belongs to.
        for (rec.delta.file_snapshots, 0..) |snap, i| {
            const s = self.stmt(&self.st_snapshot,
                "INSERT OR REPLACE INTO file_snapshot " ++
                "(session_uid, turn_index, act_id, attempt, path, previous_hash, seq, ts_ms) " ++
                "VALUES (?,?,?,?,?,?,?,?);") orelse break;
            s.bindText(1, rec.session_uid) catch break;
            s.bindInt(2, @intCast(rec.turn_index)) catch break;
            s.bindInt(3, @intCast(rec.act_id)) catch break;
            s.bindInt(4, @intCast(rec.delta.attempt)) catch break;
            s.bindText(5, snap.path) catch break;
            s.bindTextOpt(6, snap.previous_content_hash) catch break;
            s.bindInt(7, @intCast(i)) catch break;
            s.bindInt(8, rec.ts_ms) catch break;
            s.stepDone() catch break;
        }

        self.db.commit() catch return;
        ok = true;
    }

    /// Records a plan-methodology event (RFC 002 2.A.6).
    ///
    /// Three event types share this table and are distinguished by
    /// `event_type`; without it the counts `session_diagnostics` renders
    /// (phase_changed / step_verified / review_outcome) collapsed into one
    /// anonymous tally. `reason` carries the event description, which is where
    /// the human-readable transition text lives.
    pub fn planEvent(self: *Writer, rec: PlanEventRecord) void {
        const s = self.stmt(&self.st_plan,
            "INSERT INTO plan_event (session_uid, ts_ms, phase, steps, reason, event_type) " ++
            "VALUES (?,?,?,?,?,?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, rec.ts_ms) catch return;
        s.bindTextOpt(3, rec.phase) catch return;
        s.bindIntOpt(4, if (rec.steps) |n| @as(i64, @intCast(n)) else null) catch return;
        s.bindTextOpt(5, rec.reason) catch return;
        s.bindText(6, rec.event_type) catch return;
        s.stepDone() catch {};
    }

    /// Records one tool invocation.
    pub fn toolCompleted(self: *Writer, rec: ToolRecord) void {
        const s = self.stmt(&self.st_tool,
            "INSERT OR REPLACE INTO tool " ++
            "(session_uid, turn_index, act_id, attempt, seq, tool_name, ok, dur_ms, ts_ms) " ++
            "VALUES (?,?,?,?,?,?,?,?,?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, @intCast(rec.turn_index)) catch return;
        s.bindInt(3, @intCast(rec.act_id)) catch return;
        s.bindInt(4, @intCast(rec.attempt)) catch return;
        s.bindInt(5, @intCast(rec.seq)) catch return;
        s.bindText(6, rec.tool_name) catch return;
        s.bindInt(7, if (rec.ok) 1 else 0) catch return;
        s.bindInt(8, @intCast(rec.dur_ms)) catch return;
        s.bindInt(9, rec.ts_ms) catch return;
        s.stepDone() catch {};
    }

    /// Records an error row immediately (single-row insert, no transaction) so
    /// a crash mid-act still preserves it.
    pub fn errRecorded(self: *Writer, rec: ErrRecord) void {
        const s = self.stmt(&self.st_err,
            "INSERT INTO err (session_uid, turn_index, act_id, attempt, ts_ms, event_type, " ++
            "error_name, http_code, server_error) VALUES (?,?,?,?,?,?,?,?,?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindIntOpt(2, if (rec.turn_index) |t| @as(i64, @intCast(t)) else null) catch return;
        s.bindIntOpt(3, if (rec.act_id) |a| @as(i64, @intCast(a)) else null) catch return;
        s.bindIntOpt(4, if (rec.attempt) |a| @as(i64, @intCast(a)) else null) catch return;
        s.bindInt(5, rec.ts_ms) catch return;
        s.bindText(6, rec.event_type) catch return;
        s.bindTextOpt(7, rec.error_name) catch return;
        s.bindIntOpt(8, if (rec.http_code) |h| @as(i64, @intCast(h)) else null) catch return;
        s.bindTextOpt(9, rec.server_error) catch return;
        s.stepDone() catch {};
    }

    /// Appends one row to `event_log` (Phase 2.2).
    ///
    /// This is the stream mirror: it exists so `list`/`detail` can answer "what
    /// happened, in what order" from SQL instead of re-reading the journal. It
    /// is the only writer called for *every* event, so it must stay the cheapest
    /// one — a single-row insert with no transaction, like `errRecorded`.
    ///
    /// Retention. `event_log` is the one table whose row count is proportional to
    /// acts × ~4 rather than acts, so it is the one table that would grow without
    /// bound. The cap is a **session count**
    /// (`schema.event_log_retention_sessions`), enforced once per launch in
    /// `sessionStarted` — see the note there. A prune failure is dropped like
    /// every other metrics failure.
    pub fn eventLogged(self: *Writer, rec: EventRecord) void {
        const s = self.stmt(&self.st_event,
            "INSERT INTO event_log (session_uid, ts_ms, act_id, event_type, description, " ++
            "response_validity, recovery_class, attempt) VALUES (?,?,?,?,?,?,?,?);") orelse return;
        s.bindText(1, rec.session_uid) catch return;
        s.bindInt(2, rec.ts_ms) catch return;
        s.bindIntOpt(3, if (rec.act_id) |a| @as(i64, @intCast(a)) else null) catch return;
        s.bindText(4, rec.event_type) catch return;
        s.bindTextOpt(5, rec.description) catch return;
        s.bindTextOpt(6, rec.response_validity) catch return;
        s.bindTextOpt(7, rec.recovery_class) catch return;
        s.bindIntOpt(8, if (rec.attempt) |a| @as(i64, @intCast(a)) else null) catch return;
        s.stepDone() catch return;

    }

    /// Drops whole sessions from `event_log` until the remainder fits `keep`.
    ///
    /// Trimming is **session-granular, never row-granular** (decision 21). A
    /// rowid cut slices through whichever session straddles the boundary, so
    /// `detail` then renders a report whose first N events silently vanish —
    /// indistinguishable, in the output, from a session that simply started
    /// later. That was tolerable while the journal was authoritative and could
    /// contradict it; under decision 21 nothing else holds the same events, so a
    /// silently partial read has no counter-check at all. The invariant this
    /// guarantees instead is: **a session is either fully present or fully
    /// absent**, and absence is reported as absence (`sessions.loadSession`
    /// returns null, which makes the caller fall back to the journal).
    ///
    /// The cap counts **sessions**: the `keep` most recent are retained and every
    /// older session is evicted whole. Rows was the wrong unit — proportional to
    /// event verbosity, so one chatty session could evict a dozen quiet ones — and
    /// days was worse, because a day cutoff and this table could then delete
    /// overlapping history twice over. Counting sessions gives one window that the
    /// journal (one file per session) shares, so the two stores always agree about
    /// which history exists.
    ///
    /// Two deliberate properties, both preferring a large table over a wrong
    /// report:
    ///   - the **newest** session is never evicted, however large it is, because
    ///     it is the one a `detail` call actually targets — so a single session
    ///     larger than the whole window stays, and the table stays over-cap;
    ///   - eviction is whole-session, so a session that survives is never partial.
    ///
    /// Ordering is by the session's newest `rowid`, i.e. insertion order, the
    /// same order `detail` reads a tail in.
    ///
    /// `keep` is a parameter rather than the constant so the retention rule is
    /// testable without writing a hundred sessions.
    pub fn pruneEventLog(self: *Writer, keep: usize) void {
        // PSEUDOCODE:
        //   1. Rank sessions by newest rowid, newest first (one group-by scan).
        //   2. Delete every session ranked beyond `keep`.
        //   3. Ranks start at 1, so `keep = 0` would select the newest session
        //      too. Clamp to 1: the newest is what `detail` targets and the one
        //      row of history the table must never be empty of.
        // Never 0: `rn > 0` matches every session, including the newest.
        const window = if (keep == 0) 1 else keep;
        var buf: [512]u8 = undefined;
        const sql = std.fmt.bufPrint(&buf,
            "DELETE FROM event_log WHERE session_uid IN (" ++
            "  SELECT session_uid FROM (" ++
            "    SELECT session_uid, " ++
            "           ROW_NUMBER() OVER (ORDER BY max(rowid) DESC) AS rn " ++
            "    FROM event_log GROUP BY session_uid" ++
            "  ) WHERE rn > {d}" ++
            ");", .{window}) catch return;
        const s = self.db.prepare(sql, self.alloc) catch return;
        defer self.db.finalize(s);
        s.stepDone() catch {};
    }
};

pub const SessionRecord = struct {
    session_uid: []const u8,
    pid: u32,
    project_hash: ?u64,
    cwd: ?[]const u8,
    backend: ?[]const u8,
    model: ?[]const u8,
    protocol: ?[]const u8,
    mode: ?[]const u8,
    started_ms: i64,
};

pub const TurnRecord = struct {
    session_uid: []const u8,
    turn_index: usize,
    user_prompt: ?[]const u8,
    prompt_bytes: ?usize,
    started_ms: i64,
};

/// An act that ended without a `StateDelta` (see `actEndedWithoutDelta`).
pub const ActEndRecord = struct {
    session_uid: []const u8,
    turn_index: usize,
    act_id: usize,
    /// 1 unless a retry is known; the event carries no `StateDelta.attempt`.
    attempt: usize = 1,
    ts_ms: i64,
    is_error: bool,
    /// `act_started` timestamp, when the sink still remembers it (0 = unknown).
    started_ms: i64 = 0,
};

pub const ActRecord = struct {
    session_uid: []const u8,
    turn_index: usize,
    act_id: usize,
    ts_ms: i64,
    delta: journal_mod.StateDelta,
    is_error: bool = false,
};

pub const ToolRecord = struct {
    session_uid: []const u8,
    turn_index: usize,
    act_id: usize,
    attempt: usize,
    seq: usize,
    tool_name: []const u8,
    ok: bool,
    dur_ms: u64,
    ts_ms: i64,
};

pub const PlanEventRecord = struct {
    session_uid: []const u8,
    ts_ms: i64,
    /// Target lifecycle phase, when the event names one.
    phase: ?[]const u8,
    /// Step count of the plan at the time of the event, when known.
    steps: ?usize,
    /// Event description (`plan_phase_changed` carries "approved -> executing").
    reason: ?[]const u8,
    /// `plan_phase_changed` | `plan_step_verified` | `plan_review_outcome`.
    event_type: []const u8,
};

pub const ErrRecord = struct {
    session_uid: []const u8,
    turn_index: ?usize,
    act_id: ?usize,
    attempt: ?usize,
    ts_ms: i64,
    event_type: []const u8,
    error_name: ?[]const u8,
    http_code: ?u32,
    server_error: ?[]const u8,
};

/// One row of `event_log` (Phase 2.2). Everything the journal's own JSON carries
/// that `detail` renders into a line or a counter, and nothing else: the raw
/// `error_detail` object stays in `err`, which is where `err`-shaped queries go.
pub const EventRecord = struct {
    session_uid: []const u8,
    ts_ms: i64,
    /// Null for the event types that carry no act (`task_*`, `turn_*`,
    /// `skill_loaded`, `post_compact_reinject`).
    act_id: ?usize,
    event_type: []const u8,
    /// The event's `description`, which is the human-readable line `detail`
    /// prints — including the plan transitions and the tool name.
    description: ?[]const u8,
    /// From `delta`, when the event carries one. Kept as explicit columns so
    /// the thinking profile is a `GROUP BY` rather than a substring match on
    /// `description`.
    response_validity: ?[]const u8 = null,
    recovery_class: ?[]const u8 = null,
    attempt: ?usize = null,
};
