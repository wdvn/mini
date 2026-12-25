//! agent.zig — AgentLoop: main loop of mini-agent.
//!
//! AgentLoop processes user input across multiple iterations until
//! the AI returns `end_turn` (no further tool calls requested).
//!
//! ## Iteration Flow
//! ```
//! user_text -> history.addUser()
//!           -> sendToBackend(system, history, tools)  <- streaming
//!           -> response.stop_reason == .tool_use?
//!               YES -> executeTools() -> history.addToolResults() -> continue
//!               NO  -> finish, return
//! ```
//!
//! ## Backends
//! Agent selects a single backend at startup, in the following order:
//!   1. OpenAI-compatible (if OPENAI_COMPAT_URL is set)
//!   2. Claude (if ANTHROPIC_API_KEY is set)
//!   3. Ollama (local)
//!
//! ## Fallback
//! There is no cross-provider fallback at this layer: protocol/vendor
//! fallback is handled inside the provider abstraction, and the
//! act retry loop in `processInput` re-runs the same backend on transient
//! transport errors. A blind extra Ollama attempt was removed because it
//! usually pointed at a non-running local server and masked the real error.
//!
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;
const proto = @import("../protocol.zig");
const config_mod = @import("../config.zig");
const history_mod = @import("../history.zig");
const tools_mod = @import("../../tooling/registry.zig");
const json_mod = @import("../json.zig");
const adaptive_mod = @import("../../backends/adaptive.zig");
const provider = @import("../../backends/provider.zig");
const hooks_mod = @import("../hooks.zig");
const main = @import("../../main.zig");
const utils = @import("../utils.zig");
const quickjs = @import("../../runtime/quickjs_engine.zig");
const js_bindings = @import("../../runtime/js_bindings.zig");
const process_manager = @import("../../runtime/process_manager.zig");
const tokens_mod = @import("../memact/tokens.zig");
const graph_store_mod = @import("../memact/graph_store.zig");
const store_mod = @import("../memact/store.zig");
const bm25_mod = @import("../memact/bm25.zig");
const policy_mod = @import("../memact/policy.zig");
const snapshot_mod = @import("../snapshot.zig");
const cas_mod = @import("../cas.zig");
const offload_mod = @import("../offload.zig");
const prompts_mod = @import("../prompts.zig");
pub const journal_mod = @import("../journal.zig");
pub const task_manager_mod = @import("../task/manager.zig");
pub const act_logger_mod = @import("../act_logger.zig");
pub const signals = @import("../signals.zig");
pub const act_queue = @import("../act_queue.zig");
const chat_stream = @import("../../ui/chat_stream.zig");
const term = @import("../../ui/terminal.zig");
const spinner_mod = @import("../../ui/spinner.zig");

/// Mutex protecting g_active_agent.
pub var g_agent_mutex = std.atomic.Mutex.unlocked;

var g_active_agent: ?*AgentLoop = null;

/// Lightweight reference to an active memory entry for dedup and supersedes checks.
pub const ExistingMemoryRef = struct {
    id: []const u8,
    content: []const u8,
};

/// Action decided by `decideExtractedMemoryAction` for a single extracted fact.
pub const ExtractedMemoryAction = union(enum) {
    skip,
    /// Append the extracted fact; optional slice is a validated `supersedes` ID
    /// borrowed from the `existing` slice passed to `decideExtractedMemoryAction`.
    append: ?[]const u8,
};

/// Pure policy gate for end-of-turn extracted memories.
///
/// PSEUDOCODE:
/// 1. Build a content slice list from `existing` and run `policy_mod.decide`
///    (rejects secrets, oversized records, session cap, and exact duplicates).
/// 2. Validate optional `requested_supersedes` against active record IDs so
///    hallucinated or dangling IDs are never written.
/// 3. `.reject` -> `.skip`.
/// 4. `.update => |matched|` -> `.append` with `valid_requested` or the newest
///    active entry whose content matches `matched`.
/// 5. `.add` -> `.append` with `valid_requested` (or null).
pub fn decideExtractedMemoryAction(
    alloc: Allocator,
    candidate: []const u8,
    candidate_tokens: u64,
    writes_this_batch: usize,
    requested_supersedes: ?[]const u8,
    existing: []const ExistingMemoryRef,
) !ExtractedMemoryAction {
    const existing_contents = try alloc.alloc([]const u8, existing.len);
    defer alloc.free(existing_contents);
    for (existing, 0..) |e, i| existing_contents[i] = e.content;

    const cfg = policy_mod.Config{ .max_writes_per_session = 5 };
    const decision = try policy_mod.decide(
        alloc,
        cfg,
        candidate,
        candidate_tokens,
        writes_this_batch,
        existing_contents,
    );

    const valid_requested: ?[]const u8 = blk: {
        const req = requested_supersedes orelse break :blk null;
        if (req.len == 0) break :blk null;
        for (existing) |e| {
            if (std.mem.eql(u8, e.id, req)) break :blk e.id;
        }
        break :blk null;
    };

    return switch (decision) {
        .reject => .skip,
        .add => .{ .append = valid_requested },
        .update => |matched_content| blk: {
            if (valid_requested) |vr| break :blk .{ .append = vr };
            var idx = existing.len;
            while (idx > 0) {
                idx -= 1;
                if (std.mem.eql(u8, existing[idx].content, matched_content)) {
                    break :blk .{ .append = existing[idx].id };
                }
            }
            break :blk .{ .append = null };
        },
    };
}

/// Half-life for MemAct semantic memory recency decay (7 days in milliseconds).
pub const memact_recency_half_life_ms: f64 = 7.0 * 24.0 * 60.0 * 60.0 * 1000.0;

/// Entry paired with its fused BM25/RRF score and corpus index for recency re-ranking.
pub const ScoredMemory = struct {
    entry: *store_mod.MemoryEntry,
    score: f32,
    doc_index: usize,
};

/// Apply hyperbolic recency decay `score / (1 + age_ms / half_life_ms)` and sort
/// descending by decayed score. Undated legacy records (`ts <= 0`) receive a 0.5x
/// penalty so dated recent facts win over undated records. Ties prefer newer `ts`
/// first, then higher `doc_index` (newer append order).
pub fn applyRecencyDecayAndSort(items: []ScoredMemory, now_ms: i64) void {
    // PSEUDOCODE:
    // 1. For each scored item, apply recency multiplier based on (now_ms - entry.ts).
    // 2. Sort descending by decayed score; tie-break newer ts first, then higher doc_index.
    for (items) |*item| {
        if (item.entry.ts <= 0) {
            item.score *= 0.5;
        } else if (now_ms > item.entry.ts) {
            const age_ms: f64 = @floatFromInt(now_ms - item.entry.ts);
            const decay: f64 = 1.0 / (1.0 + age_ms / memact_recency_half_life_ms);
            item.score = @floatCast(@as(f64, item.score) * decay);
        }
    }
    std.mem.sort(ScoredMemory, items, {}, struct {
        fn lessThan(_: void, a: ScoredMemory, b: ScoredMemory) bool {
            if (a.score != b.score) return a.score > b.score;
            if (a.entry.ts != b.entry.ts) return a.entry.ts > b.entry.ts;
            return a.doc_index > b.doc_index;
        }
    }.lessThan);
}

/// Format epoch milliseconds as UTC "YYYY-MM-DD" into `buf`.
/// Returns null for non-positive timestamps or formatting overflow.
pub fn formatUtcDate(ts_ms: i64, buf: *[10]u8) ?[]const u8 {
    if (ts_ms <= 0) return null;
    const secs: u64 = @intCast(@divTrunc(ts_ms, 1000));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
    }) catch null;
}

/// Return a UTF-8 safe prefix of `s` at most `max_bytes` long.
fn utf8Prefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

/// Extract the JSON array slice from an LLM extraction response, stripping
/// optional Markdown code fences (e.g. ```json ... ```) and surrounding prose.
// PSEUDOCODE:
// 1. Trim outer whitespace.
// 2. If starting with "```", skip the opening fence line (up to '\n') and strip trailing "```".
// 3. If not bounded by '[' and ']', locate first '[' and last ']' and slice between them.
pub fn extractJsonArraySlice(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "```")) {
        if (std.mem.indexOfScalar(u8, s, '\n')) |nl| {
            s = std.mem.trim(u8, s[nl + 1 ..], " \t\r\n");
            if (std.mem.endsWith(u8, s, "```")) {
                s = std.mem.trim(u8, s[0 .. s.len - 3], " \t\r\n");
            }
        }
    }
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') {
        return s;
    }
    if (std.mem.indexOfScalar(u8, s, '[')) |first| {
        if (std.mem.lastIndexOfScalar(u8, s, ']')) |last| {
            if (first < last) return s[first .. last + 1];
        }
    }
    return s;
}

/// Extract a skill name from a `.../skills/<name>/SKILL.md`
/// path, or null if the path does not look like a skill file.
pub fn skillNameFromSkillPath(path: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, path, "SKILL.md")) return null;
    // .../skills/<name>/SKILL.md -> strip trailing "SKILL.md", parent dir = skill name
    const base = path[0 .. path.len - "SKILL.md".len];
    const trimmed = std.mem.trim(u8, base, "/");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash| {
        return trimmed[slash + 1 ..];
    }
    return null;
}

fn agentToolListener(tool_name: []const u8, input_json: ?[]const u8, is_error: bool) void {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        a.onToolCompleted(tool_name, input_json, is_error);
    }
}

fn agentOutputListener(chunk: []const u8) void {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        a.coordinator.appendActLog(chunk);
    }
}

fn agentStreamListener(kind: hooks_mod.StreamProgressKind, bytes: usize, snippet: []const u8) void {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        const mapped: act_queue.StreamKind = switch (kind) {
            .think => .think,
            .text => .text,
            .tool => .tool,
        };
        a.coordinator.recordStreamProgress(mapped, bytes, snippet);
    }
}

pub fn activateTurnHooks(agent: *AgentLoop) void {
    while (!g_agent_mutex.tryLock()) {}
    g_active_agent = agent;
    g_agent_mutex.unlock();
    hooks_mod.setToolListener(&agentToolListener);
    hooks_mod.setOutputListener(&agentOutputListener);
    hooks_mod.setStreamListener(&agentStreamListener);
}

pub fn deactivateTurnHooks() void {
    while (!g_agent_mutex.tryLock()) {}
    g_active_agent = null;
    g_agent_mutex.unlock();
    hooks_mod.setToolListener(null);
    hooks_mod.setOutputListener(null);
    hooks_mod.setStreamListener(null);
}

/// Returns the currently active AgentLoop (set during `activateTurnHooks`),
/// or `null` if no agent is running. Used by leaf tools (e.g. `compress_done`)
/// that need to reach the live agent's history.
pub fn activeAgent() ?*AgentLoop {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    return agent;
}

/// Maximum retries on rate limit.
const MAX_RATE_LIMIT_RETRIES = 12;
/// Initial delay on rate limit (seconds).
const RATE_LIMIT_BASE_DELAY_S: u64 = 5;
/// Maximum backoff cap on rate limit (seconds).
const RATE_LIMIT_MAX_BACKOFF_S: u64 = 120;

// ---------------------------------------------------------------------------
// Backend union
// ---------------------------------------------------------------------------

const agent_backend = @import("backend.zig");
pub const Backend = agent_backend.Backend;

// ---------------------------------------------------------------------------
// AgentLoop
// ---------------------------------------------------------------------------

/// Classification of the preceding act's outcome for phase-aware reasoning modulation (ISSUE-01).
pub const LastActKind = enum {
    none,
    exploratory,
    mutation,
    verification_passed,
    failed,
};

/// Execution mode recorded into session telemetry (ISSUE-09).
pub const SessionMode = enum { repl, single_shot, acp, subagent };

/// Main agent loop.
pub const AgentLoop = struct {
    alloc: Allocator,
    io: std.Io,
    /// Backend currently in use.
    backend: Backend,
    /// Conversation history.
    history: history_mod.History,
    /// Loaded configuration.
    config: *const config_mod.Config,
    /// CodeAct embedded engine.
    engine: *quickjs.Engine,
    /// Consecutive JavaScript error self-correction counter.
    js_retry_count: usize = 0,
    /// Count of role/first-message fix attempts (Claude 400) in current turn.
    role_fix_attempts: usize = 0,
    /// Consecutive response continuations due to max_tokens in current turn.
    max_tokens_continues: usize = 0,
    stop_sequence_continues: usize = 0,
    /// Token estimator (MemAct).
    token_estimator: tokens_mod.TokenEstimator,
    /// Content-Addressed Storage.
    cas: cas_mod.CAS,
    /// Act Journal. Null if processInput has not run.
    journal: ?journal_mod.ActJournal = null,
    /// Metrics shadow-write sink (RFC 002 Phase 1). Null when the store is
    /// unavailable; the journal then stays the only record.
    metrics_sink: ?main.metrics_mod.sink.Sink = null,
    /// Durable task manager (RFC-030). Null until first ensured.
    task_mgr: ?*task_manager_mod.TaskManager = null,
    /// Act Logger (Session Replay & Diagnostics).
    act_logger: ?act_logger_mod.ActLogger = null,
    /// Snapshot tracker — tracks mini.write/patch/sh.
    snapshot_tracker: ?snapshot_mod.SnapshotTracker = null,
    /// HTTP code of latest backend error (for journal ErrorDetail).
    last_backend_http_code: u32 = 0,
    /// Raw body of latest backend error (duped, owned by agent — for journal).
    last_backend_raw_error: ?[]u8 = null,
    /// Number of acts executed in the last turn.
    last_turn_acts: usize = 0,
    /// Estimated completion tokens received in the last turn (fallback when backend omits usage).
    last_turn_completion_tokens: usize = 0,
    /// Measured provider prompt tokens summed across acts in the last turn.
    last_turn_prompt_tokens: usize = 0,
    /// Measured provider completion tokens summed across acts in the last turn.
    last_turn_measured_completion_tokens: usize = 0,
    /// Whether the previous act encountered an error (tool failure or JS error).
    last_act_failed: bool = false,
    /// Phase classification of the previous act for dynamic reasoning modulation (ISSUE-01).
    last_act_kind: LastActKind = .none,
    /// Consecutive successful mutating acts in this turn (downshifts to "low" when >= 2).
    consecutive_mutations: usize = 0,
    /// Sticky reasoning effort/budget resolved in the previous Act
    /// (model-driven selection via mini.setThinking, with sticky fallback).
    last_effort: ?[]const u8 = null,
    last_budget: ?u32 = null,
    /// Optional runtime override set via `/config reasoning <tier|auto>`.
    runtime_reasoning_effort: ?[]const u8 = null,
    runtime_reasoning_auto: bool = false,
    /// Dynamic thinking governor runtime state (enabled by default).
    dynamic_thinking: bool = true,
    /// Procedural Graph Store.
    pg_store: ?*graph_store_mod.PGraphStore = null,
    /// Semantic/Episodic Memory Store.
    memory_store: ?*store_mod.MemoryStore = null,
    /// Cached LLM query expansion per distinct user request.
    memact_expansion_cache: ?[]u8 = null,
    memact_expansion_cache_key: ?[]u8 = null,
    /// Last executed tool name.
    last_executed_tool: ?[]u8 = null,
    /// Recent tool execution sequence (w acts window).
    recent_tools: std.ArrayListUnmanaged([]u8) = .empty,
    /// Skill names read into the conversation this session
    /// (for post-compaction re-injection; name only, deduplicated).
    read_skills: std.ArrayListUnmanaged([]u8) = .empty,
    /// Action Loop Guard: tool signatures executed in current turn.
    turn_tool_records: std.ArrayListUnmanaged(ToolCallRecord) = .empty,
    /// Loop guard per-turn command repeat counters (issue #117 §6).
    turn_cmd_counts: std.ArrayListUnmanaged(agent_loop_monitor.CmdCount) = .empty,
    turn_total_tool_calls: usize = 0,
    turn_readonly_tool_calls: usize = 0,
    turn_write_tool_calls: usize = 0,
    turn_readonly_warned: bool = false,
    turn_write_warned: bool = false,
    turn_compactions: usize = 0,
    turn_compaction_warned: bool = false,
    /// Active act ordinal (updated at `main.beginAct`), used by tools like `compress_done`.
    current_act_id: usize = 0,
    /// Per-act HTTP 400 overflow retry guards (at most 1 Layer 3 retry + 1 fallback).
    overflow_compacted_this_act: bool = false,
    overflow_fallback_this_act: bool = false,
    /// Hard dedupe cache: recent read-only tool results served on exact repeat
    /// instead of re-execution (mechanical replay-loop barrier).
    tool_cache: std.ArrayListUnmanaged(ToolCacheEntry) = .empty,
    /// 3D Procedural Map trajectory tracking for orbit detection and Checkpoint & Recap.
    turn_tool_trajectory: std.ArrayListUnmanaged([]u8) = .empty,
    /// Stop reason from the most recent LLM response (for journal debugging).
    last_stop_reason: ?[]const u8 = null,
    /// Track whether the most recent LLM response had no meaningful content (empty/whitespace only).
    /// Response state for the current turn.
    last_generation_stop: proto.GenerationStop = .missing_terminal_event,
    last_response_validity: proto.ResponseValidity = .empty,
    last_agent_decision: proto.AgentDecision = .request_continuation,
    last_step_outcome: proto.StepOutcome = .final_answer,
    response_recovery_budget: proto.ResponseRecoveryBudget = .{},
    turn_recovery_attempts: usize = 0,
    /// Per-act recovery attempts (reset on each fresh act and valid action progress).
    act_recovery_attempts: usize = 0,
    last_agent_message: ?[]const u8 = null,
    last_turn_outcome: proto.TurnOutcome = .completed,
    current_act_attempt: usize = 1,
    /// History length at the start of the active Act (before any retry attempt).
    act_history_checkpoint: usize = 0,
    /// Idempotency guard for "exactly one terminal journal event per act".
    /// Interrupt handling has three entry points (the `error.Interrupted` path via
    /// `handleInterruptedActError`, and two `.cancel` transitions in `step.zig`);
    /// this keeps the journalling idempotent so an act never gets two terminal
    /// events, and never gets zero (issue #30).
    act_terminal: ?usize = null,
    last_recovery_class: ?proto.RecoveryClass = null,
    last_failure_reason: ?proto.FailureReason = null,
    last_act_usage: ?journal_mod.DeltaUsage = null,
    last_act_context_tokens: ?usize = null,
    /// Measured `usage.input_tokens` of the most recent backend response. The
    /// Layer 1 clearing trigger reads this instead of estimating, because the
    /// provider already told us the exact size of the working set (§5.1).
    last_measured_input_tokens: u64 = 0,
    /// Cumulative tokens Layer 1 clearing has freed in this session (for /context).
    clearing_tokens_freed: u64 = 0,
    /// Number of clearing passes that actually rewrote the working set.
    clearing_passes: usize = 0,
    /// Layer 2: total oversized tool results shrunk this session + tokens freed.
    micro_compact_shrunk: usize = 0,
    micro_compact_tokens_freed: u64 = 0,
    /// Layer 3 compaction breaker + counters (layered context proposal §7.5).
    compaction_state: history_mod.compaction.State = .{},
    /// Layer 4: how many `memory_write` calls this session has persisted.
    memory_writes_this_session: usize = 0,
    /// LLM generation wall-clock for the current act (ms). Reported in the
    /// act_completed delta so latency needs no event-pairing on read.
    last_act_gen_ms: u64 = 0,
    /// Timestamp of the current act's `act_started`, so the delta can carry it
    /// (RFC 002 2.A.4). 0 when unknown.
    last_act_started_ms: i64 = 0,
    /// Tool execution wall-clock for the current act (ms).
    last_act_exec_ms: u64 = 0,
    /// 0-based ordinal of the turn currently executing (journal attribution).
    turn_index: usize = 0,
    /// Tool invocations already recorded in the current act (tool_completed seq).
    tool_seq_this_act: usize = 0,

    current_user_request: ?[]const u8 = null,

    /// Detached end-of-turn memory-extraction worker ("async" mode).
    /// Joined in deinit so shutdown never races an in-flight extraction.
    extraction_thread: ?std.Thread = null,
    /// Optional session JSON path for per-act atomic checkpoints (ISSUE-02).
    session_path: ?[]const u8 = null,

    /// Execution mode reported in `session_started` telemetry (ISSUE-09).
    session_mode: SessionMode = .repl,

    /// 3-Thread Coordinator & State Monitor
    coordinator: *act_queue.ActCoordinator,
    pub const ToolCallRecord = struct {
        name: []u8,
        args_hash: u64,
    };

    /// Cached result of a previously executed read-only tool call (per turn).
    pub const ToolCacheEntry = struct {
        name: []u8,
        args_hash: u64,
        result: []u8,
    };

    pub const Error = error{
        LLMAuthenticationError,
        LLMClientError,
        LLMRateLimitExceeded,
        LLMProviderUnavailable,
        LLMMalformedJsonOutput,
        LLMContextWindowExceeded,
        ActRetryExhausted,
        UnknownStopReason,
        UserCancelled,
    };

    /// Initializes backend based on configuration priority order and applies reasoning effort.
    fn initBackend(alloc: Allocator, config: *const config_mod.Config) Backend {
        // PSEUDOCODE:
        // 1. Initialize AdaptiveClient based on URL or provider key
        // 2. Apply reasoning effort and thinking budget if enabled
        const client = blk: {
            if (config.openai_compat_url) |url| {
                if (!utils.isSubagent()) main.stderrPrint("[agent] Backend: Adaptive Provider @ {s} ({s})\n", .{ url, config.openai_compat_model });
                const proto_mode: provider.WireProtocol = switch (config.openai_protocol) {
                    .auto => .auto,
                    .chat_completions => .chat_completions,
                    .responses => .responses,
                    .messages => .messages,
                    .decisions => .decisions,
                };
                var c = adaptive_mod.Client.initWithProvider(
                    alloc,
                    url,
                    config.openai_compat_key orelse "",
                    config.openai_compat_api_header,
                    config.openai_compat_model,
                    config.max_tokens,
                    proto_mode,
                    config.openai_provider,
                );
                if (config.openai_provider_js) |src| {
                    c.provider_js_list = &.{src};
                }
                break :blk c;
            }
            if (config.anthropic_key) |key| {
                if (!utils.isSubagent()) main.stderrPrint("[agent] Backend: Adaptive Provider @ Anthropic Messages ({s})\n", .{config.claude_model});
                break :blk adaptive_mod.Client.init(
                    alloc,
                    "https://api.anthropic.com/v1",
                    key,
                    "x-api-key",
                    config.claude_model,
                    config.max_tokens,
                    .messages,
                );
            }
            if (!utils.isSubagent()) main.stderrPrint("[agent] Backend: Adaptive Provider @ {s} ({s})\n", .{ config.ollama_url, config.ollama_model });
            break :blk adaptive_mod.Client.init(
                alloc,
                config.ollama_url,
                "",
                "Authorization",
                config.ollama_model,
                config.max_tokens,
                .chat_completions,
            );
        };

        var backend: Backend = .{ .client = client };
        if (!config.reasoning_effort_disabled) {
            backend.setReasoningEffort(config.reasoning_effort);
            backend.setThinkingBudget(config.thinking_budget_tokens);
        }
        return backend;
    }

    /// Configures tool execution policy and native image input limits.
    fn initMediaAndTools(config: *const config_mod.Config) void {
        // PSEUDOCODE: Set tool policies, deferred loading, and native image input bounds.
        tools_mod.setPolicy(config.tool_allowlist, config.tool_blocklist);
        tools_mod.setImageInputConfig(
            config.image_input_enabled,
            config.image_input_max_bytes,
            config.image_input_max_per_turn,
        );
        tools_mod.setDeferredToolsEnabled(config.deferred_tool_loading);
    }

    /// Initializes procedural graph store if enabled for the active project.
    fn initPGraphStore(alloc: Allocator, io: std.Io, config: *const config_mod.Config, home_dir: []const u8) ?*graph_store_mod.PGraphStore {
        // PSEUDOCODE: Hash cwd, resolve memory path, allocate and initialize PGraphStore
        if (!config.memact_pg_enabled) return null;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cur_cwd = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |ptr| std.mem.sliceTo(ptr, 0) else ".";
        const prj_hash = std.hash.Fnv1a_64.hash(cur_cwd);

        var mem_path_buf: [512]u8 = undefined;
        // PSEUDOCODE: Prefer explicit memory_dir; MINI_HOME is the config root, so
        // append "/memory" to it; last resort is "<HOME>/.mini/memory".
        const mem_base: []const u8 = blk: {
            if (config.memory_dir) |md| break :blk md;
            if (utils.getEnvSlice("MINI_HOME")) |mh| break :blk std.fmt.bufPrint(&mem_path_buf, "{s}/memory", .{mh}) catch ".mini/memory";
            break :blk std.fmt.bufPrint(&mem_path_buf, "{s}/.mini/memory", .{home_dir}) catch ".mini/memory";
        };
        const prj_mem_dir = std.fmt.allocPrint(alloc, "{s}/{x}", .{ mem_base, prj_hash }) catch return null;
        defer alloc.free(prj_mem_dir);

        const store = alloc.create(graph_store_mod.PGraphStore) catch return null;
        if (graph_store_mod.PGraphStore.init(alloc, io, prj_mem_dir)) |val| {
            store.* = val;
            store.auto_populate = config.memact_pg_auto_populate;
            store.loadIndex(io) catch |e| {
                main.stderrPrint("[agent] Warning: Failed to load PGraph index: {s}\n", .{@errorName(e)});
            };
            return store;
        } else |e| {
            main.stderrPrint("[agent] Warning: Failed to init PGraphStore: {s}\n", .{@errorName(e)});
            alloc.destroy(store);
            return null;
        }
    }

    /// Initializes semantic/episodic memory store for the active project.
    fn initMemoryStore(alloc: Allocator, io: std.Io, config: *const config_mod.Config, home_dir: []const u8) ?*store_mod.MemoryStore {
        // PSEUDOCODE: Hash cwd, resolve memory path, allocate and initialize MemoryStore
        if (!config.memact_enabled) return null;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cur_cwd = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |ptr| std.mem.sliceTo(ptr, 0) else ".";
        const prj_hash = std.hash.Fnv1a_64.hash(cur_cwd);

        var mem_path_buf: [512]u8 = undefined;
        // PSEUDOCODE: Prefer explicit memory_dir; MINI_HOME is the config root, so
        // append "/memory" to it; last resort is "<HOME>/.mini/memory".
        const mem_base: []const u8 = blk: {
            if (config.memory_dir) |md| break :blk md;
            if (utils.getEnvSlice("MINI_HOME")) |mh| break :blk std.fmt.bufPrint(&mem_path_buf, "{s}/memory", .{mh}) catch ".mini/memory";
            break :blk std.fmt.bufPrint(&mem_path_buf, "{s}/.mini/memory", .{home_dir}) catch ".mini/memory";
        };
        const prj_mem_dir = std.fmt.allocPrint(alloc, "{s}/{x}", .{ mem_base, prj_hash }) catch return null;
        defer alloc.free(prj_mem_dir);

        const store = alloc.create(store_mod.MemoryStore) catch return null;
        if (store_mod.MemoryStore.init(alloc, io, prj_mem_dir)) |val| {
            store.* = val;
            // Load index eagerly to fail fast; entries are re-loaded on demand
            // in injectSemanticMemory — free them here to avoid leaking.
            if (store.loadIndex(io)) |entries| {
                store_mod.MemoryStore.freeEntries(alloc, entries);
            } else |e| {
                main.stderrPrint("[agent] Warning: Failed to load Memory index: {s}\n", .{@errorName(e)});
            }
            return store;
        } else |e| {
            main.stderrPrint("[agent] Warning: Failed to init MemoryStore: {s}\n", .{@errorName(e)});
            alloc.destroy(store);
            return null;
        }
    }

    /// Initializes AgentLoop from config.
    /// Selects backend based on config priority order.
    pub fn init(alloc: Allocator, io: std.Io, config: *const config_mod.Config) !AgentLoop {
        // PSEUDOCODE:
        // 1. Initialize CodeAct engine and backend
        // 2. Configure tool policy, CAS, act logger, PGraph, and coordinator
        // 3. Assemble and return AgentLoop
        const engine = try quickjs.Engine.init(alloc, io);
        errdefer engine.deinit();

        const backend = initBackend(alloc, config);
        initMediaAndTools(config);

        var path_buf: [256]u8 = undefined;
        const home_dir = utils.getEnvSlice("HOME") orelse ".";
        // Global state follows MINI_HOME (sandbox runs must not touch ~/.mini).
        var global_buf: [256]u8 = undefined;
        const global_dir = utils.globalStateDir(&global_buf);
        const cas_path = try std.fmt.bufPrint(&path_buf, "{s}/cas", .{global_dir});
        const cas = try cas_mod.CAS.init(alloc, io, cas_path);

        var acts_buf: [256]u8 = undefined;
        const acts_path = std.fmt.bufPrint(&acts_buf, "{s}/acts", .{global_dir}) catch "/tmp/mini_acts";
        const act_logger = act_logger_mod.ActLogger.init(alloc, io, acts_path) catch null;
        const pg_store_ptr = initPGraphStore(alloc, io, config, home_dir);
        const memory_store_ptr = initMemoryStore(alloc, io, config, home_dir);
        const coordinator = act_queue.ActCoordinator.init(alloc);

        var history = history_mod.History.init(alloc);
        history.drop_thinking = config.drop_thinking_in_history;
        history.echo_reasoning = (backend.client.profile.echo_policy == .echo_required);

        return .{
            .alloc = alloc,
            .io = io,
            .backend = backend,
            .history = history,
            .config = config,
            .engine = engine,
            .js_retry_count = 0,
            .last_act_failed = false,
            .token_estimator = tokens_mod.TokenEstimator.init(alloc),
            .cas = cas,
            .journal = null,
            .act_logger = act_logger,
            .dynamic_thinking = config.dynamic_thinking_enabled,
            .pg_store = pg_store_ptr,
            .memory_store = memory_store_ptr,
            .last_executed_tool = null,
            .recent_tools = .empty,
            .read_skills = .empty,
            .coordinator = coordinator,
            .last_generation_stop = .missing_terminal_event,
            .last_response_validity = .empty,
            .last_agent_decision = .request_continuation,
            .last_step_outcome = .final_answer,
            .response_recovery_budget = .{},
            .turn_recovery_attempts = 0,
            .act_recovery_attempts = 0,
            .last_agent_message = null,
            .last_turn_outcome = .completed,
            .current_act_attempt = 1,
            .last_recovery_class = null,
            .session_mode = if (utils.isSubagent()) .subagent else .repl,
        };
    }

    /// Kept as a no-op for call compatibility.
    pub fn syncNonInteractiveMode(self: *AgentLoop) void {
        _ = self;
    }

    /// Releases memory.
    /// If SIGTERM/SIGHUP asked us to stop, close the durable task record as
    /// `interrupted` so a later `--continue`/`--resume` can pick it up.
    ///
    /// Idempotent: a task already at a terminal status is left alone, and a
    /// process that never started a task is a no-op.
    fn closeTaskOnTermination(self: *AgentLoop) void {
        if (!signals.isTerminating()) return;
        const tm = if (self.task_mgr) |m| m else return;
        const rec = if (tm.record) |r| r else return;
        if (rec.status != .running) return;
        // Persist whatever the current act produced before closing, so the
        // resumed run does not lose work done up to the interrupt.
        tm.appendActDelta(self.io, &self.history);
        tm.finish(self.io, .interrupted);
        main.stderrPrint("\n\x1b[33m[agent] Task interrupted by system restart — resume with --continue\x1b[0m\n", .{});
    }

    pub fn deinit(self: *AgentLoop) void {
        // Close the durable task if the process is being terminated mid-act.
        //
        // Normally `finishTurn` writes the terminal task status. But SIGTERM can
        // arrive while an act is still running, so the turn never reaches that
        // code — and before this the record stayed `running` forever, making it
        // indistinguishable from a task that was actually executing. Closing it
        // as `interrupted` here is what makes `--resume`/`--continue` work after
        // a deploy.
        self.closeTaskOnTermination();
        // Join any in-flight async memory extraction before tearing down
        // shared state (backend, memory store) it may still be using.
        if (self.extraction_thread) |t| {
            t.join();
            self.extraction_thread = null;
        }
        self.coordinator.deinit();
        if (self.snapshot_tracker) |*t| {
            snapshot_mod.setTracker(null);
            t.deinit();
        }
        self.history.deinit();
        self.engine.deinit();
        self.token_estimator.deinit();
        self.cas.deinit();
        if (self.journal) |*j| j.deinit();
        // After the journal: the sink detaches itself through it. Without this
        // the Writer (and its sqlite3 handle) leaked on every exit, and the
        // journal kept a callback pointing into this soon-to-be-freed struct.
        if (self.metrics_sink) |*s| {
            s.deinit();
            self.metrics_sink = null;
        }
        if (self.task_mgr) |tm| tm.deinit();
        if (self.act_logger) |*al| al.deinit();
        if (self.last_backend_raw_error) |raw| self.alloc.free(raw);
        if (self.pg_store) |st| {
            st.deinit();
            self.alloc.destroy(st);
            self.pg_store = null;
        }
        if (self.memory_store) |ms| {
            ms.deinit();
            self.alloc.destroy(ms);
            self.memory_store = null;
        }
        if (self.last_executed_tool) |t| {
            self.alloc.free(t);
            self.last_executed_tool = null;
        }
        if (self.memact_expansion_cache) |c| self.alloc.free(c);
        if (self.memact_expansion_cache_key) |k| self.alloc.free(k);
        for (self.recent_tools.items) |t| {
            self.alloc.free(t);
        }
        self.recent_tools.deinit(self.alloc);
        // PSEUDOCODE:
        // 1. Free each skill name slice tracked during this session
        // 2. Deinitialize the read_skills unmanaged list
        for (self.read_skills.items) |s| {
            self.alloc.free(s);
        }
        self.read_skills.deinit(self.alloc);
        self.deinitTurnToolRecords();
        if (self.last_agent_message) |msg| {
            self.alloc.free(msg);
            self.last_agent_message = null;
        }
        if (self.last_stop_reason) |sr| {
            self.alloc.free(sr);
            self.last_stop_reason = null;
        }
    }

    const agent_loop_monitor = @import("loop_monitor.zig");
    pub const isReadOnlyTool = agent_loop_monitor.isReadOnlyTool;
    pub const isMutatingTool = agent_loop_monitor.isMutatingTool;
    pub const isExploratoryToolCall = agent_loop_monitor.isExploratoryToolCall;
    pub const isMutatingShellCommand = agent_loop_monitor.isMutatingShellCommand;
    pub const recordLoopGuardToolCall = agent_loop_monitor.recordLoopGuardToolCall;
    pub const LoopGuardNotice = agent_loop_monitor.LoopGuardNotice;
    pub const clearTurnToolRecords = agent_loop_monitor.clearTurnToolRecords;
    pub const deinitTurnToolRecords = agent_loop_monitor.deinitTurnToolRecords;
    pub const clearToolCache = agent_loop_monitor.clearToolCache;
    pub const fuzzyArgsHash = agent_loop_monitor.fuzzyArgsHash;
    pub const lookupToolCache = agent_loop_monitor.lookupToolCache;
    pub const storeToolCache = agent_loop_monitor.storeToolCache;

    /// Saves the latest backend error context for subsequent journal recordError.
    /// Dupes raw response (since response is deinitialized before error bubbles up to processInput).
    pub fn setLastErrorContext(self: *AgentLoop, http_code: u32, raw: ?[]const u8) void {
        self.last_backend_http_code = http_code;
        if (self.last_backend_raw_error) |old| self.alloc.free(old);
        self.last_backend_raw_error = null;
        if (raw) |r| {
            self.last_backend_raw_error = self.alloc.dupe(
                u8,
                proto.boundedResponseSnippet(r),
            ) catch null;
        }
    }

    /// Resets the captured HTTP error context. Called at the start of every
    /// backend attempt so that a *transport* failure (which never sets a status
    /// code) is not mis-attributed to a previous request's 429/400 body.
    fn clearLastErrorContext(self: *AgentLoop) void {
        self.last_backend_http_code = 0;
        if (self.last_backend_raw_error) |old| {
            self.alloc.free(old);
            self.last_backend_raw_error = null;
        }
    }

    /// Prints full raw error response content from AI backend (if any) via TurnRenderer.
    pub fn printRawBackendResponse(raw_opt: ?[]const u8, http_code: u32) void {
        if (main.ui_repl.current_renderer) |r| {
            r.showBackendError(http_code, raw_opt);
        } else {
            var dummy = chat_stream.TurnRenderer.init(std.heap.page_allocator, main.getIo());
            dummy.showBackendError(http_code, raw_opt);
        }
    }

    /// In-place countdown timer for retries on the same line (with Braille spinner) via TurnRenderer.
    /// Supports immediate interruption upon receiving Ctrl+C.
    pub fn waitWithInplaceCountdownLabeled(self: *AgentLoop, backoff_s: u64, attempt: usize, max_attempts: usize, reason: []const u8) !void {
        if (main.ui_repl.current_renderer) |r| {
            try r.waitRetryCountdownLabeled(self.io, backoff_s, attempt, max_attempts, reason);
        } else {
            var dummy = chat_stream.TurnRenderer.init(std.heap.page_allocator, self.io);
            try dummy.waitRetryCountdownLabeled(self.io, backoff_s, attempt, max_attempts, reason);
        }
    }

    pub fn waitWithInplaceCountdown(self: *AgentLoop, backoff_s: u64, attempt: usize, max_attempts: usize) !void {
        try self.waitWithInplaceCountdownLabeled(backoff_s, attempt, max_attempts, "Rate limit / 503");
    }

    const agent_step = @import("step.zig");
    pub const StepResult = agent_step.StepResult;
    pub const executeStep = agent_step.executeStep;

    const agent_turn = @import("turn.zig");
    pub const executeTurnWorker = agent_turn.executeTurnWorker;

    const ResponseBlocksSummary = struct {
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
    };

    fn collectResponseBlocks(
        alloc: Allocator,
        content: []const proto.ContentBlock,
        tool_calls: *std.ArrayListUnmanaged(proto.ToolUse),
    ) ResponseBlocksSummary {
        var summary = ResponseBlocksSummary{};
        for (content) |block| {
            switch (block) {
                .text => |t| summary.text = t,
                .thinking => |th| summary.thinking = th.thinking,
                .tool_use => |tu| tool_calls.append(alloc, tu) catch {},
                else => {},
            }
        }
        return summary;
    }

    fn collectSnapshots(
        alloc: Allocator,
        tracker: ?snapshot_mod.SnapshotTracker,
        list: *std.ArrayListUnmanaged(act_logger_mod.ActSnapshotInfo),
    ) void {
        const t = tracker orelse return;
        for (t.tracked.items) |tf| {
            list.append(alloc, .{
                .path = tf.path,
                .previous_content_hash = tf.previous_content_hash,
            }) catch {};
        }
    }

    pub fn logActDebug(
        self: *AgentLoop,
        act_id: usize,
        input_msgs_count: usize,
        tool_defs: []const proto.ToolDefinition,
        response: *const proto.Response,
        js_code_opt: ?[]const u8,
        exec_info: act_logger_mod.ActExecutionInfo,
    ) void {
        const logger = if (self.act_logger != null) &self.act_logger.? else return;

        const msgs = self.history.messages();
        const safe_count = @min(input_msgs_count, msgs.len);
        const input_msgs = msgs[0..safe_count];

        var tool_calls_list = std.ArrayListUnmanaged(proto.ToolUse).empty;
        defer tool_calls_list.deinit(self.alloc);
        const summary = collectResponseBlocks(self.alloc, response.content.items, &tool_calls_list);

        var snapshots_list = std.ArrayListUnmanaged(act_logger_mod.ActSnapshotInfo).empty;
        defer snapshots_list.deinit(self.alloc);
        collectSnapshots(self.alloc, self.snapshot_tracker, &snapshots_list);

        const normalized_stop = @tagName(response.getGenerationStop());
        if (self.last_stop_reason) |old| self.alloc.free(old);
        self.last_stop_reason = self.alloc.dupe(u8, normalized_stop) catch null;
        const pid: u32 = @intCast(std.c.getpid());
        logger.logAct(self.io, .{
            .session_pid = pid,
            .act_id = act_id,
            .timestamp = utils.milliTimestamp(),
            .backend_name = self.backend.name(),
            .backend_model = self.backend.model(),
            .system_prompt = self.config.system_prompt,
            .messages_count = input_msgs.len,
            .input_messages = input_msgs,
            .tool_definitions = tool_defs,
            .llm_response = .{
                .http_code = response.http_code,
                .stop_reason = normalized_stop,
                .generation_stop = @tagName(self.last_generation_stop),
                .response_validity = @tagName(self.last_response_validity),
                .agent_decision = @tagName(self.last_agent_decision),
                .recovery_class = if (self.last_recovery_class) |class| @tagName(class) else null,
                .attempt = self.current_act_attempt,
                .text = summary.text,
                .thinking = summary.thinking,
                .js_code = js_code_opt,
                .tool_calls = if (tool_calls_list.items.len > 0) tool_calls_list.items else null,
                .usage = response.usage,
                .raw_debug_info = response.raw_debug_info,
                .request_body = response.request_body,
            },
            .execution = exec_info,
            .snapshots = snapshots_list.items,
        }) catch {};
    }

    /// Record that a skill's content was read this session so the
    /// post-compaction reinject block can restate it. `skills` (operation=detail)
    /// and `file_read` of a SKILL.md path are the two signals.
    fn recordSkillLoaded(self: *AgentLoop, tool_name: []const u8, input_json: ?[]const u8) void {
        if (std.mem.eql(u8, tool_name, "skills")) {
            const op = json_mod.findString(input_json orelse "", "operation") orelse return;
            if (!std.mem.eql(u8, op, "detail")) return;
            if (json_mod.findString(input_json orelse "", "name")) |skill_name| {
                self.trackSkillName(skill_name);
            }
        } else if (std.mem.eql(u8, tool_name, "file_read") or std.mem.eql(u8, tool_name, "read_file")) {
            const path = json_mod.findString(input_json orelse "", "path") orelse return;
            if (skillNameFromSkillPath(path)) |skill_name| {
                self.trackSkillName(skill_name);
            }
        }
    }

    /// Deduplicate + append a skill name to read_skills.
    fn trackSkillName(self: *AgentLoop, name: []const u8) void {
        for (self.read_skills.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        if (self.alloc.dupe(u8, name)) |owned| {
            self.read_skills.append(self.alloc, owned) catch self.alloc.free(owned);
        } else |_| {}
        // Telemetry — a skill was read into the conversation.
        if (self.journal) |*j| {
            j.recordEvent(self.io, 0, .skill_loaded, name) catch {};
        }
    }

    pub fn onToolCompleted(self: *AgentLoop, tool_name: []const u8, input_json: ?[]const u8, is_error: bool) void {
        if (self.pg_store) |pg| {
            if (self.last_executed_tool) |prev_tool| {
                pg.recordTransition(self.io, prev_tool, tool_name) catch {};
            }
        }
        self.recordSkillLoaded(tool_name, input_json);

        if (self.last_executed_tool) |old_t| {
            self.alloc.free(old_t);
            self.last_executed_tool = null;
        }
        self.last_executed_tool = self.alloc.dupe(u8, tool_name) catch null;

        if (self.recent_tools.items.len >= self.config.memact_pg_w) {
            const oldest = self.recent_tools.orderedRemove(0);
            self.alloc.free(oldest);
        }
        if (self.alloc.dupe(u8, tool_name)) |dup_t| {
            self.recent_tools.append(self.alloc, dup_t) catch {
                self.alloc.free(dup_t);
            };
        } else |_| {}

        self.last_act_failed = is_error;
        const args_hash: u64 = if (input_json) |ij|
            std.hash.Wyhash.hash(0, std.mem.trim(u8, ij, " \t\r\n"))
        else
            0;

        self.coordinator.recordToolExecution(
            tool_name,
            args_hash,
            isReadOnlyTool(tool_name),
        );
    }

    /// `text_cb`: invoked with each text chunk as AI streams.
    pub fn processInput(
        self: *AgentLoop,
        user_text: []const u8,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
    ) !proto.TurnResult {
        return self.processInputWithImages(user_text, &.{}, text_cb, think_cb);
    }

    const TurnWorkerContext = struct {
        agent: *AgentLoop,
        user_text: []const u8,
        images: []const proto.ImageBlock,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
        result: anyerror!proto.TurnResult = error.Unexpected,
    };

    fn turnWorkerThreadEntry(ctx: *TurnWorkerContext) void {
        ctx.result = ctx.agent.executeTurnWorker(
            ctx.user_text,
            ctx.images,
            ctx.text_cb,
            ctx.think_cb,
        );
    }

    /// Process user input with optional attached image blocks.
    pub fn processInputWithImages(
        self: *AgentLoop,
        user_text: []const u8,
        images: []const proto.ImageBlock,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
    ) !proto.TurnResult {
        self.coordinator.resetTurn();
        defer self.coordinator.notifyTurnComplete();

        // If inside subagent thread or child execution: execute directly
        if (utils.isSubagent()) {
            return self.executeTurnWorker(user_text, images, text_cb, think_cb);
        }

        var ctx = TurnWorkerContext{
            .agent = self,
            .user_text = user_text,
            .images = images,
            .text_cb = text_cb,
            .think_cb = think_cb,
        };

        const worker_thread = try std.Thread.spawn(.{}, turnWorkerThreadEntry, .{&ctx});
        worker_thread.join();

        return ctx.result;
    }

    /// Clears conversation history (starts new conversation).
    pub fn clearHistory(self: *AgentLoop) void {
        // PSEUDOCODE:
        // 1. Clear history messages
        // 2. Free and clear tracked skill names from previous conversation
        self.history.clear();
        for (self.read_skills.items) |s| {
            self.alloc.free(s);
        }
        self.read_skills.clearRetainingCapacity();
    }

    /// Switches backend at runtime.
    pub fn switchBackend(self: *AgentLoop, backend_name: []const u8, model_override: ?[]const u8) void {
        const cfg = self.config;

        if (std.mem.eql(u8, backend_name, "claude") or std.mem.eql(u8, backend_name, "messages") or std.mem.eql(u8, backend_name, "message")) {
            const key = cfg.anthropic_key orelse cfg.openai_compat_key orelse "";
            self.backend = .{
                .client = adaptive_mod.Client.init(
                    self.alloc,
                    "https://api.anthropic.com/v1",
                    key,
                    "x-api-key",
                    model_override orelse cfg.claude_model,
                    cfg.max_tokens,
                    .messages,
                ),
            };
        } else if (std.mem.eql(u8, backend_name, "ollama")) {
            self.backend = .{
                .client = adaptive_mod.Client.init(
                    self.alloc,
                    cfg.ollama_url,
                    "",
                    "Authorization",
                    model_override orelse cfg.ollama_model,
                    cfg.max_tokens,
                    .chat_completions,
                ),
            };
        } else {
            const url = cfg.openai_compat_url orelse "http://127.0.0.1:8000/v1";
            const proto_mode: provider.WireProtocol = switch (cfg.openai_protocol) {
                .auto => .auto,
                .chat_completions => .chat_completions,
                .responses => .responses,
                .messages => .messages,
                .decisions => .decisions,
            };
            var client = adaptive_mod.Client.initWithProvider(
                self.alloc,
                url,
                cfg.openai_compat_key orelse "",
                cfg.openai_compat_api_header,
                model_override orelse cfg.openai_compat_model,
                cfg.max_tokens,
                proto_mode,
                cfg.openai_provider,
            );
            if (cfg.openai_provider_js) |src| {
                client.provider_js_list = &.{src};
            }
            self.backend = .{ .client = client };
        }

        main.stderrPrint("[agent] Switched to {s} ({s})\n", .{ self.backend.name(), self.backend.model() });
    }

    /// Set protocol mode at runtime (auto | chat_completions | responses | messages | decisions).
    pub fn setProtocol(self: *AgentLoop, mode_str: []const u8) void {
        const mode: provider.WireProtocol = provider.WireProtocol.fromString(mode_str) orelse .auto;
        self.backend.client.protocol_mode = mode;
        self.backend.client.cached_protocol = null; // clear cached negotiation so new mode takes effect immediately
        main.stderrPrint("[agent] Protocol set to: {s}\n", .{@tagName(mode)});
    }

    /// Toggle dynamic thinking governor at runtime.
    pub fn setDynamicThinking(self: *AgentLoop, enabled: bool) void {
        self.dynamic_thinking = enabled;
        main.stderrPrint("[agent] Dynamic thinking: {s}\n", .{if (enabled) "enabled" else "disabled"});
    }

    /// Set reasoning effort at runtime ("auto" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max" | "none").
    // PSEUDOCODE:
    // 1. "auto" clears runtime_reasoning_effort, sets runtime_reasoning_auto=true, and re-enables dynamic thinking.
    // 2. Explicit tier sets runtime_reasoning_effort so selectReasoningEffort keeps it pinned without mutating config.
    // 3. Invalid strings print choices without mutating state.
    pub fn setReasoningEffort(self: *AgentLoop, effort: []const u8) void {
        if (std.mem.eql(u8, effort, "auto")) {
            self.runtime_reasoning_auto = true;
            self.runtime_reasoning_effort = null;
            self.dynamic_thinking = true;
            self.last_effort = null;
            self.backend.setReasoningEffort(null);
            main.stderrPrint("[agent] Reasoning effort set to: auto (dynamic thinking enabled)\n", .{});
        } else if (std.mem.eql(u8, effort, "minimal")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "minimal";
            self.last_effort = "minimal";
            self.backend.setReasoningEffort("minimal");
            main.stderrPrint("[agent] Reasoning effort set to: minimal\n", .{});
        } else if (std.mem.eql(u8, effort, "low")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "low";
            self.last_effort = "low";
            self.backend.setReasoningEffort("low");
            main.stderrPrint("[agent] Reasoning effort set to: low\n", .{});
        } else if (std.mem.eql(u8, effort, "medium") or std.mem.eql(u8, effort, "med")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "medium";
            self.last_effort = "medium";
            self.backend.setReasoningEffort("medium");
            main.stderrPrint("[agent] Reasoning effort set to: medium\n", .{});
        } else if (std.mem.eql(u8, effort, "high")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "high";
            self.last_effort = "high";
            self.backend.setReasoningEffort("high");
            main.stderrPrint("[agent] Reasoning effort set to: high\n", .{});
        } else if (std.mem.eql(u8, effort, "xhigh")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "xhigh";
            self.last_effort = "xhigh";
            self.backend.setReasoningEffort("xhigh");
            main.stderrPrint("[agent] Reasoning effort set to: xhigh\n", .{});
        } else if (std.mem.eql(u8, effort, "max")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "max";
            self.last_effort = "max";
            self.backend.setReasoningEffort("max");
            main.stderrPrint("[agent] Reasoning effort set to: max\n", .{});
        } else if (std.mem.eql(u8, effort, "none") or std.mem.eql(u8, effort, "off")) {
            self.runtime_reasoning_auto = false;
            self.runtime_reasoning_effort = "none";
            self.last_effort = "none";
            self.backend.setReasoningEffort("none");
            main.stderrPrint("[agent] Reasoning effort set to: none\n", .{});
        } else {
            main.stderrPrint("[agent] Invalid reasoning effort: {s}. Choices: auto, minimal, low, medium, high, xhigh, max, none\n", .{effort});
        }
    }

    // -----------------------------------------------------------------------
    // Internal
    // -----------------------------------------------------------------------

    fn handleBackendSendError(self: *AgentLoop, act_id: usize, e: anyerror) anyerror {
        if (e == error.Interrupted or signals.isInterrupted()) {
            return error.Interrupted;
        }
        if (main.ui_repl.current_renderer) |r| {
            r.stopWaiting();
            if (r.is_thinking) r.endThinking();
            r.ensureNewline();
        }
        if (self.journal) |*j| {
            const desc = std.fmt.allocPrint(
                self.alloc,
                "{s} backend error ({s})",
                .{ self.backend.name(), @errorName(e) },
            ) catch "Backend error";
            defer self.alloc.free(desc);
            j.recordError(self.io, act_id, .llm_provider_error, desc, .{
                .backend = self.backend.name(),
                .model = self.backend.model(),
                .error_name = @errorName(e),
                .http_code = self.last_backend_http_code,
                .attempt = self.current_act_attempt,
                .raw_snippet = self.last_backend_raw_error,
            }) catch {};
        }
        return e;
    }

    /// LLM query expansion (Path B). Stateless keyword
    /// expansion of the retrieval query; returns null when expansion fails or
    /// yields nothing (graceful degrade — Path A stands alone). Results are
    /// cached per user request in `memact_expansion_cache`.
    fn expandMemActQuery(self: *AgentLoop, alloc: Allocator, query: []const u8) !?[]u8 {
        // PSEUDOCODE:
        // 1. Serve the cache when the query is unchanged.
        // 2. Build a stateless expansion request (user message only).
        // 3. Call backend directly (bypass sendToBackend -> avoids recursion
        //    into injectSemanticMemory).
        // 4. Parse at most 12 keyword lines; store in cache; return text.
        if (self.memact_expansion_cache) |cached| {
            if (self.memact_expansion_cache_key) |key| {
                if (std.mem.eql(u8, key, query)) return cached;
            }
        }

        const expansion_system_prompt = prompts_mod.memact_expansion_system_prompt;

        var msg_blocks = try alloc.alloc(proto.ContentBlock, 1);
        errdefer {
            alloc.free(msg_blocks[0].text);
            alloc.free(msg_blocks);
        }
        msg_blocks[0] = .{ .text = try alloc.dupe(u8, query) };
        const user_msg = proto.Message{ .role = .user, .content = msg_blocks };

        var resp = self.backend.send(expansion_system_prompt, &.{user_msg}, &[_]proto.ToolDefinition{}, null, null) catch {
            // Graceful degrade: Path A results stand alone.
            alloc.free(msg_blocks[0].text);
            alloc.free(msg_blocks);
            return null;
        };
        defer resp.deinit();
        alloc.free(msg_blocks[0].text);
        alloc.free(msg_blocks);

        // Collect response text blocks.
        var response_text = ArrayList(u8).empty;
        defer response_text.deinit(alloc);
        for (resp.content.items) |block| {
            if (block == .text) try response_text.appendSlice(alloc, block.text);
        }

        // Keep at most 12 keyword lines (latency/cost cap).
        var keyword_buf = ArrayList(u8).empty;
        defer keyword_buf.deinit(alloc);
        var line_count: u32 = 0;
        var it = std.mem.splitScalar(u8, response_text.items, '\n');
        while (it.next()) |line| {
            if (line_count >= 12) break;
            line_count += 1;
            const keyword = std.mem.trim(u8, line, " \t\r-");
            if (keyword.len == 0) continue;
            if (keyword_buf.items.len > 0) try keyword_buf.append(alloc, ' ');
            try keyword_buf.appendSlice(alloc, keyword);
        }

        const keywords_text = try keyword_buf.toOwnedSlice(alloc);
        if (keywords_text.len == 0) {
            alloc.free(keywords_text);
            return null;
        }

        // Update cache (replacing any stale entry).
        if (self.memact_expansion_cache) |old| alloc.free(old);
        self.memact_expansion_cache = keywords_text;
        if (self.memact_expansion_cache_key) |old_key| alloc.free(old_key);
        self.memact_expansion_cache_key = try alloc.dupe(u8, query);

        return keywords_text;
    }

    /// End-of-turn LLM extraction of durable facts/lessons
    /// into the declarative store (`semantic` / `project_state` records with
    /// meaningful self-reported confidence). Wired from `executeTurnWorker` when
    /// `memact_extract != "off"`. No-op on failure (extraction must never
    /// break the turn outcome).
    ///
    /// Dispatch modes (config `memact_extract`):
    /// - "off":   skip entirely.
    /// - "sync":  run inline before the turn result is returned (blocking).
    /// - "async": (default) build the extraction prompt inline, then run the
    ///   backend call + store append on a detached background thread so the
    ///   turn completes immediately after the final answer. The thread is
    ///   joined in `deinit` so shutdown never races an in-flight extraction.
    pub fn maybeExtractMemories(self: *AgentLoop) !void {
        // PSEUDOCODE:
        // 1. Guards: memory store present, memact enabled, extract mode not "off",
        //    completed/stalled outcome only (failed turns produce no lessons).
        // 2. Build extraction request: user request + recent tools + final message.
        // 3. "sync" -> run inline; "async" (default) -> dispatch to a detached
        //    worker thread and return immediately (no turn-completion delay).
        // 4. Worker parses JSON array of {content, keywords, type, confidence}
        //    and appends eligible records to the store (cap 5, content >= 20 chars).
        if (self.memory_store == null) return;
        if (!self.config.memact_enabled) return;
        if (std.mem.eql(u8, self.config.memact_extract, "off")) return;
        if (signals.isTerminating() or signals.isInterrupted()) return;
        if (self.last_turn_outcome != .completed and self.last_turn_outcome != .stalled) return;

        var prompt = ArrayList(u8).empty;
        defer prompt.deinit(self.alloc);
        try prompt.appendSlice(self.alloc, prompts_mod.memact_extraction_user_prompt_head);
        if (self.current_user_request) |req| try prompt.appendSlice(self.alloc, req);
        try prompt.appendSlice(self.alloc, prompts_mod.memact_extraction_tools_header);
        for (self.recent_tools.items) |t| {
            try prompt.appendSlice(self.alloc, "- ");
            try prompt.appendSlice(self.alloc, t);
            try prompt.appendSlice(self.alloc, "\n");
        }
        if (self.last_agent_message) |msg| {
            try prompt.appendSlice(self.alloc, prompts_mod.memact_extraction_response_header);
            const tail = if (msg.len > 400) msg[msg.len - 400 ..] else msg;
            try prompt.appendSlice(self.alloc, tail);
        }

        // Provide the newest active project_state records (up to 12) so the extractor
        // can emit valid `supersedes` IDs when a direction is updated or rejected,
        // and avoid duplicating existing state.
        if (self.memory_store) |ms| {
            const existing_entries_opt = ms.loadIndex(self.io) catch null;
            defer if (existing_entries_opt) |e| store_mod.MemoryStore.freeEntries(self.alloc, e);
            const existing_entries: []const store_mod.MemoryEntry = existing_entries_opt orelse &.{};

            var state_indices: [12]usize = undefined;
            var state_count: usize = 0;
            var idx = existing_entries.len;
            while (idx > 0 and state_count < state_indices.len) {
                idx -= 1;
                if (std.mem.eql(u8, existing_entries[idx].type, "project_state")) {
                    state_indices[state_count] = idx;
                    state_count += 1;
                }
            }
            if (state_count > 0) {
                try prompt.appendSlice(
                    self.alloc,
                    prompts_mod.memact_extraction_existing_states_header,
                );
                for (state_indices[0..state_count]) |entry_idx| {
                    const e = existing_entries[entry_idx];
                    try prompt.appendSlice(self.alloc, "- [id=");
                    try prompt.appendSlice(self.alloc, e.id);
                    try prompt.appendSlice(self.alloc, "] ");
                    try prompt.appendSlice(self.alloc, utf8Prefix(e.content, 240));
                    try prompt.appendSlice(self.alloc, "\n");
                }
            }
        }
        const request_text = prompt.toOwnedSlice(self.alloc) catch return;

        const extraction_system_prompt = prompts_mod.memact_extraction_system_prompt;

        const sync_mode = std.mem.eql(u8, self.config.memact_extract, "sync");
        if (sync_mode) {
            self.runMemoryExtraction(extraction_system_prompt, request_text) catch {};
            self.alloc.free(request_text);
            return;
        }

        // Async mode (default): hand the prompt to a detached worker thread.
        // The thread joins on deinit, so it never outlives the AgentLoop.
        // The prompt buffer ownership transfers to the worker.
        if (self.extraction_thread) |t| t.join();
        self.extraction_thread = null;

        const worker_ctx = self.alloc.create(ExtractionContext) catch {
            self.alloc.free(request_text);
            return;
        };
        worker_ctx.* = .{
            .agent = self,
            .system_prompt = extraction_system_prompt,
            .request_text = request_text,
        };
        self.extraction_thread = std.Thread.spawn(.{}, extractionWorkerEntry, .{worker_ctx}) catch {
            self.alloc.free(request_text);
            self.alloc.destroy(worker_ctx);
            self.extraction_thread = null;
            return;
        };
    }

    /// Self-owned context for the detached extraction worker. The prompt
    /// buffer is owned by this struct; `agent` outlives the thread (joined
    /// in `AgentLoop.deinit`).
    const ExtractionContext = struct {
        agent: *AgentLoop,
        system_prompt: []const u8,
        request_text: []u8,
    };

    fn extractionWorkerEntry(ctx: *ExtractionContext) void {
        ctx.agent.runMemoryExtraction(ctx.system_prompt, ctx.request_text) catch {};
        ctx.agent.alloc.free(ctx.request_text);
        ctx.agent.alloc.destroy(ctx);
    }

    /// Performs the extraction backend call, parses the JSON array, and
    /// appends up to 5 eligible records to the memory store. Shared by the
    /// "sync" inline path and the "async" worker thread. No-op on failure.
    /// `request_text` ownership stays with the caller.
    fn runMemoryExtraction(self: *AgentLoop, extraction_system_prompt: []const u8, request_text: []const u8) !void {
        var msg_blocks = self.alloc.alloc(proto.ContentBlock, 1) catch return;
        msg_blocks[0] = .{ .text = request_text };
        const user_msg = proto.Message{ .role = .user, .content = msg_blocks };

        // PSEUDOCODE:
        // 1. Save active reasoning effort/budget and force "low" (1024) for
        //    extraction so generating a short JSON array never stalls for 30-76s.
        // 2. Restore previous reasoning settings in defer.
        // 3. Attempt backend send; on error, free the message blocks and
        //    gracefully bail out (extraction must never break the turn).
        //    NOTE: `catch return` swallows the error, so an errdefer would
        //    not fire here — the failure path must free manually.
        // 4. On success, free the blocks explicitly after resp is owned
        //    by `defer resp.deinit()`.
        const prev_effort = self.backend.client.active_reasoning_effort;
        const prev_budget = self.backend.client.active_thinking_budget;
        if (!self.config.reasoning_effort_disabled) {
            self.backend.setReasoningEffort("low");
            self.backend.setThinkingBudget(1024);
        }
        defer {
            self.backend.setReasoningEffort(prev_effort);
            self.backend.setThinkingBudget(prev_budget);
        }

        var resp = self.backend.send(extraction_system_prompt, &.{user_msg}, &[_]proto.ToolDefinition{}, null, null) catch {
            self.alloc.free(msg_blocks);
            return;
        };
        defer resp.deinit();
        self.alloc.free(msg_blocks);

        // Collect response text.
        var response_text = ArrayList(u8).empty;
        defer response_text.deinit(self.alloc);
        for (resp.content.items) |block| {
            if (block == .text) response_text.appendSlice(self.alloc, block.text) catch return;
        }

        // Parse the JSON array (tolerate markdown code fences and surrounding prose).
        const json_text = extractJsonArraySlice(response_text.items);
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, json_text, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const arr = switch (parsed.value) {
            .array => |a| a.items,
            else => return,
        };

        // Load currently active entries so every extracted record passes through
        // `policy_mod.decide` (secret filter, exact-duplicate rejection, and
        // automatic `supersedes` linking for near-duplicates) plus validation of
        // any explicit LLM-supplied `supersedes` ID.
        const loaded_entries_opt = self.memory_store.?.loadIndex(self.io) catch null;
        defer if (loaded_entries_opt) |e| store_mod.MemoryStore.freeEntries(self.alloc, e);
        const loaded_entries: []const store_mod.MemoryEntry = loaded_entries_opt orelse &.{};

        var active_refs = ArrayList(ExistingMemoryRef).empty;
        defer active_refs.deinit(self.alloc);
        var batch_owned_bufs = ArrayList([]u8).empty;
        defer {
            for (batch_owned_bufs.items) |b| self.alloc.free(b);
            batch_owned_bufs.deinit(self.alloc);
        }
        for (loaded_entries) |e| {
            active_refs.append(self.alloc, .{ .id = e.id, .content = e.content }) catch break;
        }

        var extracted: u32 = 0;
        for (arr) |item| {
            if (extracted >= 5) break;
            const obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const content = switch (obj.get("content") orelse .null) {
                .string => |s| s,
                else => continue,
            };
            // Injection filter: reject tool-name-only rows.
            if (content.len < 20) continue;

            const requested_supersedes: ?[]const u8 = if (obj.get("supersedes")) |sv| switch (sv) {
                .string => |s| if (s.len > 0 and !std.mem.eql(u8, s, "null")) s else null,
                else => null,
            } else null;

            const cand_tokens: u64 = self.token_estimator.estimate(content);
            const action = decideExtractedMemoryAction(
                self.alloc,
                content,
                cand_tokens,
                extracted,
                requested_supersedes,
                active_refs.items,
            ) catch continue;
            const supersedes_id: ?[]const u8 = switch (action) {
                .skip => continue,
                .append => |sid| sid,
            };

            // Confidence: model self-report, clamped; banned constants are
            // replaced by the extraction prompt.
            const confidence: f32 = switch (obj.get("confidence") orelse .null) {
                .float => |f| @min(1.0, @max(0.0, @as(f32, @floatCast(f)))),
                .integer => |i| @min(1.0, @max(0.0, @as(f32, @floatFromInt(i)))),
                else => 0.5,
            };

            const mem_type: []const u8 = switch (obj.get("type") orelse .null) {
                .string => |s| if (std.mem.eql(u8, s, "project_state")) "project_state" else "semantic",
                else => "semantic",
            };

            const node_ref: ?u32 = null;

            // Keywords (optional).
            var kw_owned_list = ArrayList([]u8).empty;
            defer {
                for (kw_owned_list.items) |k| self.alloc.free(k);
                kw_owned_list.deinit(self.alloc);
            }
            if (obj.get("keywords")) |kw_val| {
                switch (kw_val) {
                    .array => |kw_arr| {
                        for (kw_arr.items) |k| {
                            if (kw_owned_list.items.len >= 4) break;
                            switch (k) {
                                .string => |s| if (s.len > 0) {
                                    const dup = self.alloc.dupe(u8, s) catch break;
                                    kw_owned_list.append(self.alloc, dup) catch {
                                        self.alloc.free(dup);
                                        break;
                                    };
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }

            const content_owned = self.alloc.dupe(u8, content) catch continue;
            defer self.alloc.free(content_owned);

            const supersedes_owned: ?[]u8 = if (supersedes_id) |sid|
                (self.alloc.dupe(u8, sid) catch continue)
            else
                null;
            defer if (supersedes_owned) |s| self.alloc.free(s);

            var entry = store_mod.MemoryEntry{
                .id = &.{},
                .ts = utils.milliTimestamp(),
                .type = mem_type,
                .content = content_owned,
                .keywords = kw_owned_list.items,
                .source_session = null,
                .confidence = confidence,
                .supersedes = supersedes_owned,
                .node_ref = node_ref,
                .access_count = 0,
                .last_access = 0,
            };
            defer if (entry.id.len > 0) self.alloc.free(entry.id);

            self.memory_store.?.append(self.io, &entry) catch continue;

            // Keep the in-memory active set in sync for subsequent items in this batch.
            if (supersedes_owned) |sup_id| {
                for (active_refs.items, 0..) |ref, ri| {
                    if (std.mem.eql(u8, ref.id, sup_id)) {
                        _ = active_refs.orderedRemove(ri);
                        break;
                    }
                }
            }
            if (self.alloc.dupe(u8, entry.id)) |id_copy| {
                batch_owned_bufs.append(self.alloc, id_copy) catch {
                    self.alloc.free(id_copy);
                    extracted += 1;
                    continue;
                };
                if (self.alloc.dupe(u8, entry.content)) |content_copy| {
                    batch_owned_bufs.append(self.alloc, content_copy) catch {
                        self.alloc.free(content_copy);
                        extracted += 1;
                        continue;
                    };
                    active_refs.append(self.alloc, .{ .id = id_copy, .content = content_copy }) catch {};
                } else |_| {}
            } else |_| {}

            extracted += 1;
        }
    }

    /// Injects top-k semantic memories into system prompt based on keyword matching.
    fn injectSemanticMemory(self: *AgentLoop, alloc: Allocator, current_prompt: []const u8) ![]u8 {
        // PSEUDOCODE:
        // 1. Load memory entries from store
        // 2. Filter entries matching keywords from current prompt/user request
        // 3. Sort by confidence * access_count, take top_k
        // 4. Append matching memories to system prompt
        if (self.memory_store == null) return alloc.dupe(u8, current_prompt);
        if (!self.config.memact_enabled) return alloc.dupe(u8, current_prompt);

        const entries = self.memory_store.?.loadIndex(self.io) catch return alloc.dupe(u8, current_prompt);
        defer store_mod.MemoryStore.freeEntries(alloc, entries);

        // Dual-path retrieval, Path A = BM25 on the original
        // query (user request; falls back to the prompt). Guarantees exact
        // lexical recall of private entities (error codes, identifiers).
        const query: []const u8 = self.current_user_request orelse current_prompt;

        // Build doc texts (content + keywords) from eligible entries.
        var doc_entries = ArrayList(*store_mod.MemoryEntry).empty;
        defer doc_entries.deinit(alloc);
        var doc_texts = ArrayList([]u8).empty;
        defer {
            for (doc_texts.items) |t| alloc.free(t);
            doc_texts.deinit(alloc);
        }

        for (entries) |*entry| {
            // Reject empty rows and short legacy episodic tool-name-only rows defensively;
            // keep concise explicit semantic/project_state facts written via memory_write.
            if (entry.content.len == 0) continue;
            if (entry.content.len < 20 and std.mem.eql(u8, entry.type, "episodic")) continue;

            var buf = ArrayList(u8).empty;
            defer buf.deinit(alloc);
            try buf.appendSlice(alloc, entry.content);
            for (entry.keywords) |kw| {
                try buf.append(alloc, ' ');
                try buf.appendSlice(alloc, kw);
            }
            try doc_entries.append(alloc, entry);
            try doc_texts.append(alloc, try buf.toOwnedSlice(alloc));
        }

        if (doc_texts.items.len == 0) return alloc.dupe(u8, current_prompt);

        var index = try bm25_mod.Index.build(alloc, doc_texts.items);
        defer index.deinit(alloc);

        // Path A: BM25 on the original query (guarantees exact lexical recall
        // of private entities).
        const ranked_a_opt = index.rank(alloc, query, doc_texts.items.len) catch null;
        defer if (ranked_a_opt) |r| alloc.free(r);
        const ranked_a: []const bm25_mod.Ranked = ranked_a_opt orelse &.{};

        // Path B: BM25 on the LLM-expanded query (semantic safety net).
        // Graceful degrade: when expansion is disabled or fails, Path A stands
        // alone (ranked_b empty -> RRF keeps Path A ranking).
        var ranked_b_opt: ?[]bm25_mod.Ranked = null;
        if (self.config.memact_expansion) {
            if (self.expandMemActQuery(alloc, query) catch null) |kw| {
                ranked_b_opt = index.rank(alloc, kw, doc_texts.items.len) catch null;
            }
        }
        defer if (ranked_b_opt) |r| alloc.free(r);
        const ranked_b: []const bm25_mod.Ranked = ranked_b_opt orelse &.{};

        const fused = try bm25_mod.rrfFuse(alloc, ranked_a, ranked_b);
        defer alloc.free(fused);

        // Apply recency decay and newer-first tie-breaking over fused BM25/RRF scores
        // so stale memories cannot outrank fresher corrections.
        var scored = ArrayList(ScoredMemory).empty;
        defer scored.deinit(alloc);
        for (fused) |f| {
            try scored.append(alloc, .{
                .entry = doc_entries.items[f.doc_index],
                .score = f.score,
                .doc_index = f.doc_index,
            });
        }
        applyRecencyDecayAndSort(scored.items, utils.milliTimestamp());

        // Take top_k and build memory block
        const top_k = @min(self.config.memact_top_k, @as(u32, @intCast(scored.items.len)));
        if (top_k == 0) return alloc.dupe(u8, current_prompt);

        var mem_buf = utils.BufWriter.init(alloc);
        defer mem_buf.deinit();

        try mem_buf.writeAll(prompts_mod.memact_memory_header);
        var budget_used: u32 = 0;
        const budget = self.config.memact_memory_budget;

        var count: u32 = 0;
        for (scored.items[0..@intCast(top_k)]) |scored_entry| {
            const entry = scored_entry.entry;
            const entry_text = entry.content;
            const tokens = self.token_estimator.estimate(entry_text);

            if (budget_used + tokens > budget) break;
            budget_used += tokens;

            var date_buf: [10]u8 = undefined;
            if (formatUtcDate(entry.ts, &date_buf)) |date_str| {
                try mem_buf.print("- [{s} | {s}] {s}\n", .{ entry.type, date_str, entry_text });
            } else {
                try mem_buf.print("- [{s}] {s}\n", .{ entry.type, entry_text });
            }

            count += 1;
        }

        if (count > 0) {
            try mem_buf.writeAll(prompts_mod.memact_memory_footer);
            const mem_str = try mem_buf.toOwnedSlice();
            defer alloc.free(mem_str);
            return try std.fmt.allocPrint(alloc, "{s}{s}", .{ current_prompt, mem_str });
        }

        return alloc.dupe(u8, current_prompt);
    }

    pub fn sendToBackend(
        self: *AgentLoop,
        act_id: usize,
        system_prompt: []const u8,
        msgs: []const proto.Message,
        tool_defs: []const proto.ToolDefinition,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
    ) !proto.Response {
        if (signals.isInterrupted()) return error.Interrupted;

        if (main.ui_repl.current_renderer) |r| {
            r.startWaiting();
        }

        self.clearLastErrorContext();

        const enriched_prompt = self.injectSemanticMemory(self.alloc, system_prompt) catch null;
        defer if (enriched_prompt) |p| self.alloc.free(p);
        const base_prompt = enriched_prompt orelse system_prompt;

        const active_prompt = base_prompt;

        const primary = self.backend.send(active_prompt, msgs, tool_defs, text_cb, think_cb);
        if (primary) |resp| return resp else |e| {
            return self.handleBackendSendError(act_id, e);
        }
    }

    /// Estimate the live conversation history tokens (without system prompt).
    pub fn estimatedHistoryTokens(self: *AgentLoop) u64 {
        return @intCast(self.token_estimator.estimateMessages(self.history.messages()));
    }

    /// Estimate the full outgoing request input tokens (`max(measured, live + system)`).
    pub fn estimatedContextTokens(self: *AgentLoop) u64 {
        const live = self.estimatedHistoryTokens();
        const sys: u64 = @intCast(self.token_estimator.estimate(self.config.system_prompt));
        return @max(self.last_measured_input_tokens, live + sys);
    }

    fn appendMessagesToOffloadBuf(alloc: Allocator, bw: *std.ArrayList(u8), msgs: []const proto.Message) !void {
        for (msgs) |msg| {
            try bw.appendSlice(alloc, "[role=");
            try bw.appendSlice(alloc, msg.role.toJson());
            try bw.appendSlice(alloc, "] ");
            for (msg.content) |cb| {
                switch (cb) {
                    .text => |t| try bw.appendSlice(alloc, t),
                    .thinking => try bw.appendSlice(alloc, "thinking(omitted)"),
                    .tool_use => |tu| {
                        try bw.appendSlice(alloc, tu.name);
                        try bw.appendSlice(alloc, "(");
                        try bw.appendSlice(alloc, tu.input_json);
                        try bw.appendSlice(alloc, ")");
                    },
                    .tool_result => |tr| try bw.appendSlice(alloc, tr.content),
                    .image => try bw.appendSlice(alloc, "image(omitted)"),
                }
                try bw.append(alloc, '\n');
            }
        }
    }

    fn offloadDroppedMessages(self: *AgentLoop, plan: history_mod.compaction.Plan, act_id: usize) ?[]u8 {
        const msgs = self.history.messages();
        var bw = std.ArrayList(u8).empty;
        defer bw.deinit(self.alloc);
        appendMessagesToOffloadBuf(self.alloc, &bw, msgs[0..plan.dropped_prefix_end]) catch return null;
        appendMessagesToOffloadBuf(self.alloc, &bw, msgs[plan.dropped_mid_start..plan.dropped_mid_end]) catch return null;
        if (bw.items.len == 0) return null;

        const name = std.fmt.allocPrint(self.alloc, "phase_{d}_{d}_{d}.txt", .{ act_id, msgs.len, utils.milliTimestamp() }) catch return null;
        defer self.alloc.free(name);
        return offload_mod.writeOffload(self.alloc, self.io, name, bw.items);
    }

    fn appendSanitizedMsgsForSummary(self: *AgentLoop, bw: *std.ArrayList(u8), msgs: []const proto.Message) !void {
        const max_tool_result_chars: usize = 2000;
        for (msgs) |msg| {
            try bw.appendSlice(self.alloc, "[");
            try bw.appendSlice(self.alloc, msg.role.toJson());
            try bw.appendSlice(self.alloc, "]\n");
            for (msg.content) |cb| {
                switch (cb) {
                    .text => |t| {
                        try bw.appendSlice(self.alloc, utf8Prefix(t, 4000));
                        try bw.append(self.alloc, '\n');
                    },
                    .thinking => {}, // Never serialize thinking into compaction summary input (§3.5).
                    .tool_use => |tu| {
                        try bw.appendSlice(self.alloc, "tool_use ");
                        try bw.appendSlice(self.alloc, tu.name);
                        try bw.appendSlice(self.alloc, ": ");
                        try bw.appendSlice(self.alloc, utf8Prefix(tu.input_json, 500));
                        try bw.append(self.alloc, '\n');
                    },
                    .tool_result => |tr| {
                        try bw.appendSlice(self.alloc, "tool_result: ");
                        try bw.appendSlice(self.alloc, utf8Prefix(tr.content, max_tool_result_chars));
                        if (tr.content.len > max_tool_result_chars) {
                            try bw.appendSlice(self.alloc, "\n...[truncated for summary]");
                        }
                        if (history_mod.clearing.extractOffloadPath(tr.content)) |p| {
                            try bw.appendSlice(self.alloc, " [offload: ");
                            try bw.appendSlice(self.alloc, p);
                            try bw.appendSlice(self.alloc, "]");
                        }
                        try bw.append(self.alloc, '\n');
                    },
                    .image => try bw.appendSlice(self.alloc, "[image omitted]\n"),
                }
            }
        }
    }

    fn buildCompactionSummaryPrompt(
        self: *AgentLoop,
        plan: history_mod.compaction.Plan,
        req: history_mod.compaction.CompactRequest,
        offload_path: ?[]const u8,
        previous_summary: ?[]const u8,
        out: *std.ArrayList(u8),
    ) !void {
        if (req.reason == .manual) {
            if (req.instruction) |custom| {
                if (std.mem.trim(u8, custom, " \t\r\n").len > 0) {
                    try out.appendSlice(self.alloc, custom);
                } else {
                    try self.compactionInstruction(out);
                }
            } else {
                try self.compactionInstruction(out);
            }
        } else {
            try self.compactionInstruction(out);
            if (req.reason == .phase) {
                if (req.instruction) |note| {
                    if (std.mem.trim(u8, note, " \t\r\n").len > 0) {
                        try out.appendSlice(self.alloc, "\n\nPhase completion note from model (incorporate and expand into the headings above):\n");
                        try out.appendSlice(self.alloc, note);
                    }
                }
            }
        }

        if (previous_summary) |prev| {
            try out.appendSlice(self.alloc, "\n\n--- Previous Summary (merge and update; preserve still-valid state) ---\n");
            try out.appendSlice(self.alloc, prev);
        }

        if (offload_path) |p| {
            try out.appendSlice(self.alloc, "\n\n--- Offload Path (include under `## offload`) ---\n- ");
            try out.appendSlice(self.alloc, p);
        }

        const msgs = self.history.messages();
        try out.appendSlice(self.alloc, "\n\n--- Dropped Messages to Summarize ---\n");
        try self.appendSanitizedMsgsForSummary(out, msgs[0..plan.dropped_prefix_end]);
        try self.appendSanitizedMsgsForSummary(out, msgs[plan.dropped_mid_start..plan.dropped_mid_end]);
    }

    const SummaryCallResult = struct {
        text: []u8,
        usage: proto.Usage,
        gen_ms: u64,
    };

    fn requestCompactionSummary(self: *AgentLoop, prompt: []const u8) !SummaryCallResult {
        if (signals.isInterrupted()) return error.Interrupted;

        const msg_blocks = try self.alloc.alloc(proto.ContentBlock, 1);
        msg_blocks[0] = .{ .text = try self.alloc.dupe(u8, prompt) };
        const user_msg = proto.Message{ .role = .user, .content = msg_blocks };
        defer {
            self.alloc.free(user_msg.content[0].text);
            self.alloc.free(user_msg.content);
        }

        const prev_effort = self.backend.client.active_reasoning_effort;
        const prev_budget = self.backend.client.active_thinking_budget;
        const cheap = self.config.compaction_cheap_summarizer;
        if (cheap and !self.config.reasoning_effort_disabled) {
            self.backend.setReasoningEffort("low");
            self.backend.setThinkingBudget(1024);
        }
        defer {
            if (cheap and !self.config.reasoning_effort_disabled) {
                self.backend.setReasoningEffort(prev_effort);
                self.backend.setThinkingBudget(prev_budget);
            }
        }

        const sys_prompt = if (cheap) prompts_mod.compaction_system_prompt else self.config.system_prompt;
        const t0 = utils.milliTimestamp();
        var summary_resp = try self.backend.send(sys_prompt, &.{user_msg}, &[_]proto.ToolDefinition{}, null, null);
        const t1 = utils.milliTimestamp();
        defer summary_resp.deinit();

        if (summary_resp.http_code >= 400) return error.LLMProviderUnavailable;

        const gen_ms: u64 = if (t1 >= t0) @intCast(t1 - t0) else 0;
        var out = ArrayList(u8).empty;
        errdefer out.deinit(self.alloc);
        for (summary_resp.content.items) |block| {
            if (block == .text) try out.appendSlice(self.alloc, block.text);
        }
        return .{
            .text = try out.toOwnedSlice(self.alloc),
            .usage = summary_resp.usage,
            .gen_ms = gen_ms,
        };
    }

    fn hasTrailingPendingToolUse(msgs: []const proto.Message) bool {
        if (msgs.len == 0) return false;
        const last = msgs[msgs.len - 1];
        if (last.role != .assistant) return false;
        for (last.content) |cb| {
            if (cb == .tool_use) return true;
        }
        return false;
    }

    /// Public wrapper so `/compact` or callers can drive the summarizer directly.
    pub fn summarizeForCompaction(self: *AgentLoop, instruction: []const u8) ![]const u8 {
        const res = try self.requestCompactionSummary(instruction);
        if (std.mem.trim(u8, res.text, " \t\r\n").len == 0) {
            self.alloc.free(res.text);
            return error.CompactionEmptySummary;
        }
        return res.text;
    }

    fn recordCompactionOutcomeJournal(
        self: *AgentLoop,
        act_id: usize,
        reason: history_mod.compaction.CompactReason,
        outcome: []const u8,
        failure_reason: ?history_mod.compaction.FailureReason,
        dropped_msgs: usize,
        kept_msgs: usize,
        tokens_before: u64,
        tokens_after: u64,
        summary_tokens: u64,
        gen_ms: u64,
        usage: ?proto.Usage,
        offload_path: ?[]const u8,
    ) void {
        const j = if (self.journal) |*jp| jp else return;
        var buf: [512]u8 = undefined;
        const u_in: u64 = if (usage) |u| u.prompt_tokens else 0;
        const u_out: u64 = if (usage) |u| u.completion_tokens else 0;
        const desc = if (failure_reason) |fr|
            std.fmt.bufPrint(&buf, "Layer 3 compact: outcome={s} reason={s} failure={s} dropped={d} kept={d} tok_before={d} tok_after={d} summary={d} gen_ms={d} usage_in={d} usage_out={d} offload={s}", .{
                outcome,
                @tagName(reason),
                @tagName(fr),
                dropped_msgs,
                kept_msgs,
                tokens_before,
                tokens_after,
                summary_tokens,
                gen_ms,
                u_in,
                u_out,
                offload_path orelse "none",
            }) catch "Layer 3 compact failed"
        else
            std.fmt.bufPrint(&buf, "Layer 3 compact: outcome={s} reason={s} dropped={d} kept={d} tok_before={d} tok_after={d} summary={d} gen_ms={d} usage_in={d} usage_out={d} offload={s}", .{
                outcome,
                @tagName(reason),
                dropped_msgs,
                kept_msgs,
                tokens_before,
                tokens_after,
                summary_tokens,
                gen_ms,
                u_in,
                u_out,
                offload_path orelse "none",
            }) catch "Layer 3 compact";
        j.recordEvent(self.io, act_id, .context_compacted, desc) catch {};
    }

    fn recordLayer3Failure(
        self: *AgentLoop,
        act_id: usize,
        reason: history_mod.compaction.CompactReason,
        fail: history_mod.compaction.FailureReason,
        tokens_before: u64,
        gen_ms: u64,
        usage: ?proto.Usage,
        offload_path: ?[]const u8,
    ) void {
        const cfg = self.compactionConfig();
        const tripped = self.compaction_state.recordFailure(cfg.max_consecutive_failures);
        self.recordCompactionOutcomeJournal(act_id, reason, "failed", fail, 0, self.history.len(), tokens_before, tokens_before, 0, gen_ms, usage, offload_path);
        if (tripped) {
            self.compaction_state.tripped_logged = true;
            if (!utils.isSubagent()) main.stderrPrint(
                "[agent] Compaction circuit breaker TRIPPED after {d} failures ({s}). Auto Layer 3 disabled; fallback ladder active.\n",
                .{ cfg.max_consecutive_failures, @tagName(fail) },
            );
        }
    }

    /// Unified Layer 3 compaction entry point (issue #117 §3.2):
    ///   threshold | phase (compress_done) | manual (/compact) | overflow (HTTP 400).
    /// Pipeline: gate -> plan -> offload -> summarize (with previous_summary merge)
    /// -> validate -> compactAtPlan -> metrics/log -> snapshot -> post-compact reinject.
    pub fn compactLayer3(
        self: *AgentLoop,
        act_id: usize,
        req: history_mod.compaction.CompactRequest,
    ) history_mod.compaction.CompactOutcome {
        const compaction_mod = history_mod.compaction;
        const base_cfg = self.compactionConfig();
        const cfg = compaction_mod.configForRequest(base_cfg, req);

        if (req.reason != .manual and !cfg.enabled) {
            return .{ .noop = .disabled };
        }
        if (req.reason != .manual and !self.compaction_state.autoAllowed()) {
            if (!self.compaction_state.tripped_logged) {
                self.compaction_state.tripped_logged = true;
                if (!utils.isSubagent()) main.stderrPrint(
                    "[agent] Compaction circuit breaker OPEN after {d} consecutive failures — auto Layer 3 paused; fallback ladder active. Use /compact to force.\n",
                    .{cfg.max_consecutive_failures},
                );
            }
            return .{ .noop = .breaker_open };
        }
        if (self.history.len() < 3) {
            return .{ .noop = .too_short };
        }

        const tokens_before = self.estimatedContextTokens();
        if (req.reason == .threshold and !compaction_mod.shouldCompactReason(cfg, &self.compaction_state, .threshold, tokens_before)) {
            return .{ .noop = .below_threshold };
        }

        const est = struct {
            fn f(ctx: *anyopaque, text: []const u8) u64 {
                const e: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                return @intCast(e.estimate(text));
            }
        }.f;

        const plan = compaction_mod.planCompaction(&self.history, cfg, est, @ptrCast(&self.token_estimator));
        if (plan.dropped == 0) {
            return .{ .noop = .nothing_to_drop };
        }

        const previous_summary = compaction_mod.extractPreviousSummary(&self.history);
        const offload_path = self.offloadDroppedMessages(plan, act_id);
        var keep_offload = false;
        defer if (!keep_offload) {
            if (offload_path) |p| self.alloc.free(p);
        };

        var prompt_buf = ArrayList(u8).empty;
        defer prompt_buf.deinit(self.alloc);
        self.buildCompactionSummaryPrompt(plan, req, offload_path, previous_summary, &prompt_buf) catch {
            self.recordLayer3Failure(act_id, req.reason, .provider_error, tokens_before, 0, null, offload_path);
            return .{ .failed = .provider_error };
        };

        const sum_res = self.requestCompactionSummary(prompt_buf.items) catch |e| {
            const fr: compaction_mod.FailureReason = if (e == error.Interrupted) .aborted else .provider_error;
            if (fr == .provider_error) {
                self.recordLayer3Failure(act_id, req.reason, fr, tokens_before, 0, null, offload_path);
            } else {
                self.recordCompactionOutcomeJournal(act_id, req.reason, "failed", fr, 0, self.history.len(), tokens_before, tokens_before, 0, 0, null, offload_path);
            }
            return .{ .failed = fr };
        };
        defer self.alloc.free(sum_res.text);

        var final_summary_buf = ArrayList(u8).empty;
        defer final_summary_buf.deinit(self.alloc);
        final_summary_buf.appendSlice(self.alloc, std.mem.trim(u8, sum_res.text, " \t\r\n")) catch {
            self.recordLayer3Failure(act_id, req.reason, .provider_error, tokens_before, sum_res.gen_ms, sum_res.usage, offload_path);
            return .{ .failed = .provider_error };
        };
        if (offload_path) |p| {
            if (std.mem.indexOf(u8, final_summary_buf.items, p) == null) {
                final_summary_buf.appendSlice(self.alloc, "\n\n## offload\n- ") catch {};
                final_summary_buf.appendSlice(self.alloc, p) catch {};
            }
        }

        const summary_tokens: u64 = @intCast(self.token_estimator.estimate(final_summary_buf.items));
        const has_custom = std.mem.trim(u8, self.config.compaction_custom_instruction, " \t\r\n").len > 0;
        const require_schema = (req.reason != .manual and !has_custom);
        const enforce_progress = (req.reason != .manual);
        if (compaction_mod.validateSummary(final_summary_buf.items, summary_tokens, plan.dropped_tokens, enforce_progress, require_schema)) |fail| {
            self.recordLayer3Failure(act_id, req.reason, fail, tokens_before, sum_res.gen_ms, sum_res.usage, offload_path);
            return .{ .failed = fail };
        }

        history_mod.compact.compactAtPlan(&self.history, plan, final_summary_buf.items) catch {
            self.recordLayer3Failure(act_id, req.reason, .provider_error, tokens_before, sum_res.gen_ms, sum_res.usage, offload_path);
            return .{ .failed = .provider_error };
        };

        if (act_id > 0) self.history.last_compaction_act_id = act_id;
        self.act_history_checkpoint = self.history.len();
        self.last_measured_input_tokens = 0;

        const tokens_after = self.estimatedHistoryTokens() + @as(u64, @intCast(self.token_estimator.estimate(self.config.system_prompt)));
        const kept_msgs = self.history.len();
        self.compaction_state.recordReasonSuccess(req.reason, summary_tokens, plan.dropped, tokens_before, tokens_after);
        self.turn_compactions += 1;

        self.recordCompactionOutcomeJournal(
            act_id,
            req.reason,
            "ok",
            null,
            plan.dropped,
            kept_msgs,
            tokens_before,
            tokens_after,
            summary_tokens,
            sum_res.gen_ms,
            sum_res.usage,
            offload_path,
        );

        if (!utils.isSubagent()) main.stderrPrint(
            "[agent] Layer 3 compacted: reason={s} dropped={d} kept={d} tok: before={d} after={d} summary={d} gen_ms={d} offload={s}\n",
            .{ @tagName(req.reason), plan.dropped, kept_msgs, tokens_before, tokens_after, summary_tokens, sum_res.gen_ms, offload_path orelse "none" },
        );

        if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);
        self.reinjectPostCompactContext(act_id);

        if (self.turn_compactions >= 3 and !self.turn_compaction_warned) {
            self.turn_compaction_warned = true;
            if (!utils.isSubagent()) main.stderrPrint(
                "[agent] Loop guard: Layer 3 compacted {d} times in this turn.\n",
                .{self.turn_compactions},
            );
            if (!hasTrailingPendingToolUse(self.history.messages())) {
                var warn_buf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&warn_buf, prompts_mod.loop_guard_compaction_count_fmt, .{self.turn_compactions})) |msg| {
                    self.history.addSystemEventObservation(msg) catch {};
                } else |_| {}
            }
        }

        keep_offload = true;
        return .{ .compacted = .{
            .dropped_msgs = plan.dropped,
            .kept_msgs = kept_msgs,
            .tokens_before = tokens_before,
            .tokens_after = tokens_after,
            .summary_tokens = summary_tokens,
            .first_kept_seq = plan.tail_start,
            .offload_path = offload_path,
            .usage = sum_res.usage,
            .gen_ms = sum_res.gen_ms,
        } };
    }

    /// Emergency fallback ladder (issue #117 §3.1): Layer 2 offload/shrink -> Layer 1 clearing.
    /// Invoked only when Layer 3 fails, the breaker is OPEN, or headroom remains exceeded.
    pub fn runFallbackLadder(self: *AgentLoop, act_id: usize, reason: []const u8, aggressive: bool) u64 {
        var freed: u64 = 0;

        if (self.config.micro_compact_enabled) {
            const mc_freed = self.runMicroCompactWithOpts(
                act_id,
                if (aggressive) 1_000 else self.config.micro_compact_tool_result_threshold,
                if (aggressive) 0 else self.config.micro_compact_min_age_turns,
                0,
                0,
            );
            freed += mc_freed;
        }

        if (self.config.clearing_fallback_on_breaker or self.config.clearing_enabled) {
            const clearing_mod = history_mod.clearing;
            const cfg = clearing_mod.Config{
                .enabled = true,
                .trigger_tokens = 0,
                .threshold_ratio = 0,
                .effective_window = self.config.clearing_effective_window,
                .keep_tool_uses = if (aggressive) 1 else self.config.clearing_keep_tool_uses,
                .clear_at_least = if (aggressive) 1 else self.config.clearing_clear_at_least,
                .exclude_tools = self.config.clearing_exclude_tools,
            };
            const Est = struct {
                fn estimate(ctx: *anyopaque, text: []const u8) u64 {
                    const est: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                    return @intCast(est.estimate(text));
                }
            };
            const c_freed = clearing_mod.clearOldToolResults(
                &self.history,
                cfg,
                1,
                .{ .ctx = @ptrCast(&self.token_estimator), .f = Est.estimate },
            );
            if (c_freed > 0) {
                freed += c_freed;
                self.clearing_tokens_freed += c_freed;
                self.clearing_passes += 1;
                if (self.journal) |*j| {
                    var desc_buf: [192]u8 = undefined;
                    const desc = std.fmt.bufPrint(&desc_buf, "Fallback Layer 1 clearing ({s}): freed {d} tokens (pass {d})", .{
                        reason, c_freed, self.clearing_passes,
                    }) catch "Fallback Layer 1 clearing freed tokens";
                    j.recordEvent(self.io, act_id, .context_cleared, desc) catch {};
                }
                if (!utils.isSubagent()) main.stderrPrint(
                    "[agent] Fallback ladder: Layer 1 clearing ({s}) freed ~{d} tokens.\n",
                    .{ reason, c_freed },
                );
            }
        }

        if (freed > 0) {
            self.last_measured_input_tokens = 0;
            if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);
        }
        return freed;
    }

    /// Context overflow compaction entry point: delegates to unified Layer 3
    /// (`reason = .overflow, aggressive = true`), falling back to the fallback ladder on failure.
    pub fn compactContext(self: *AgentLoop, act_id: usize) !void {
        var outcome = self.compactLayer3(act_id, .{ .reason = .overflow, .aggressive = true });
        defer outcome.deinit(self.alloc);
        switch (outcome) {
            .compacted => return,
            .noop, .failed => {
                _ = self.runFallbackLadder(act_id, "overflow", true);
            },
        }
    }

    /// Layer 1 (proposal §5): clear old tool-result contents when the measured
    /// working set crosses `MINI_CLEARING_TRIGGER_TOKENS`.
    ///
    /// Runs before the request is built, so the model never pays for the tool
    /// output it already consumed in an earlier turn. The `tool_use` record and
    /// the pairing id stay intact; only the result text becomes a placeholder.
    /// No-op unless `clearing_enabled` (default ON) or the trigger is not reached.
    pub fn runProactiveClearing(self: *AgentLoop, act_id: usize) void {
        if (!self.config.clearing_enabled) return;
        if (self.last_measured_input_tokens == 0) return;

        // PSEUDOCODE:
        // 1. Build the clearing config from the resolved settings.
        // 2. Bridge the MemAct TokenEstimator into the module's callback form.
        // 3. Run the pass; if it freed nothing, stop here (cache untouched).
        // 4. Accumulate session totals and journal the event so `/context` and
        //    the metrics mirror can prove what was freed.
        const clearing_mod = history_mod.clearing;
        const cfg = clearing_mod.Config{
            .enabled = self.config.clearing_enabled,
            .trigger_tokens = self.config.clearing_trigger_tokens,
            .threshold_ratio = self.config.clearing_threshold_ratio,
            .effective_window = self.config.clearing_effective_window,
            .keep_tool_uses = self.config.clearing_keep_tool_uses,
            .clear_at_least = self.config.clearing_clear_at_least,
            .exclude_tools = self.config.clearing_exclude_tools,
        };
        const Est = struct {
            fn estimate(ctx: *anyopaque, text: []const u8) u64 {
                const est: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                return @intCast(est.estimate(text));
            }
        };
        const freed = clearing_mod.clearOldToolResults(
            &self.history,
            cfg,
            self.last_measured_input_tokens,
            .{ .ctx = @ptrCast(&self.token_estimator), .f = Est.estimate },
        );
        if (freed == 0) return;

        self.clearing_tokens_freed += freed;
        self.clearing_passes += 1;

        if (self.journal) |*j| {
            var desc_buf: [160]u8 = undefined;
            const desc = std.fmt.bufPrint(&desc_buf, "Layer 1 clearing freed {d} tokens (input {d}, pass {d})", .{
                freed, self.last_measured_input_tokens, self.clearing_passes,
            }) catch "Layer 1 clearing freed tokens";
            j.recordEvent(self.io, act_id, .context_cleared, desc) catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint("[agent] Layer 1 clearing: freed ~{d} tokens (trigger {d}, measured input {d}).\n", .{
            freed, clearing_mod.effectiveThreshold(cfg), self.last_measured_input_tokens,
        });
    }

    /// Layer 2 (proposal §6): shrink *individual* oversized tool results that
    /// the model can re-fetch. Distinct from Layer 1, which clears many old
    /// results at once against a session-wide trigger: this one targets the
    /// single 30k-token `Read` that dominates the window on its own.
    ///
    /// Runs after clearing (which may already have removed the body) and before
    /// compaction. Re-fetchable tools only — an `Edit`/`Write` result describes a
    /// mutation and cannot be reproduced by re-running, so it is left for Layer 3.
    pub fn runMicroCompact(self: *AgentLoop, act_id: usize) void {
        if (!self.config.micro_compact_enabled) return;
        // Batch at >=12k freed tokens and >=12 assistant acts so single-turn sessions
        // still offload stale outputs without thrashing the prompt cache every act.
        _ = self.runMicroCompactWithOpts(
            act_id,
            self.config.micro_compact_tool_result_threshold,
            self.config.micro_compact_min_age_turns,
            12,
            12_000,
        );
    }

    fn runMicroCompactWithOpts(
        self: *AgentLoop,
        act_id: usize,
        threshold: u64,
        min_age_turns: usize,
        min_age_acts: usize,
        min_batch_tokens: u64,
    ) u64 {
        const mc = history_mod.microcompact;
        const Writer = struct {
            fn write(ctx: *anyopaque, tool_name: []const u8, tool_use_id: []const u8, content: []const u8) ?[]u8 {
                const a: *AgentLoop = @ptrCast(@alignCast(ctx));
                const name = std.fmt.allocPrint(a.alloc, "mc_{s}_{s}_{d}.txt", .{ tool_name, tool_use_id, utils.milliTimestamp() }) catch return null;
                defer a.alloc.free(name);
                return offload_mod.writeOffload(a.alloc, a.io, name, content);
            }
        };
        const report = mc.shrinkOversizedToolResultsWithOffload(&self.history, .{
            .enabled = true,
            .tool_result_threshold = threshold,
            .min_age_turns = min_age_turns,
            .min_age_acts = min_age_acts,
            .min_batch_tokens = min_batch_tokens,
        }, .{ .ctx = @ptrCast(&self.token_estimator), .f = struct {
            fn f(ctx: *anyopaque, text: []const u8) u64 {
                const e: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                return @intCast(e.estimate(text));
            }
        }.f }, .{ .ctx = @ptrCast(self), .f = Writer.write });

        if (report.shrunk == 0) return 0;

        self.micro_compact_shrunk += report.shrunk;
        self.micro_compact_tokens_freed += report.tokens_freed;

        if (self.journal) |*j| {
            var buf: [192]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "Layer 2 micro-compact: shrank {d} oversized result(s), ~{d} tokens freed", .{
                report.shrunk, report.tokens_freed,
            }) catch "Layer 2 micro-compact";
            j.recordEvent(self.io, act_id, .context_micro_compacted, desc) catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint(
            "[agent] Layer 2 micro-compact: shrank {d} oversized tool result(s), freed ~{d} tokens.\n",
            .{ report.shrunk, report.tokens_freed },
        );
        return report.tokens_freed;
    }

    /// Prune oldest already-seen `.image` blocks from history into compact
    /// `[Old image omitted to save context: ...]` placeholders.
    pub fn runImagePruning(self: *AgentLoop, act_id: usize) void {
        const max_keep: usize = blk: {
            if (utils.getEnvSlice("MINI_MAX_HISTORY_IMAGES")) |s| {
                const parsed = std.fmt.parseInt(usize, std.mem.trim(u8, s, " \t"), 10) catch break :blk history_mod.microcompact.DEFAULT_MAX_HISTORY_IMAGES;
                break :blk parsed;
            }
            break :blk history_mod.microcompact.DEFAULT_MAX_HISTORY_IMAGES;
        };
        const trigger_above = if (max_keep == 0) 0 else max_keep + history_mod.microcompact.DEFAULT_IMAGE_PRUNE_HYSTERESIS;
        const report = history_mod.microcompact.pruneOldImagesWithTrigger(
            &self.history,
            trigger_above,
            max_keep,
            history_mod.microcompact.DEFAULT_IMAGE_PRUNE_MAX_BYTES,
        );
        if (report.omitted == 0) return;

        if (self.journal) |*j| {
            var buf: [160]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "Image pruning: omitted {d} old image(s), freed {d} bytes", .{
                report.omitted, report.bytes_freed,
            }) catch "Image pruning";
            j.recordEvent(self.io, act_id, .context_micro_compacted, desc) catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint(
            "[agent] Omitted {d} old image(s) from history ({d} KB freed).\n",
            .{ report.omitted, report.bytes_freed / 1024 },
        );
        // Pin the pruned history into history.jsonl so omitted base64 blobs do not persist on disk.
        if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);
    }

    /// Layer 3 (proposal §7): decide whether this act should compact, and if so
    /// return the compaction plan. Uses `estimatedContextTokens` so intra-turn
    /// compaction fires even before the first backend response reports usage.
    pub fn planProactiveCompaction(self: *AgentLoop, trigger: history_mod.compaction.Trigger) ?history_mod.compaction.Plan {
        if (self.history.msgs.items.len < 3) return null;

        var cfg = self.compactionConfig();
        if (trigger == .manual) cfg.min_dropped_tokens = 0;
        const st = &self.compaction_state;
        const est_tokens = self.estimatedContextTokens();

        if (!history_mod.compaction.shouldCompact(cfg, st, trigger, est_tokens)) {
            if (st.tripped and trigger != .manual and !st.tripped_logged) {
                st.tripped_logged = true;
                if (!utils.isSubagent()) main.stderrPrint(
                    "[agent] Compaction circuit breaker OPEN after {d} consecutive failures — auto-compaction disabled for this session. Use /compact to force.\n",
                    .{cfg.max_consecutive_failures},
                );
            }
            return null;
        }

        const est = struct {
            fn f(ctx: *anyopaque, text: []const u8) u64 {
                const e: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                return @intCast(e.estimate(text));
            }
        }.f;

        const plan = history_mod.compaction.planCompaction(&self.history, cfg, est, @ptrCast(&self.token_estimator));
        if (plan.dropped == 0) return null;
        return plan;
    }

    /// Resolve the Layer 3 config from the resolved settings.
    pub fn compactionConfig(self: *const AgentLoop) history_mod.compaction.Config {
        const safety_margin_tokens: u64 = if (self.config.ctx_safety_margin > 0 and self.config.context_window > 0)
            @intFromFloat(@as(f64, self.config.ctx_safety_margin) * @as(f64, @floatFromInt(self.config.context_window)))
        else
            0;
        return .{
            .enabled = self.config.compaction_enabled,
            .threshold_ratio = self.config.ctx_compact_threshold,
            .threshold_tokens = self.config.compaction_trigger_tokens,
            .effective_window = self.config.context_window,
            .max_output_tokens = self.config.max_tokens,
            .safety_margin_tokens = safety_margin_tokens,
            .keep_recent_tokens = self.config.compaction_keep_recent_tokens,
            .keep_recent_min_turns = self.config.compaction_keep_recent_min_turns,
            .overflow_keep_recent_tokens = 10_000,
            .overflow_keep_recent_min_turns = 1,
            .min_dropped_tokens = 2_000,
            .max_consecutive_failures = self.config.compaction_max_consecutive_failures,
        };
    }

    /// The summary prompt. A custom instruction **replaces** the default
    /// entirely — never appends — because a user who supplies an instruction is
    /// describing what to keep, and the default's "keep everything" list would
    /// drown that out (§7.3).
    pub fn compactionInstruction(self: *const AgentLoop, out: *std.ArrayList(u8)) !void {
        const custom = self.config.compaction_custom_instruction;
        if (std.mem.trim(u8, custom, " \t\r\n").len > 0) {
            try out.appendSlice(self.alloc, custom);
            return;
        }
        try out.appendSlice(self.alloc, prompts_mod.compaction_default_instruction);
    }

    /// Record a successful compaction and rewrite history around the boundary.
    pub fn applyCompaction(self: *AgentLoop, act_id: usize, plan: history_mod.compaction.Plan, summary: []const u8) !void {
        const summary_tokens: u64 = @intCast(self.token_estimator.estimate(summary));

        // Reject zero/negative-progress automatic compactions where the summary
        // is at least as large as the dropped prefix (#78).
        if (act_id > 0 and plan.dropped_tokens > 0 and summary_tokens >= plan.dropped_tokens) {
            return error.CompactionNoProgress;
        }

        const before = self.last_measured_input_tokens;
        try history_mod.compact.compactAtBoundary(&self.history, plan.tail_start, summary);
        self.last_measured_input_tokens = 0; // re-measure on the next response
        self.compaction_state.recordSuccess(summary_tokens);
        self.compaction_state.last_input_before = before;

        if (self.journal) |*j| {
            var buf: [192]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "Layer 3 compacted: dropped {d} msgs, kept {d} turns, summary {d} tok (input before {d})", .{
                plan.dropped, plan.kept_turns, summary_tokens, before,
            }) catch "Layer 3 compacted";
            j.recordEvent(self.io, act_id, .context_compacted, desc) catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint(
            "[agent] Layer 3 compaction: dropped {d} messages, kept {d} turns verbatim, summary {d} tokens.\n",
            .{ plan.dropped, plan.kept_turns, summary_tokens },
        );

        // #84: pin the compacted context into history.jsonl.
        //
        // compactAtBoundary() rewrote history in place, but nothing told the
        // durable layer. TaskManager.persisted_len therefore stayed at the
        // PRE-compaction length, i.e. strictly greater than msgs.len.
        //
        // The consequences are not a truncated log, they are a forked one:
        //   1. appendActDelta() sees persisted_len > msgs.len and, on the old
        //      code, silently skipped the write at every act boundary;
        //   2. once the live context regrew past the stale persisted_len,
        //      appendDelta() resumed and spliced the newest tail onto the
        //      PRE-compaction log;
        //   3. the resulting replay has the same length as memory but
        //      describes a different conversation. Length-based checks all
        //      pass and the divergence never self-heals.
        //
        // writeSnapshot() rewrites the whole log as one snapshot line and
        // resynchronizes persisted_len, so the log is authoritative again.
        if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);
    }

    /// Record a failed compaction attempt; returns true if the breaker tripped.
    pub fn recordCompactionFailure(self: *AgentLoop, act_id: usize, reason: []const u8) bool {
        const cfg = self.compactionConfig();
        const tripped = self.compaction_state.recordFailure(cfg.max_consecutive_failures);
        if (self.journal) |*j| {
            var buf: [192]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "Layer 3 compaction failed ({d}/{d}): {s}", .{
                self.compaction_state.consecutive_failures, cfg.max_consecutive_failures, reason,
            }) catch "Layer 3 compaction failed";
            j.recordEvent(self.io, act_id, .context_compacted, desc) catch {};
        }
        if (tripped) {
            self.compaction_state.tripped_logged = true;
            if (!utils.isSubagent()) main.stderrPrint(
                "[agent] Compaction circuit breaker TRIPPED after {d} failures: {s}. Auto-compaction is now disabled; fallback ladder active.\n",
                .{ cfg.max_consecutive_failures, reason },
            );
        }
        return tripped;
    }

    /// Layer 4: count a persisted memory write.
    pub fn recordMemoryWrite(self: *AgentLoop, act_id: usize, kind: []const u8) void {
        self.memory_writes_this_session += 1;
        if (self.journal) |*j| {
            var buf: [128]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "memory_write accepted ({s}, {d}/{d} this session)", .{
                kind, self.memory_writes_this_session, self.config.memory_max_writes_per_session,
            }) catch "memory_write accepted";
            j.recordEvent(self.io, act_id, .memory_written, desc) catch {};
        }
    }

    /// Layer 4: record a persisted memory tombstone deletion in the journal.
    pub fn recordMemoryDelete(self: *AgentLoop, act_id: usize, entry_id: []const u8) void {
        if (self.journal) |*j| {
            var buf: [160]u8 = undefined;
            const desc = std.fmt.bufPrint(&buf, "memory_delete tombstone (id={s})", .{entry_id}) catch "memory_delete tombstone";
            j.recordEvent(self.io, act_id, .memory_written, desc) catch {};
        }
    }

    /// Build and append a `.summarized`-tier user message containing skill
    /// names read this session. Skips when no skills were read or when the last
    /// message is an unmatched assistant tool_use.
    fn reinjectPostCompactContext(self: *AgentLoop, act_id: usize) void {
        if (self.read_skills.items.len == 0) return;
        if (hasTrailingPendingToolUse(self.history.messages())) return;
        var bw = utils.BufWriter.init(self.alloc);
        errdefer bw.deinit();

        bw.writeAll(prompts_mod.post_compact_skills_prefix) catch return;
        var first = true;
        for (self.read_skills.items) |name| {
            if (!first) bw.writeAll(", ") catch return;
            bw.print("`{s}`", .{name}) catch return;
            first = false;
        }

        const block = bw.toOwnedSlice() catch return;
        defer self.alloc.free(block);

        self.history.addUser(block) catch return;
        // Mark as .summarized so compaction.isUserTurnStart never counts this
        // synthetic reminder as a real user turn.
        self.history.msgs.items[self.history.msgs.items.len - 1].tier = .summarized;

        if (self.journal) |*j| {
            j.recordEvent(self.io, act_id, .post_compact_reinject, "post-compact skills re-injected") catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint("[agent] Re-injected post-compact skills.\n", .{});
    }

    const agent_execution = @import("execution.zig");
    pub const ToolExecSummary = agent_execution.ToolExecSummary;
    pub const closeOrphanedToolUses = agent_execution.closeOrphanedToolUses;
    pub const executeTools = agent_execution.executeTools;
};

// Parsing helpers moved to agent/parsing.zig; re-exported so existing
// call sites and unit tests keep working unchanged.
const agent_parsing = @import("parsing.zig");
pub const extractJsCodeBlock = agent_parsing.extractJsCodeBlock;
pub const convertXmlToolTagsToJs = agent_parsing.convertXmlToolTagsToJs;
pub const findJsCodeInResponse = agent_parsing.findJsCodeInResponse;
pub const subagentRunner = @import("subagent.zig").subagentRunner;
pub const batchSubagentRunner = @import("subagent.zig").batchSubagentRunner;

test "agent - extractJsCodeBlock" {
    const alloc = std.testing.allocator;
    const md =
        \\Here is the execution code:
        \\```js
        \\const a = 10;
        \\const b = 20;
        \\console.log(a + b);
        \\```
        \\See the results above.
    ;

    const extracted = extractJsCodeBlock(alloc, md);
    try std.testing.expect(extracted != null);
    defer alloc.free(extracted.?);

    try std.testing.expectEqualStrings("const a = 10;\nconst b = 20;\nconsole.log(a + b);", extracted.?);
}

fn waitManagedChildForTest(
    io: std.Io,
    child: *std.process.Child,
    completed: *std.atomic.Value(bool),
    wait_failed: *std.atomic.Value(bool),
) void {
    // PSEUDOCODE:
    // 1. Wait for the direct child in a helper thread.
    // 2. Publish successful completion separately from wait errors.
    if (child.wait(io)) |_| {
        completed.store(true, .release);
    } else |_| {
        wait_failed.store(true, .release);
    }
}

test "force kill escalation terminates managed foreground process groups" {
    if (comptime @import("builtin").os.tag == .windows) return;

    defer signals.setInterrupted(false);
    const io = std.testing.io;
    const argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30" };
    var child = try process_manager.spawnManaged(io, &argv, null, .ignore, .ignore, .ignore);
    const managed_pid: i32 = if (child.id) |pid| @as(i32, @intCast(pid)) else 0;
    var completed = std.atomic.Value(bool).init(false);
    var wait_failed = std.atomic.Value(bool).init(false);
    const waiter = try std.Thread.spawn(.{}, waitManagedChildForTest, .{ io, &child, &completed, &wait_failed });
    var child_reaped = false;
    defer if (!child_reaped) {
        process_manager.abortManaged(io, &child);
        child_reaped = true;
    };

    _ = process_manager.killAllTrackedProcesses(9);
    for (0..100) |_| {
        if (completed.load(.acquire) or wait_failed.load(.acquire)) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    const terminated_by_force_kill = completed.load(.acquire);
    if (!terminated_by_force_kill and managed_pid > 0) {
        _ = process_manager.signalProcessGroup(managed_pid, .KILL);
    }
    waiter.join();
    child_reaped = true;
    process_manager.unregisterProcessGroup(managed_pid);
    try std.testing.expect(!wait_failed.load(.acquire));
    try std.testing.expect(terminated_by_force_kill);
}

test "force kill escalation terminates managed background jobs" {
    if (comptime @import("builtin").os.tag == .windows) return;

    defer signals.setInterrupted(false);
    const io = std.testing.io;
    const manager = process_manager.getProcessManager(std.testing.allocator);
    const info = try manager.spawnBackground(io, "sleep 30");
    defer _ = process_manager.forceKillAllJobs("SIGKILL");
    defer process_manager.deinitGlobal();

    _ = process_manager.forceKillAllJobs("SIGKILL");

    var running = true;
    for (0..100) |_| {
        const status = manager.getJobStatus(info.job_id) orelse return error.TestUnexpectedResult;
        running = status.running;
        if (!running) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }

    try std.testing.expect(!running);
}

test "agent - convertXmlToolTagsToJs" {
    const alloc = std.testing.allocator;
    const text =
        \\<file_read file="/home/mypc/project/rfc_003_summary.md" />
        \\<glob path="/home/mypc/project" pattern="**/*rfc_003*" />
    ;

    const js = convertXmlToolTagsToJs(alloc, text);
    try std.testing.expect(js != null);
    defer alloc.free(js.?);

    try std.testing.expect(std.mem.indexOf(u8, js.?, "mini.read") != null);
    try std.testing.expect(std.mem.indexOf(u8, js.?, "mini.glob") != null);
}

test "agent - exploratory tool call detection" {
    try std.testing.expect(AgentLoop.isExploratoryToolCall("file_read", "{\"path\":\"src/core/agent.zig\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("grep", "{\"query\":\"plan\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"cat src/core/agent.zig\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"sed -n '1,10p' file\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"sed -i 's/a/b/g' file\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"zig build test\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("file_edit", "{\"path\":\"a.zig\"}"));
}

test "agent - skillNameFromSkillPath" {
    // A SKILL.md inside a skills/<name>/ directory -> skill name is the dir.
    try std.testing.expectEqualStrings(
        "brainstorming",
        skillNameFromSkillPath("/home/u/.mini/skills/brainstorming/SKILL.md").?,
    );
    // A project-relative skills path also works.
    try std.testing.expectEqualStrings(
        "codebase-analysis",
        skillNameFromSkillPath(".agent/skills/codebase-analysis/SKILL.md").?,
    );
    // Non-skill paths return null.
    try std.testing.expect(skillNameFromSkillPath("/home/u/rfc_003_summary.md") == null);
    try std.testing.expect(skillNameFromSkillPath("/home/u/notskilled/SKILL.md.bak") == null);
}

test "agent - read_skills lifecycle and deinit cleans up without leaks" {
    // PSEUDOCODE:
    // 1. Allocate read_skills using testing allocator
    // 2. Track skill names (including duplicates)
    // 3. Verify deduplication
    // 4. Free and deinit read_skills, verifying no leaks
    const alloc = std.testing.allocator;
    var list: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }

    const s1 = try alloc.dupe(u8, "brainstorming");
    try list.append(alloc, s1);

    const s2 = try alloc.dupe(u8, "codebase-analysis");
    try list.append(alloc, s2);

    try std.testing.expectEqual(@as(usize, 2), list.items.len);
}

test "memact - decideExtractedMemoryAction filters secrets, dupes, and resolves supersedes" {
    const alloc = std.testing.allocator;
    const existing = [_]ExistingMemoryRef{
        .{ .id = "mem_old_1", .content = "Decided to use Zig for the runtime layer" },
        .{ .id = "mem_old_2", .content = "Concept direction is Orbit with Time-drag mechanics" },
    };

    // 1. Secret is rejected.
    const secret_act = try decideExtractedMemoryAction(
        alloc,
        "API key is sk-live-secret-token-12345 for staging",
        20,
        0,
        null,
        &existing,
    );
    try std.testing.expectEqual(ExtractedMemoryAction.skip, secret_act);

    // 2. Exact duplicate (case/whitespace insensitive) is skipped.
    const dup_act = try decideExtractedMemoryAction(
        alloc,
        "decided  to USE zig   for the runtime layer",
        20,
        0,
        null,
        &existing,
    );
    try std.testing.expectEqual(ExtractedMemoryAction.skip, dup_act);

    // 3. Near-duplicate automatically links `supersedes` to the matched active ID.
    const near_dup_act = try decideExtractedMemoryAction(
        alloc,
        "For the runtime layer decided to use Zig",
        20,
        0,
        null,
        &existing,
    );
    switch (near_dup_act) {
        .append => |sid| try std.testing.expectEqualStrings("mem_old_1", sid.?),
        else => return error.TestUnexpectedResult,
    }

    // 4. Valid explicit LLM `supersedes` ID is preserved for a direction reversal.
    const override_act = try decideExtractedMemoryAction(
        alloc,
        "User rejected the Orbit concept; direction remains open pending research",
        20,
        0,
        "mem_old_2",
        &existing,
    );
    switch (override_act) {
        .append => |sid| try std.testing.expectEqualStrings("mem_old_2", sid.?),
        else => return error.TestUnexpectedResult,
    }

    // 5. Hallucinated / non-existent `supersedes` ID is dropped to null.
    const dangling_act = try decideExtractedMemoryAction(
        alloc,
        "Workspace uses SQLite for scheduled agent execution logs",
        20,
        0,
        "mem_does_not_exist",
        &existing,
    );
    switch (dangling_act) {
        .append => |sid| try std.testing.expect(sid == null),
        else => return error.TestUnexpectedResult,
    }
}

test "memact - applyRecencyDecayAndSort prefers fresher entries and newer tie-breaks" {
    const day_ms: i64 = 24 * 60 * 60 * 1000;
    const now_ms: i64 = 1_765_000_000_000;

    var old_entry = store_mod.MemoryEntry{
        .id = @constCast("mem_1"),
        .ts = now_ms - 14 * day_ms, // 14 days old -> decay 1/3
        .type = "project_state",
        .content = @constCast("old concept"),
        .keywords = &.{},
        .source_session = null,
        .confidence = 0.8,
        .supersedes = null,
        .access_count = 0,
        .last_access = 0,
    };
    var fresh_entry = store_mod.MemoryEntry{
        .id = @constCast("mem_2"),
        .ts = now_ms - 1 * day_ms, // 1 day old -> decay 7/8
        .type = "project_state",
        .content = @constCast("fresh rejection"),
        .keywords = &.{},
        .source_session = null,
        .confidence = 0.9,
        .supersedes = null,
        .access_count = 0,
        .last_access = 0,
    };
    var tied_older_idx = store_mod.MemoryEntry{
        .id = @constCast("mem_3"),
        .ts = now_ms,
        .type = "semantic",
        .content = @constCast("same timestamp earlier append"),
        .keywords = &.{},
        .source_session = null,
        .confidence = 0.8,
        .supersedes = null,
        .access_count = 0,
        .last_access = 0,
    };
    var tied_newer_idx = store_mod.MemoryEntry{
        .id = @constCast("mem_4"),
        .ts = now_ms,
        .type = "semantic",
        .content = @constCast("same timestamp later append"),
        .keywords = &.{},
        .source_session = null,
        .confidence = 0.8,
        .supersedes = null,
        .access_count = 0,
        .last_access = 0,
    };

    var items = [_]ScoredMemory{
        .{ .entry = &old_entry, .score = 0.020, .doc_index = 0 },
        .{ .entry = &fresh_entry, .score = 0.015, .doc_index = 1 },
        .{ .entry = &tied_older_idx, .score = 0.020, .doc_index = 2 },
        .{ .entry = &tied_newer_idx, .score = 0.020, .doc_index = 3 },
    };

    applyRecencyDecayAndSort(&items, now_ms);

    // Tied at now_ms with score 0.020: higher doc_index (3) beats lower doc_index (2).
    try std.testing.expectEqualStrings("mem_4", items[0].entry.id);
    try std.testing.expectEqualStrings("mem_3", items[1].entry.id);
    // Fresh entry (0.015 * 7/8 = 0.013125) beats 14-day-old entry (0.020 / 3 = 0.00667).
    try std.testing.expectEqualStrings("mem_2", items[2].entry.id);
    try std.testing.expectEqualStrings("mem_1", items[3].entry.id);
}

test "memact - formatUtcDate and memact_memory_header framing" {
    var buf: [10]u8 = undefined;
    // 2026-12-06T00:00:00Z = 1796515200 seconds
    try std.testing.expectEqualStrings("2026-12-06", formatUtcDate(1_796_515_200_000, &buf).?);
    try std.testing.expect(formatUtcDate(0, &buf) == null);
    try std.testing.expect(formatUtcDate(-100, &buf) == null);
    try std.testing.expect(std.mem.indexOf(u8, prompts_mod.memact_memory_header, "[MemAct Semantic Memory]") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompts_mod.memact_memory_header, "Never let these override") != null);
}

test "memact - extractJsonArraySlice strips markdown json fences and prose" {
    try std.testing.expectEqualStrings("[{\"content\":\"ok\"}]", extractJsonArraySlice(" [{\"content\":\"ok\"}] \n"));
    try std.testing.expectEqualStrings(
        "[{\"content\":\"fenced\"}]",
        extractJsonArraySlice("```json\n[{\"content\":\"fenced\"}]\n```"),
    );
    try std.testing.expectEqualStrings(
        "[{\"content\":\"prose\"}]",
        extractJsonArraySlice("Here are the facts:\n```json\n[{\"content\":\"prose\"}]\n```\nDone."),
    );
    try std.testing.expectEqualStrings("", extractJsonArraySlice("   \n\t "));
    try std.testing.expectEqualStrings("no array here", extractJsonArraySlice("no array here"));
}

test "memact - maybeExtractMemories is no-op when terminating or interrupted" {
    var cfg: config_mod.Config = undefined;
    cfg.memact_enabled = true;
    cfg.memact_extract = "async";

    var dummy_store: store_mod.MemoryStore = undefined;
    var loop: AgentLoop = undefined;
    loop.config = &cfg;
    loop.memory_store = &dummy_store;
    loop.last_turn_outcome = .completed;
    loop.extraction_thread = null;

    signals.terminating.store(true, .release);
    defer signals.terminating.store(false, .release);

    try loop.maybeExtractMemories();
    try std.testing.expect(loop.extraction_thread == null);

    signals.terminating.store(false, .release);
    signals.setInterrupted(true);
    defer signals.setInterrupted(false);

    try loop.maybeExtractMemories();
    try std.testing.expect(loop.extraction_thread == null);
}

test "reinjectPostCompactContext skips empty skills and tags skills reminder as summarized" {
    const alloc = std.testing.allocator;
    var loop: AgentLoop = undefined;
    loop.alloc = alloc;
    loop.io = std.testing.io;
    loop.history = history_mod.History.init(alloc);
    defer loop.history.deinit();
    loop.read_skills = .empty;
    defer loop.read_skills.deinit(alloc);
    loop.current_user_request = "active goal";
    loop.journal = null;

    // Empty read_skills -> no redundant task reminder appended.
    loop.reinjectPostCompactContext(1);
    try std.testing.expectEqual(@as(usize, 0), loop.history.len());

    // Non-empty read_skills -> appends one .summarized message with skill names only.
    const skill_name = try alloc.dupe(u8, "zig-expert");
    defer alloc.free(skill_name);
    try loop.read_skills.append(alloc, skill_name);
    loop.reinjectPostCompactContext(2);
    try std.testing.expectEqual(@as(usize, 1), loop.history.len());
    const msg = loop.history.msgs.items[0];
    try std.testing.expect(msg.tier.? == .summarized);
    try std.testing.expectEqualStrings("[Skills already read this session] `zig-expert`", msg.content[0].text);
}
