//! journal.zig — Act Journal
//! Durable Write-Ahead Log (WAL) for Event-Driven Act Architecture.
//!
//! Retention: each process generates 1 `journal_<pid>.jsonl` file in the
//! sessions directory, so one file is one session. `init` prunes the directory
//! down to the `max_journal_sessions` **most recent sessions** (default 100,
//! override via `MINI_JOURNAL_KEEP`).
//!
//! The unit is sessions, not days (RFC 002 decision 22). A day cutoff deletes a
//! burst of short sessions while keeping a single idle one, and it cannot be
//! reconciled with the store's own cap without both rules deleting overlapping
//! history twice over. One session count is a window the journal and `event_log`
//! can share, so the two stores always agree about which history exists.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
const json_mod = @import("json.zig");

// Zig 0.16: std.posix.getenv removed — extern libc getenv (build links libc),
// matching pattern in agent.zig / artifacts.zig.
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

pub const ActEventType = enum {
    act_started,
    act_completed,
    act_failed,
    /// Act ended without a result: cancelled by the user (Ctrl+C) or killed by
    /// an aborted act. Distinct from `act_failed` (an *error* was classified) and
    /// from `act_completed` (the act produced a result).
    ///
    /// Without this, every interrupted act left its `act_started` with no
    /// partner, and `session_diagnostics.evaluateAliveState()` reported
    /// `executing_act` for sessions that were already dead (#30).
    act_cancelled,
    llm_generation_ended,
    llm_response_invalid,
    agent_decision,
    llm_call_throttled,
    llm_provider_error,
    llm_output_malformed,
    llm_context_overflow,
    rollback_requested,
    rollback_completed,
    task_completed,
    task_stalled,
    task_failed,
    task_interrupted,
    /// MemAct compaction completed (observable & reversible via Act model).
    memact_compacted,
    /// Progress Checkpoint & Recap created upon orbit/loop detection or act limit.
    checkpoint_created,
    /// Plan lifecycle phase transition (proposed → approved → executing → complete/rejected).
    plan_phase_changed,
    /// Step verification check outcome (passed/failed/timed_out/error).
    plan_step_verified,
    /// A final answer was rejected because the structured plan still had
    /// committed-but-unfinished steps (or the reinjection budget ran out).
    /// Carries `plan_id`, `steps=done/total` and the machine-readable reason.
    plan_final_answer_blocked,
    /// Two-stage review gate verdict (Critical/Important/Minor) on a
    /// subagent-executed plan step.
    plan_review_outcome,
    plan_verification_result,
    plan_commit_outcome,
    /// End-turn Looper decision (allow_final / reinject / none_ready / stall /
    /// park_awaiting_approval). Carries the routed step and done/total counts
    /// so the end-turn loop is auditable from the journal alone.
    plan_looper_decision,
    /// A skill was read into the conversation (tracked for post-compaction reinjection).
    skill_loaded,
    /// Plan/skill/task context re-injected after MemAct compaction.
    post_compact_reinject,
    /// Layer 1 proactive clearing rewrote old tool-result contents. Carries the
    /// freed token count in the description so `/context` can report it without
    /// a separate counter column.
    context_cleared,
    /// Layer 2 micro-compact shrank one or more oversized tool results.
    context_micro_compacted,
    /// Layer 3 compaction replaced the pre-boundary region with a summary.
    /// Carries before/after input tokens plus the summary size so §11 metrics
    /// can be computed from the journal alone.
    context_compacted,
    /// Layer 4 memory policy accepted a `memory_write` (add or dedup-update).
    memory_written,
    /// Act generation latency exceeded slow turn threshold.
    act_generation_slow,
    /// A conversational turn opened: carries the user prompt and its turn index.
    /// Turns were previously inferred by counting `task_*` events, which does
    /// not reconcile with `act_id` restarts (see RFC 002 T2).
    turn_started,
    /// A conversational turn closed (paired with `turn_started`).
    turn_ended,
    /// A tool invocation finished: carries name, ok/dur_ms under `tool`.
    /// This is the only per-tool source; before it existed the journal could
    /// not answer "which tool is slowest" at all (RFC 002 G7).
    tool_completed,
    /// A process opened its journal: carries backend/model/protocol/mode/cwd.
    /// Emitted once, at journal creation. Without it the `session` table's
    /// identity columns have no source (RFC 002 G3).
    session_started,
};

pub const FileSnapshot = struct {
    path: []const u8,
    /// Hash of previous content in CAS. Null if file did not exist (newly created).
    previous_content_hash: ?[]const u8,
};

/// Backend error details: sufficient context for future debugging from journal —
/// which backend/model, error details, HTTP code, attempt number, raw body (if any).
pub const ErrorDetail = struct {
    /// Backend name ("openai-compat" / "claude" / "ollama").
    backend: []const u8,
    /// Model invoked.
    model: []const u8,
    /// Zig error name (e.g. "LLMRateLimitExceeded").
    error_name: []const u8,
    /// HTTP status code (0 if not an HTTP error).
    http_code: u32 = 0,
    /// Attempt number in retry sequence (starting at 1).
    attempt: usize = 1,
    /// Raw body/response from server, truncated to avoid bloating journal.
    raw_snippet: ?[]const u8 = null,
    /// Server error message extracted from raw_snippet (e.g. "missing model").
    /// Helps distinguish real errors when Zig error_name is misleading
    /// (e.g. UnknownStopReason while server returned "missing model").
    /// Null when "message" cannot be parsed from raw body.
    server_error: ?[]const u8 = null,
};

pub const DeltaUsage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Prompt tokens billed as cache hits (provider-specific; 0 when the wire
    /// sends none). Without this a cost figure ignores prompt caching entirely,
    /// which on real traffic can be a ~99 % discount on the input side.
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    /// The `total_tokens` the wire actually sent (RFC 002 decision 9). Kept
    /// separate from `input + output` because providers disagree: a Responses
    /// API total includes reasoning/cached splits that its own prompt+completion
    /// fields do not sum to. The metrics writer stores this verbatim and only
    /// synthesises `input + output` when the wire sent 0.
    total_tokens: u64 = 0,
};

pub const StateDelta = struct {
    act_id: usize,
    /// File snapshot (for rollback).
    file_snapshots: []const FileSnapshot,
    /// LLM stop reason for this act (debugging loop/termination).
    stop_reason: ?[]const u8 = null,
    generation_stop: ?[]const u8 = null,
    response_validity: ?[]const u8 = null,
    agent_decision: ?[]const u8 = null,
    recovery_class: ?[]const u8 = null,
    attempt: usize = 1,
    /// Token usage telemetry for this act.
    usage: ?DeltaUsage = null,
    /// Active prompt context size in tokens.
    context_tokens: ?usize = null,
    /// Wall-clock duration of LLM generation for this act (0 = unknown).
    /// Recorded explicitly so readers never have to re-derive it by pairing
    /// act_started -> llm_generation_ended events.
    gen_ms: u64 = 0,
    /// Wall-clock duration of tool execution for this act (0 = unknown).
    exec_ms: u64 = 0,
    /// Wall-clock timestamp of `act_started` for this act (0 = unknown).
    ///
    /// Travels on the delta rather than as its own event mirror: `act_started`
    /// carries no `attempt`, so mirroring it would create a phantom attempt-1
    /// row for every retry. The delta is the only place that knows both the
    /// start time and the attempt it belongs to.
    started_ms: i64 = 0,
};

/// Per-tool-invocation telemetry carried by `tool_completed` events.
pub const ToolCallRecord = struct {
    /// 0-based ordinal of this call within its act.
    seq: usize,
    name: []const u8,
    /// False when the tool reported an error result.
    ok: bool,
    /// Wall-clock duration measured around the tool dispatch.
    dur_ms: u64,
    /// Resolved per-tool timeout budget in ms (0 = unknown). Lets operators
    /// prove which estimate/fallback governed a live call.
    budget_ms: u64 = 0,
};

pub const ActEvent = struct {
    act_id: usize,
    event_type: ActEventType,
    timestamp: i64,
    description: []const u8,
    delta: ?StateDelta = null,
    /// Session identity, "<pid>@<started_ms>". A PID alone is not a key: PIDs
    /// are recycled, and MINI_PARENT_JOURNAL mirrors subagent lines into the
    /// parent file, so two distinct sessions can share one journal file.
    /// Filled automatically by `appendEvent`; callers leave it null.
    session_uid: ?[]const u8 = null,
    /// Process id that produced this event (same convention as the file name).
    pid: ?u32 = null,
    /// Fnv1a_64 hash of the working directory, matching `<MINI_HOME>/tasks/<project_hash>/`.
    project_hash: ?u64 = null,
    /// 0-based turn ordinal within the session. Present on turn_started /
    /// turn_ended; act events leave it null and are attributed by position.
    turn_index: ?usize = null,
    /// Byte length of the user prompt (turn_started only), so size queries
    /// never have to read the TEXT payload.
    prompt_bytes: ?usize = null,
    /// Number of acts executed in the turn (turn_ended only).
    act_count: ?usize = null,
    /// Tool invocation details (tool_completed only).
    tool: ?ToolCallRecord = null,
    /// Backend error details when event_type is an LLM/provider error.
    /// Null for other events to keep JSONL compact.
    error_detail: ?ErrorDetail = null,
    /// Session identity, carried once on `session_started` (null elsewhere).
    /// Kept out of the per-event path on purpose: these values cannot change
    /// during a process, so repeating them on 6,000 lines would only bloat the
    /// journal without adding information.
    session_info: ?SessionInfo = null,
};

/// Session-level identity emitted once per process (RFC 002 G3).
pub const SessionInfo = struct {
    cwd: []const u8,
    backend: []const u8,
    model: []const u8,
    /// Active wire protocol: chat_completions | responses | messages | decisions.
    protocol: []const u8,
    /// repl | single_shot | subagent.
    mode: []const u8,
};

pub const ActJournal = struct {
    alloc: Allocator,
    file_path: []const u8,
    /// Extension (subagent merge): parent agent journal path read from
    /// MINI_PARENT_JOURNAL env at init. Null if not set / empty / identical to file_path.
    /// Events are mirrored 1-level (direct write, non-recursive appendEvent).
    parent_path: ?[]u8 = null,
    /// "<pid>@<started_ms>" stamped into every event (see ActEvent.session_uid).
    session_uid: []u8,
    /// Fnv1a_64 hash of cwd at journal creation, stamped into every event.
    project_hash: u64,
    /// Ordinal of the turn currently open, or null when no turn is open.
    /// Stamped onto every event so act rows can be attributed to a turn
    /// without re-deriving turn boundaries from event order.
    current_turn_index: ?usize = null,
    /// Optional mirror sink (RFC 002 Phase 1). When set, every appended event
    /// is also handed to the metrics store. Kept as a plain callback so this
    /// module stays free of any `core/metrics` import — `metrics/writer.zig`
    /// imports `journal.zig` for `StateDelta`, and a direct import back would
    /// create a cycle. The sink is best-effort: a failure must never surface.
    mirror: ?MirrorSink = null,

    pub const MirrorSink = struct {
        ctx: *anyopaque,
        /// Called with the fully stamped event, after the JSONL line is durable.
        on_event: *const fn (ctx: *anyopaque, io: std.Io, event: ActEvent) void,
    };

    /// Installs the shadow-write sink. Called once by the agent loop.
    /// Passing null detaches it, which `metrics.sink.Sink.deinit` does before
    /// freeing the callback context.
    pub fn setMirror(self: *ActJournal, sink: ?MirrorSink) void {
        self.mirror = sink;
    }

    /// True when a mirror sink is installed. Used by tests to assert that
    /// `Sink.deinit` detached before freeing the callback context.
    pub fn hasMirror(self: *const ActJournal) bool {
        return self.mirror != null;
    }

    pub fn init(alloc: Allocator, io: std.Io, file_path: []const u8) !ActJournal {
        const path_dup = try alloc.dupe(u8, file_path);

        // Ensure parent directory exists
        if (std.fs.path.dirname(path_dup)) |dir| {
            const cwd = std.Io.Dir.cwd();
            cwd.createDirPath(io, dir) catch {};
        }

        // Create empty file if not yet existing
        const cwd = std.Io.Dir.cwd();
        if (cwd.openFile(io, path_dup, .{})) |file| {
            file.close(io);
        } else |err| {
            if (err == error.FileNotFound) {
                const file = try cwd.createFile(io, path_dup, .{});
                file.close(io);
            } else {
                return err;
            }
        }

        // Prune old journals immediately after creating new file for this process:
        // each process run generates 1 journal_<pid>.jsonl file -> without pruning,
        // sessions directory grows rapidly (spam). Keep N newest files.
        pruneOldJournals(alloc, io, path_dup);

        // Cache parent journal path (subagent merge). Only mirror when valid:
        // env exists, non-empty, and different from this journal (avoid self-loop).
        var parent_path: ?[]u8 = null;
        if (utils.getEnvSlice("MINI_PARENT_JOURNAL")) |pp| {
            if (pp.len > 0 and !std.mem.eql(u8, pp, path_dup)) {
                parent_path = try alloc.dupe(u8, pp);
            }
        }

        const uid = try std.fmt.allocPrint(alloc, "{d}@{d}", .{ std.c.getpid(), utils.milliTimestamp() });
        errdefer alloc.free(uid);

        return .{
            .alloc = alloc,
            .file_path = path_dup,
            .parent_path = parent_path,
            .session_uid = uid,
            .project_hash = currentProjectHash(io),
        };
    }

    /// Fnv1a_64 hash of the process working directory. Matches the scheme used
    /// for `<MINI_HOME>/tasks/<project_hash>/` so journal rows and task rows can
    /// be joined by project.
    fn currentProjectHash(io: std.Io) u64 {
        _ = io;
        // Same call shape as task/manager.zig so both stores hash an identical
        // string and their project_hash values are actually comparable.
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        return std.hash.Fnv1a_64.hash(processCwd(&cwd_buf));
    }

    /// Fills `buf` with the process working directory and returns a slice into
    /// it, or "." when getcwd fails.
    ///
    /// The buffer must outlive every use of the returned slice — `getcwd`
    /// writes into the caller's memory, so a slice into a local buffer of a
    /// helper function dangles the moment that helper returns (mini#62).
    pub fn processCwd(buf: *[std.fs.max_path_bytes]u8) []const u8 {
        const raw = std.c.getcwd(buf, buf.len) orelse return ".";
        return std.mem.sliceTo(raw, 0);
    }

    /// Number of most recent sessions to retain (default 100, overridden by
    /// `MINI_JOURNAL_KEEP`). One journal file per session, so this is also the
    /// file cap. 100 is the same window `event_log` keeps (decision 22), which is
    /// what stops the two caps from evicting different histories.
    pub const default_max_journal_sessions: usize = 100;

    const JournalItem = struct { name: []u8, mtime_ns: i96 };

    fn resolveMaxJournalSessions() usize {
        const s = utils.getEnvSlice("MINI_JOURNAL_KEEP") orelse return default_max_journal_sessions;
        const v = std.fmt.parseInt(usize, s, 10) catch return default_max_journal_sessions;
        return if (v == 0) default_max_journal_sessions else v;
    }

    fn collectJournalItems(alloc: Allocator, io: std.Io, dir: *std.Io.Dir, items: *std.ArrayList(JournalItem)) void {
        // PSEUDOCODE:
        // 1. Iterate entries in directory.
        // 2. Filter for journal_*.jsonl files.
        // 3. Stat mtime and append to items list.
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.startsWith(u8, entry.name, "journal_") or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const name_dup = alloc.dupe(u8, entry.name) catch continue;
            const st = dir.statFile(io, entry.name, .{}) catch {
                alloc.free(name_dup);
                continue;
            };
            items.append(alloc, .{ .name = name_dup, .mtime_ns = st.mtime.nanoseconds }) catch {
                alloc.free(name_dup);
                continue;
            };
        }
    }

    /// Prune `journal_*.jsonl` files in SAME directory as `self_path`, keeping
    /// only the `max_journal_sessions` newest files by mtime — one file is one
    /// session, so "newest files" and "most recent sessions" are the same set.
    /// Current process's file is always kept (just created/written), so the
    /// session being written can never be pruned out from under itself.
    /// Best-effort: silently ignore errors — pruning must never fail the agent.
    pub fn pruneOldJournals(alloc: Allocator, io: std.Io, self_path: []const u8) void {
        // PSEUDOCODE:
        // 1. Open journals directory and collect all journal items.
        // 2. Sort descending by mtime (newest first).
        // 3. Delete files exceeding max_keep (except self_path).
        const dir_path = std.fs.path.dirname(self_path) orelse ".";
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var items: std.ArrayList(JournalItem) = .empty;
        defer {
            for (items.items) |it_| alloc.free(it_.name);
            items.deinit(alloc);
        }
        collectJournalItems(alloc, io, &dir, &items);

        const max_keep = resolveMaxJournalSessions();
        if (items.items.len <= max_keep) return;

        std.mem.sort(JournalItem, items.items, {}, struct {
            fn lt(_: void, a: JournalItem, b: JournalItem) bool {
                return a.mtime_ns > b.mtime_ns;
            }
        }.lt);

        const current_base = std.fs.path.basename(self_path);
        for (items.items[max_keep..]) |old| {
            if (std.mem.eql(u8, old.name, current_base)) continue;
            dir.deleteFile(io, old.name) catch {};
        }
    }

    pub fn deinit(self: *ActJournal) void {
        self.alloc.free(self.session_uid);
        self.alloc.free(self.file_path);
        if (self.parent_path) |pp| self.alloc.free(pp);
    }

    /// Record event to JSONL file and fsync.
    pub fn recordEvent(self: *ActJournal, io: std.Io, act_id: usize, event_type: ActEventType, desc: []const u8) !void {
        try self.appendEvent(io, .{
            .act_id = act_id,
            .event_type = event_type,
            .timestamp = utils.milliTimestamp(),
            .description = desc,
        });
    }

    /// Record the start of a conversational turn.
    /// `turn_index` is 0-based and monotonic per session.
    /// Records the one-per-process session identity row (RFC 002 G3).
    /// Emitted right after `ActJournal.init` succeeds, so the metrics store can
    /// create its `session` row before any act or turn references it.
    pub fn recordSessionStarted(self: *ActJournal, io: std.Io, info_in: SessionInfo) void {
        // `std.json` cannot emit an invalid UTF-8 string, so it silently falls
        // back to a numeric array. A field holding uninitialised or corrupted
        // bytes therefore does not misreport the value — it changes the JSON
        // *type* of the column, which readers cannot decode at all
        // ("Could not decode to UTF-8 column 'cwd'"). Drop such a value to "."
        // instead of letting one bad byte poison the row (mini#62).
        var info = info_in;
        info.cwd = sanitizeUtf8(info.cwd);
        info.backend = sanitizeUtf8(info.backend);
        info.model = sanitizeUtf8(info.model);
        info.protocol = sanitizeUtf8(info.protocol);
        info.mode = sanitizeUtf8(info.mode);

        self.appendEvent(io, .{
            .act_id = 0,
            .event_type = .session_started,
            .timestamp = utils.milliTimestamp(),
            .description = "Session started",
            .session_info = info,
        }) catch {};
    }

    /// Returns `v` when it is a well-formed UTF-8 string, "." otherwise.
    ///
    /// Placeholder rather than the raw bytes on purpose: a path or a model name
    /// that is not valid UTF-8 is by definition not the value the caller meant
    /// to send, so reporting it as "." is honest and keeps the column readable.
    fn sanitizeUtf8(v: []const u8) []const u8 {
        if (v.len == 0) return ".";
        return if (std.unicode.utf8ValidateSlice(v)) v else ".";
    }

    pub fn recordTurnStarted(self: *ActJournal, io: std.Io, turn_index: usize, user_prompt: []const u8) void {
        self.current_turn_index = turn_index;
        self.appendEvent(io, .{
            .act_id = 0,
            .event_type = .turn_started,
            .timestamp = utils.milliTimestamp(),
            .description = user_prompt,
            .turn_index = turn_index,
            .prompt_bytes = user_prompt.len,
        }) catch {};
    }

    /// Record the end of a conversational turn.
    pub fn recordTurnEnded(self: *ActJournal, io: std.Io, turn_index: usize, act_count: usize) void {
        self.appendEvent(io, .{
            .act_id = act_count,
            .event_type = .turn_ended,
            .timestamp = utils.milliTimestamp(),
            .description = "Turn ended",
            .turn_index = turn_index,
            .act_count = act_count,
        }) catch {};
        self.current_turn_index = null;
    }

    /// Record a finished tool invocation.
    pub fn recordToolCompleted(self: *ActJournal, io: std.Io, act_id: usize, rec: ToolCallRecord) void {
        self.appendEvent(io, .{
            .act_id = act_id,
            .event_type = .tool_completed,
            .timestamp = utils.milliTimestamp(),
            .description = rec.name,
            .tool = rec,
        }) catch {};
    }

    /// Record Act completion accompanied by StateDelta.
    pub fn recordActComplete(self: *ActJournal, io: std.Io, act_id: usize, delta: StateDelta) !void {
        try self.appendEvent(io, .{
            .act_id = act_id,
            .event_type = .act_completed,
            .timestamp = utils.milliTimestamp(),
            .description = "Act completed",
            .delta = delta,
        });
    }

    /// Record backend error event with full ErrorDetail for session debugging.
    /// `desc` is a short description (shown when scanning journal), details are in error_detail.
    /// Raw snippet is truncated here to avoid bloating the JSONL file.
    /// Extracts "message" from raw error body format {"error":{"message":"..."}},
    /// returning slice pointing into raw (not owned — raw_snippet lifetime matches event).
    /// Returns null if this structure is not found.
    fn extractServerError(raw: ?[]const u8) ?[]const u8 {
        const r = raw orelse return null;
        const err_obj = json_mod.findObject(r, "error") orelse return json_mod.findString(r, "message");
        return json_mod.findString(err_obj, "message");
    }

    pub fn recordError(
        self: *ActJournal,
        io: std.Io,
        act_id: usize,
        event_type: ActEventType,
        desc: []const u8,
        detail_in: ErrorDetail,
    ) !void {
        var detail = detail_in;
        if (detail.raw_snippet) |raw| {
            if (raw.len > max_raw_snippet_len) {
                detail.raw_snippet = raw[0..max_raw_snippet_len];
            }
        }
        // Auto-extract error message from server if caller did not supply one,
        // so Zig error_name (e.g. UnknownStopReason) does not obscure the real error.
        if (detail.server_error == null) {
            detail.server_error = extractServerError(detail.raw_snippet);
        }
        try self.appendEvent(io, .{
            .act_id = act_id,
            .event_type = event_type,
            .timestamp = utils.milliTimestamp(),
            .description = desc,
            .error_detail = detail,
        });
    }

    /// Maximum length of raw body stored in journal (byte size).
    const max_raw_snippet_len = 2048;

    /// Serializes concurrent in-process writers (threads) in addition to the
    /// OS-level exclusive file lock that coordinates cross-process subagent
    /// mirrors (#72).
    var write_mu: std.atomic.Mutex = .unlocked;

    /// Writes 1 line (ending with '\n') to the end of JSONL file + fsync.
    /// Creates file if it doesn't exist (parent journal might not be initialized yet).
    /// Kept separate as a helper for independent testing and reuse for mirroring to parent journal.
    pub fn writeLineTo(alloc: Allocator, io: std.Io, path: []const u8, line: []const u8) !void {
        _ = alloc;
        // PSEUDOCODE:
        // 1. Acquire in-process mutex so threads within the same process never interleave.
        // 2. Open or create the file without truncating and with an OS-level exclusive
        //    file lock (flock) so cross-process subagent mirrors cannot race.
        // 3. Measure current end_offset while holding the lock, write the full line, and fsync.
        while (!write_mu.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer write_mu.unlock();

        const cwd = std.Io.Dir.cwd();
        const file = cwd.createFile(io, path, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
        }) catch |err| blk: {
            if (err != error.FileNotFound) return err;
            // Create parent directory if needed (parent journal may be in another folder)
            if (std.fs.path.dirname(path)) |dir| {
                cwd.createDirPath(io, dir) catch {};
            }
            break :blk try cwd.createFile(io, path, .{
                .read = true,
                .truncate = false,
                .lock = .exclusive,
            });
        };
        defer file.close(io);

        const end_offset = try file.length(io);
        try file.writePositionalAll(io, line, end_offset);
        try file.sync(io); // Ensure flushed to disk (WAL fsync)
    }

    fn appendEvent(self: *ActJournal, io: std.Io, event_in: ActEvent) !void {
        // Stamp session identity here, not at every call site: there are 30+
        // recordEvent/recordActComplete/recordError callers and none of them
        // owns this data. Doing it in the single funnel also covers the parent
        // mirror below, so a subagent's line stays attributable in the parent
        // journal.
        var event = event_in;
        event.session_uid = self.session_uid;
        event.pid = @intCast(std.c.getpid());
        event.project_hash = self.project_hash;
        // Attribute every event to the open turn unless it sets its own.
        if (event.turn_index == null) event.turn_index = self.current_turn_index;

        var out_buf = std.ArrayList(u8).empty;
        defer out_buf.deinit(self.alloc);
        var aw = std.Io.Writer.Allocating.fromArrayList(self.alloc, &out_buf);

        try std.json.Stringify.value(event, .{}, &aw.writer);
        try aw.writer.writeByte('\n');

        out_buf = aw.toArrayList();

        // Write to main journal
        try writeLineTo(self.alloc, io, self.file_path, out_buf.items);

        // Extension: 1-tier mirror to parent agent's journal (subagent merge).
        // Write the same JSON line directly — do NOT recursively call appendEvent to prevent
        // loops when parent also has MINI_PARENT_JOURNAL set.
        if (self.parent_path) |pp| {
            writeLineTo(self.alloc, io, pp, out_buf.items) catch {};
        }

        // RFC 002 Phase 1: shadow-write the same event into SQLite. Runs after
        // the JSONL line is durable, so the journal stays authoritative even if
        // the metrics write is dropped.
        if (self.mirror) |sink| sink.on_event(sink.ctx, io, event);
    }
};

test "ActEventType stringify contains memact_compacted" {
    // Default enum stringify in Zig uses snake_case field names —
    try std.testing.expectEqualStrings("memact_compacted", @tagName(ActEventType.memact_compacted));
    // Enum JSON stringify also uses tag name
    var buf: [64]u8 = undefined;
    var sw = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(ActEventType.memact_compacted, .{}, &sw);
    try std.testing.expectEqualStrings("\"memact_compacted\"", sw.buffered());
}

test "appendEvent mirrors to parent journal via MINI_PARENT_JOURNAL" {
    // Repo test pattern: g_io style — use std.testing.io for file Io operations
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const main_path = "/tmp/journal_child_test.jsonl";
    const parent_path = "/tmp/journal_parent_test.jsonl";

    // Clean up previous test run files
    std.Io.Dir.deleteFileAbsolute(io, main_path) catch {};
    std.Io.Dir.deleteFileAbsolute(io, parent_path) catch {};

    // Set env before init — journal caches parent_path at init (single getenv)
    _ = setenv("MINI_PARENT_JOURNAL", parent_path, 1);
    defer _ = unsetenv("MINI_PARENT_JOURNAL");

    var j = try ActJournal.init(alloc, io, main_path);
    defer j.deinit();

    // init must successfully cache parent_path
    try std.testing.expect(j.parent_path != null);
    try std.testing.expectEqualStrings(parent_path, j.parent_path.?);

    try j.recordEvent(io, 1, .act_started, "start act test");

    // Both files must contain the exact same JSON line
    const main_line = try readWholeFile(alloc, io, main_path);
    defer alloc.free(main_line);
    const parent_line = try readWholeFile(alloc, io, parent_path);
    defer alloc.free(parent_line);

    try std.testing.expect(main_line.len > 0);
    try std.testing.expectEqualStrings(main_line, parent_line);
    try std.testing.expect(std.mem.indexOf(u8, parent_line, "\"act_started\"") != null);

    std.Io.Dir.deleteFileAbsolute(io, main_path) catch {};
    std.Io.Dir.deleteFileAbsolute(io, parent_path) catch {};
}

test "recordError writes full ErrorDetail to journal JSONL" {
    // Backend errors must log sufficient session context for later debugging
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_recorderror_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try ActJournal.init(alloc, io, path);
    defer j.deinit();

    // Long raw body — recordError must truncate to max_raw_snippet_len
    const long_raw = "x" ** 5000;
    try j.recordError(io, 3, .llm_provider_error, "Backend error (5xx / provider unavailable)", .{
        .backend = "openai-compat",
        .model = "gpt-4o",
        .error_name = "LLMProviderUnavailable",
        .http_code = 503,
        .attempt = 2,
        .raw_snippet = long_raw,
    });

    // HTTP 400 error with server error body — server_error should be auto-extracted
    try j.recordError(io, 4, .act_failed, "Act error — rollback & retry", .{
        .backend = "openai-compat",
        .model = "deepseek-v4-flash",
        .error_name = "UnknownStopReason",
        .http_code = 400,
        .attempt = 1,
        .raw_snippet = "{\"error\":{\"message\":\"missing model\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":null}}",
    });

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    // Important debug fields present in 1 JSON line
    try std.testing.expect(std.mem.indexOf(u8, content, "\"llm_provider_error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"openai-compat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"gpt-4o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"LLMProviderUnavailable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"http_code\":503") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"attempt\":2") != null);
    // JSON with 1 event per line (2 events) + truncated raw snippet
    try std.testing.expect(std.mem.count(u8, content, "\n") == 2);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"raw_snippet\"") != null);
    try std.testing.expect(content.len < 5000);
    // server_error auto-extracted from raw body: "missing model" found instead of just UnknownStopReason
    try std.testing.expect(std.mem.indexOf(u8, content, "\"server_error\":\"missing model\"") != null);
}

test "pruneOldJournals keeps N newest files, preserves current file" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Dedicated test directory — do not touch actual ~/.mini/sessions
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_journal_prune_test_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);

    // Create 5 old journal files + 1 "current" file + 1 non-journal file
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        var pbuf: [256]u8 = undefined;
        const p = try std.fmt.bufPrint(&pbuf, "{s}/journal_old{s}.jsonl", .{ dir, [_]u8{'0' + @as(u8, @intCast(i))} });
        const f = try cwd.createFile(io, p, .{});
        f.close(io);
        // Distinguish mtime: file i is older than file i+1 (sleep slightly to ensure different ns)
        std.Io.sleep(io, .{ .nanoseconds = 2 * std.time.ns_per_ms }, .real) catch {};
    }
    var curbuf: [256]u8 = undefined;
    const cur = try std.fmt.bufPrint(&curbuf, "{s}/journal_current.jsonl", .{dir});
    {
        const f = try cwd.createFile(io, cur, .{});
        f.close(io);
    }
    var otherbuf: [256]u8 = undefined;
    const other = try std.fmt.bufPrint(&otherbuf, "{s}/conv_data.json", .{dir});
    {
        const f = try cwd.createFile(io, other, .{});
        f.close(io);
    }

    // Env override keeps 3 files
    _ = setenv("MINI_JOURNAL_KEEP", "3", 1);
    defer _ = unsetenv("MINI_JOURNAL_KEEP");

    ActJournal.pruneOldJournals(alloc, io, cur);

    // Recount remaining journals in directory
    var d2 = try cwd.openDir(io, dir, .{ .iterate = true });
    defer d2.close(io);
    var n: usize = 0;
    var has_current = false;
    var has_other = false;
    var it2 = d2.iterate();
    while (it2.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, "journal_") and std.mem.endsWith(u8, entry.name, ".jsonl")) {
            n += 1;
            if (std.mem.eql(u8, entry.name, "journal_current.jsonl")) has_current = true;
        } else if (std.mem.eql(u8, entry.name, "conv_data.json")) has_other = true;
    }

    // 5 old + 1 current = 6 -> keeps 3; current always preserved; out-of-scope files untouched
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expect(has_current);
    try std.testing.expect(has_other);
}

test "writeLineTo appends at correct position and generates sequential content" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_writeline_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    // Helper creates file if not present (ActJournal init handles that; here
    // create manually then append 2 lines to verify offset)
    {
        const cwd = std.Io.Dir.cwd();
        const f = try cwd.createFile(io, path, .{});
        f.close(io);
    }
    try ActJournal.writeLineTo(alloc, io, path, "line1\n");
    try ActJournal.writeLineTo(alloc, io, path, "line2\n");

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("line1\nline2\n", content);
}

test "writeLineTo concurrent appends never tear or drop JSONL lines (#72)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/test_mini_journal_concurrent_72.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const num_threads = 6;
    const per_thread = 15;

    const Worker = struct {
        fn run(tid: usize, io_arg: std.Io, p: []const u8) void {
            var buf: [128]u8 = undefined;
            var i: usize = 0;
            while (i < per_thread) : (i += 1) {
                const line = std.fmt.bufPrint(&buf, "{{\"thread\":{d},\"seq\":{d},\"event_type\":\"tool_completed\"}}\n", .{ tid, i }) catch unreachable;
                ActJournal.writeLineTo(std.heap.page_allocator, io_arg, p, line) catch unreachable;
            }
        }
    };

    var threads: [num_threads]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ idx, io, path });
    }
    for (threads) |t| t.join();

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    const Row = struct { thread: usize, seq: usize, event_type: []const u8 };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        if (raw_line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(Row, alloc, raw_line, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("tool_completed", parsed.value.event_type);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, num_threads * per_thread), count);
}

test "recordActComplete records usage and context_tokens in delta" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_usage_delta_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try ActJournal.init(alloc, io, path);
    defer j.deinit();

    try j.recordActComplete(io, 1, .{
        .act_id = 1,
        .file_snapshots = &.{},
        .stop_reason = "end_turn",
        .generation_stop = "natural_end",
        .response_validity = "final_text",
        .agent_decision = "deliver_final_answer",
        .usage = .{
            .input_tokens = 1234,
            .output_tokens = 567,
            .cached_tokens = 1000,
            .reasoning_tokens = 89,
        },
        .context_tokens = 2048,
    });

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    // `total_tokens` is part of the wire contract now (decision 9), so the
    // serialised usage object carries it even when the caller omits it.
    try std.testing.expect(std.mem.indexOf(u8, content, "\"usage\":{\"input_tokens\":1234,\"output_tokens\":567,\"cached_tokens\":1000,\"reasoning_tokens\":89,\"total_tokens\":0}") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"context_tokens\":2048") != null);
}

/// Reads whole file into allocated buffer (test helper — Zig 0.16 no longer has readFileAlloc).
fn readWholeFile(alloc: Allocator, io: std.Io, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    const len = try file.length(io);
    const buf = try alloc.alloc(u8, @intCast(len));
    errdefer alloc.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}


test "every event carries session_uid, pid and project_hash" {
    // RFC 002 T4: a PID alone is not a session key (PIDs are recycled), and the
    // parent-journal mirror copies lines between files without attribution.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_session_stamp_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try ActJournal.init(alloc, io, path);
    defer j.deinit();

    try j.recordEvent(io, 1, .act_started, "Act started");

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    // session_uid is "<pid>@<ms>" and must match the actual process id.
    var buf: [64]u8 = undefined;
    const expected_prefix = try std.fmt.bufPrint(&buf, "\"session_uid\":\"{d}@", .{std.c.getpid()});
    try std.testing.expect(std.mem.indexOf(u8, content, expected_prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"pid\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"project_hash\":") != null);
    // Identity must precede error_detail so existing tail-anchored readers keep working.
    const uid_at = std.mem.indexOf(u8, content, "\"session_uid\"").?;
    const err_at = std.mem.indexOf(u8, content, "\"error_detail\"").?;
    try std.testing.expect(uid_at < err_at);
}

test "recordTurnStarted stores prompt, turn_index and prompt_bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_turn_events_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try ActJournal.init(alloc, io, path);
    defer j.deinit();

    const prompt = "refactor the journal writer";
    j.recordTurnStarted(io, 0, prompt);
    j.recordTurnEnded(io, 0, 7);

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    // The prompt itself must be recoverable — it had no journal source before.
    try std.testing.expect(std.mem.indexOf(u8, content, "\"event_type\":\"turn_started\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, prompt) != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"turn_index\":0") != null);

    var pb_buf: [48]u8 = undefined;
    const pb_expected = try std.fmt.bufPrint(&pb_buf, "\"prompt_bytes\":{d}", .{prompt.len});
    try std.testing.expect(std.mem.indexOf(u8, content, pb_expected) != null);

    try std.testing.expect(std.mem.indexOf(u8, content, "\"event_type\":\"turn_ended\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"act_count\":7") != null);
}

test "recordToolCompleted stores name, ok, dur_ms and seq" {
    // RFC 002 G7: before this event the journal had no per-tool row source at
    // all, so "which tool is slowest" was unanswerable.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/journal_tool_completed_test.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try ActJournal.init(alloc, io, path);
    defer j.deinit();

    j.recordToolCompleted(io, 3, .{ .seq = 0, .name = "bash", .ok = true, .dur_ms = 250, .budget_ms = 600_000 });
    j.recordToolCompleted(io, 3, .{ .seq = 1, .name = "file_edit", .ok = false, .dur_ms = 7 });

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "\"event_type\":\"tool_completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"name\":\"bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"dur_ms\":250") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"budget_ms\":600000") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"seq\":1") != null);
}
