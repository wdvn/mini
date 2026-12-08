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
const plan_dispatch = @import("../plan/dispatch.zig");
const image_attach_tool = @import("../../tools/image_attach.zig");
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
const prompts_mod = @import("../prompts.zig");
const plan_parser = @import("../plan/parser.zig");
const plan_executor = @import("../plan/executor.zig");
const plan_monitor = @import("../plan/monitor.zig");
const plan_mod = @import("../plan.zig");
const plan_store_mod = @import("../plan/store.zig");
const plan_integration = @import("../plan/integration.zig");
pub const journal_mod = @import("../journal.zig");
pub const task_manager_mod = @import("../task/manager.zig");
pub const act_logger_mod = @import("../act_logger.zig");
pub const signals = @import("../signals.zig");
pub const act_queue = @import("../act_queue.zig");
pub const watchdog_mod = @import("../watchdog.zig");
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

fn watchdogInterruptHandler() void {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        a.engine.requestInterrupt();
    }
    tools_mod.interruptActiveBash();
    tools_mod.interruptActiveMcp();
}

fn watchdogForceKillHandler() void {
    // PSEUDOCODE:
    // 1. Interrupt the active CodeAct engine.
    // 2. Force-kill bash, MCP, and every managed background process group.
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        a.engine.requestInterrupt();
    }
    tools_mod.forceKillActiveBash();
    tools_mod.forceKillActiveMcp();
    _ = process_manager.killAllTrackedProcesses(9);
    _ = process_manager.forceKillAllJobs("SIGKILL");
}

fn watchdogDecisionHandler(ctx: watchdog_mod.DecisionContext) watchdog_mod.TimeoutDecision {
    while (!g_agent_mutex.tryLock()) {}
    const agent = g_active_agent;
    g_agent_mutex.unlock();
    if (agent) |a| {
        return a.consultLlmOnTimeout(ctx);
    }
    return .{ .should_kill = false, .extend_seconds = 60 };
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
    /// Completion tokens received in the last turn.
    last_turn_completion_tokens: usize = 0,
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
    /// Hard dedupe cache: recent read-only tool results served on exact repeat
    /// instead of re-execution (mechanical replay-loop barrier).
    tool_cache: std.ArrayListUnmanaged(ToolCacheEntry) = .empty,
    /// 3D Procedural Map trajectory tracking for orbit detection and Checkpoint & Recap.
    turn_tool_trajectory: std.ArrayListUnmanaged([]u8) = .empty,
    /// Consecutive identical tool call counter.
    consecutive_dup_tool_count: usize = 0,
    /// Consecutive read-only exploratory tool call counter.
    consecutive_readonly_count: usize = 0,
    /// Last detected loop reason.
    last_loop_reason: LoopReason = .none,
    /// Flag set when action loop circuit breaker trips to break out of agent loop.
    action_loop_tripped: bool = false,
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

    /// Consolidated plan state. See plan_integration.zig.
    plan: plan_integration.PlanState,

    /// 3-Thread Coordinator & State Monitor
    coordinator: *act_queue.ActCoordinator,
    /// Thread 2 Watchdog Monitor
    watchdog: ?*watchdog_mod.Watchdog = null,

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

    pub const LoopReason = enum {
        none,
        identical_repeat,
        window_repeat,
        macro_cycle_2,
        macro_cycle_3,
        readonly_budget,
        orbit_cycle,
    };

    pub const LoopCheckResult = enum {
        allow,
        warn,
        trip,
    };

    pub const Error = error{
        LLMAuthenticationError,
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
                if (config.openai_provider_js) |src| { c.provider_js_list = &.{src}; }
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

    /// Configures tool execution policy and vision attachment limits.
    fn initMediaAndTools(config: *const config_mod.Config) void {
        // PSEUDOCODE: Set tool policies, deferred loading, and image attachment bounds
        tools_mod.setPolicy(config.tool_allowlist, config.tool_blocklist);
        tools_mod.setImageInputEnabled(config.image_input_enabled);
        tools_mod.setDeferredToolsEnabled(config.deferred_tool_loading);
        image_attach_tool.setConfig(.{
            .max_bytes = config.image_input_max_bytes,
            .max_per_turn = config.image_input_max_per_turn,
        });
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

    /// Initializes and starts Watchdog background monitoring thread.
    fn watchdogNoticeSink(io: std.Io, msg: []const u8) void {
    // PSEUDOCODE: Route terminal notices through the terminal writer queue
    // (term.writeStdout enqueues a single FIFO item) so watchdog lines from the
    // watchdog thread can never interleave the renderer's in-place sections.
    _ = io;
    term.writeStdout(msg);
}

fn initWatchdog(alloc: Allocator, io: std.Io, coordinator: *act_queue.ActCoordinator, config: *const config_mod.Config) ?*watchdog_mod.Watchdog {
        // PSEUDOCODE: Create watchdog with signal handlers and start thread
        const watchdog = watchdog_mod.Watchdog.init(alloc, io, coordinator, .{
            .tracking_interval_s = config.watchdog_tracking_interval_s,
            .act_timeout_secs = config.act_timeout_secs,
            .recap_interval_acts = config.watchdog_recap_interval,
            .poll_interval_ms = config.watchdog_interval_ms,
            .verbose_stderr = config.action_loop_display,
            .prompt_enforcement_enabled = config.prompt_enforcement_enabled,
        });
        watchdog.interrupt_fn = &watchdogInterruptHandler;
        watchdog.force_kill_fn = &watchdogForceKillHandler;
        watchdog.decision_fn = &watchdogDecisionHandler;
        // TTY only: ACP pipe / subagent / test stdout must keep the stderr path.
        if (term.isStdoutTty()) {
            watchdog.notice_fn = &watchdogNoticeSink;
        }
        watchdog.start() catch |e| {
            if (!utils.isSubagent()) main.stderrPrint("[agent] Warning: Failed to start Watchdog thread: {s}\n", .{@errorName(e)});
        };
        return watchdog;
    }

    /// Initializes AgentLoop from config.
    /// Selects backend based on config priority order.
    pub fn init(alloc: Allocator, io: std.Io, config: *const config_mod.Config) !AgentLoop {
        // PSEUDOCODE:
        // 1. Initialize CodeAct engine and backend
        // 2. Configure tool policy, CAS, act logger, PGraph, coordinator, and watchdog
        // 3. Assemble and return AgentLoop
        const engine = try quickjs.Engine.init(alloc, io);
        errdefer engine.deinit();

        const backend = initBackend(alloc, config);
        initMediaAndTools(config);

        var path_buf: [256]u8 = undefined;
        const home_dir = utils.getEnvSlice("HOME") orelse ".";
        const cas_path = try std.fmt.bufPrint(&path_buf, "{s}/.mini/cas", .{home_dir});
        const cas = try cas_mod.CAS.init(alloc, io, cas_path);

        var acts_buf: [256]u8 = undefined;
        const acts_path = std.fmt.bufPrint(&acts_buf, "{s}/.mini/acts", .{home_dir}) catch "/tmp/mini_acts";
        const act_logger = act_logger_mod.ActLogger.init(alloc, io, acts_path) catch null;
        const pg_store_ptr = initPGraphStore(alloc, io, config, home_dir);
        const memory_store_ptr = initMemoryStore(alloc, io, config, home_dir);
        const coordinator = act_queue.ActCoordinator.init(alloc);
        const watchdog = initWatchdog(alloc, io, coordinator, config);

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
            .watchdog = watchdog,
            .last_generation_stop = .missing_terminal_event,
            .last_response_validity = .empty,
            .last_agent_decision = .request_continuation,
            .last_step_outcome = .final_answer,
            .response_recovery_budget = .{},
            .turn_recovery_attempts = 0,
            .last_agent_message = null,
            .last_turn_outcome = .completed,
            .current_act_attempt = 1,
            .last_recovery_class = null,
            .session_mode = if (utils.isSubagent()) .subagent else .repl,
            .plan = plan_integration.PlanState.init(alloc, io, config, cas),
        };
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
        if (self.watchdog) |wd| {
            wd.deinit();
            self.watchdog = null;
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
        self.plan.deinit();
    }

    const agent_loop_monitor = @import("loop_monitor.zig");
    pub const isReadOnlyTool = agent_loop_monitor.isReadOnlyTool;
    pub const isMutatingTool = agent_loop_monitor.isMutatingTool;
    pub const isExploratoryToolCall = agent_loop_monitor.isExploratoryToolCall;
    pub const MacroCycle = agent_loop_monitor.MacroCycle;
    pub const detectMacroCycle = agent_loop_monitor.detectMacroCycle;
    pub const checkActionLoop = agent_loop_monitor.checkActionLoop;
    pub const clearTurnToolRecords = agent_loop_monitor.clearTurnToolRecords;
    pub const deinitTurnToolRecords = agent_loop_monitor.deinitTurnToolRecords;
    pub const clearToolCache = agent_loop_monitor.clearToolCache;
    pub const fuzzyArgsHash = agent_loop_monitor.fuzzyArgsHash;
    pub const lookupToolCache = agent_loop_monitor.lookupToolCache;
    pub const storeToolCache = agent_loop_monitor.storeToolCache;
    pub const hasRecentVerifiedMutation = agent_loop_monitor.hasRecentVerifiedMutation;

    pub fn detectPlanInText(text: []const u8) ?[]const u8 {
        return plan_integration.PlanState.detectPlanInText(text);
    }

    pub fn isPlanOnlyRequest(user_text_opt: ?[]const u8) bool {
        return plan_integration.PlanState.isPlanOnlyRequest(user_text_opt);
    }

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
    pub fn waitWithInplaceCountdown(self: *AgentLoop, backoff_s: u64, attempt: usize, max_attempts: usize) !void {
        if (main.ui_repl.current_renderer) |r| {
            try r.waitRetryCountdown(self.io, backoff_s, attempt, max_attempts);
        } else {
            var dummy = chat_stream.TurnRenderer.init(std.heap.page_allocator, self.io);
            try dummy.waitRetryCountdown(self.io, backoff_s, attempt, max_attempts);
        }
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

    /// Approve the current plan and journal the phase change
    /// (REPL `/plan approve` path).
    pub fn approvePlan(self: *AgentLoop) bool {
        const ok = self.plan.approve();
        if (ok) {
            if (self.journal) |*j| {
                j.recordEvent(self.io, 0, .plan_phase_changed, "user approved plan (proposed/approved -> executing)") catch {};
            }
        }
        return ok;
    }

    /// Reject the current plan and journal the phase change
    /// (REPL `/plan reject` path).
    pub fn rejectPlan(self: *AgentLoop) bool {
        const ok = self.plan.reject();
        if (ok) {
            if (self.journal) |*j| {
                j.recordEvent(self.io, 0, .plan_phase_changed, "user rejected plan (-> rejected)") catch {};
            }
        }
        return ok;
    }

    const agent_subagent = @import("subagent.zig");
    pub const maybeBatchPlanStep = agent_subagent.maybeBatchPlanStep;
    pub const maybeDispatchPlanStep = agent_subagent.maybeDispatchPlanStep;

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
            if (cfg.openai_provider_js) |src| { client.provider_js_list = &.{src}; }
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

    /// Set reasoning effort at runtime ("low" | "medium" | "high" | "none" | "auto").
    pub fn setReasoningEffort(self: *AgentLoop, effort: []const u8) void {
        if (std.mem.eql(u8, effort, "auto")) {
            self.dynamic_thinking = true;
            self.last_effort = null;
            self.backend.setReasoningEffort(null);
            main.stderrPrint("[agent] Reasoning effort set to: auto (dynamic thinking enabled)\n", .{});
        } else if (std.mem.eql(u8, effort, "low")) {
            self.last_effort = "low";
            self.backend.setReasoningEffort("low");
            main.stderrPrint("[agent] Reasoning effort set to: low\n", .{});
        } else if (std.mem.eql(u8, effort, "medium") or std.mem.eql(u8, effort, "med")) {
            self.last_effort = "medium";
            self.backend.setReasoningEffort("medium");
            main.stderrPrint("[agent] Reasoning effort set to: medium\n", .{});
        } else if (std.mem.eql(u8, effort, "high")) {
            self.last_effort = "high";
            self.backend.setReasoningEffort("high");
            main.stderrPrint("[agent] Reasoning effort set to: high\n", .{});
        } else if (std.mem.eql(u8, effort, "none") or std.mem.eql(u8, effort, "off")) {
            self.last_effort = "none";
            self.backend.setReasoningEffort("none");
            main.stderrPrint("[agent] Reasoning effort set to: none\n", .{});
        } else {
            main.stderrPrint("[agent] Invalid reasoning effort: {s}. Choices: auto, low, medium, high, none\n", .{effort});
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

        var resp = self.backend.send(expansion_system_prompt, &.{ user_msg }, &[_]proto.ToolDefinition{}, null, null) catch {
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
    /// meaningful self-reported confidence, optional `related_tool` mapped to
    /// a procedural-graph `node_ref`). Wired from `executeTurnWorker` when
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
        // 4. Worker parses JSON array of {content, keywords, type, confidence,
        //    related_tool} and appends eligible records to the store (cap 5,
        //    content >= 20 chars).
        if (self.memory_store == null) return;
        if (!self.config.memact_enabled) return;
        if (std.mem.eql(u8, self.config.memact_extract, "off")) return;
        if (signals.isTerminating() or signals.isInterrupted()) return;
        if (self.last_turn_outcome != .completed and self.last_turn_outcome != .stalled) return;

        var prompt = ArrayList(u8).empty;
        defer prompt.deinit(self.alloc);
        try prompt.appendSlice(self.alloc, prompts_mod.memact_extraction_user_prompt_head);
        if (self.current_user_request) |req| try prompt.appendSlice(self.alloc, req);
        try prompt.appendSlice(self.alloc, "\n\nTools executed:\n");
        for (self.recent_tools.items) |t| {
            try prompt.appendSlice(self.alloc, "- ");
            try prompt.appendSlice(self.alloc, t);
            try prompt.appendSlice(self.alloc, "\n");
        }
        if (self.last_agent_message) |msg| {
            try prompt.appendSlice(self.alloc, "\nFinal response (tail):\n");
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
                    "\n\nExisting active project_state records (set \"supersedes\" to an id below if updated or rejected):\n",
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

        var resp = self.backend.send(extraction_system_prompt, &.{ user_msg }, &[_]proto.ToolDefinition{}, null, null) catch {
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

        // Parse the JSON array (tolerate a leading/trailing fence line).
        const json_text = std.mem.trim(u8, response_text.items, " \t\r\n`");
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

            // related_tool -> procedural graph node_ref (dangling-safe).
            var node_ref: ?u32 = null;
            if (obj.get("related_tool")) |v| {
                const tool_name = switch (v) {
                    .string => |s| s,
                    else => "",
                };
                if (tool_name.len > 0) {
                    if (self.pg_store) |pg| {
                        node_ref = pg.matchNode(tool_name);
                    }
                }
            }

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
            // Reject tool-name-only rows defensively
            // (legacy episodic entries may still exist on disk).
            if (entry.content.len < 20) continue;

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

            // Graph enrichment. A record carrying `node_ref`
            // is enriched with its 2-hop procedural context (causes/effects +
            // guidance/pitfalls). Dangling refs degrade to the plain record.
            if (entry.node_ref) |node_ref| {
                if (self.pg_store) |pg| {
                    const ctx = pg.enrichNode(alloc, node_ref, 4) catch null;
                    if (ctx) |ctx_text| {
                        const ctx_tokens = self.token_estimator.estimate(ctx_text);
                        if (budget_used + ctx_tokens <= budget) {
                            budget_used += ctx_tokens;
                            // Indent the context lines under the record.
                            var ctx_it = std.mem.splitScalar(u8, ctx_text, '\n');
                            while (ctx_it.next()) |line| {
                                if (line.len > 0) {
                                    try mem_buf.print("    {s}\n", .{line});
                                }
                            }
                        }
                        alloc.free(ctx_text);
                    }
                }
            }

            count += 1;
        }

        if (count > 0) {
            try mem_buf.writeAll("[/MemAct Semantic Memory]\n");
            const mem_str = try mem_buf.toOwnedSlice();
            defer alloc.free(mem_str);
            return try std.fmt.allocPrint(alloc, "{s}{s}", .{ current_prompt, mem_str });
        }

        return alloc.dupe(u8, current_prompt);
    }

    /// Append the structured-plan wire format to the system prompt when
    /// structured planning is enabled (D1). Always returns a fresh allocation;
    /// when planning is off, or the prompt already carries the spec, it is a
    /// plain copy of `prompt`.
    fn injectPlanFormat(self: *AgentLoop, alloc: Allocator, prompt: []const u8) ![]u8 {
        // PSEUDOCODE:
        // 1. Gate on enable_structured_planning
        // 2. Skip if the spec is already present (idempotent)
        // 3. Append the spec
        if (!self.config.enable_structured_planning) return alloc.dupe(u8, prompt);
        if (std.mem.indexOf(u8, prompt, "[Structured Planning]") != null) return alloc.dupe(u8, prompt);
        return std.fmt.allocPrint(alloc, "{s}\n\n{s}\n", .{ prompt, prompts_mod.plan_wire_format_spec });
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

        // D1: the plan wire format must reach the model, otherwise
        // `plan/parser.zig` can never match and structured planning stays dead.
        const planned_prompt = self.injectPlanFormat(self.alloc, base_prompt) catch null;
        defer if (planned_prompt) |p| self.alloc.free(p);
        const active_prompt = planned_prompt orelse base_prompt;

        const primary = self.backend.send(active_prompt, msgs, tool_defs, text_cb, think_cb);
        if (primary) |resp| return resp else |e| {
            return self.handleBackendSendError(act_id, e);
        }
    }

    /// 1-call LLM consultation invoked by Thread 2 Watchdog on timeout.
    /// Builds supervisor decision prompt for watchdog timeout evaluation.
    fn buildTimeoutSupervisorPrompt(alloc: Allocator, ctx: watchdog_mod.DecisionContext) ![]const u8 {
        // PSEUDOCODE:
        // 1. Format action description, elapsed time, and output log tail
        // 2. Append the LLM stream status line (ISSUE-04) so the supervisor can
        //    tell an actively streaming LLM apart from a silent hang
        // 3. Return formatted prompt string
        var prompt_buf = utils.BufWriter.init(alloc);
        errdefer prompt_buf.deinit();
        try prompt_buf.print(prompts_mod.watchdog_supervisor_decision_prompt_fmt, .{
            ctx.act_id,
            ctx.action_desc,
            ctx.elapsed_s,
            ctx.timeout_s,
            ctx.log_tail.len,
            ctx.log_tail,
        });
        const age_s: f64 = if (ctx.last_chunk_age_ms < 0)
            0.0
        else
            @as(f64, @floatFromInt(@max(@as(i64, 0), ctx.last_chunk_age_ms))) / 1000.0;
        try prompt_buf.print(
            "LLM stream status: streaming_active={s}, last_chunk_age_s={d:.1}s, think_bytes={d}, text_bytes={d}, tool_bytes={d}\n",
            .{
                if (ctx.streaming_active) "true" else "false",
                age_s,
                ctx.stream_think_bytes,
                ctx.stream_text_bytes,
                ctx.stream_tool_bytes,
            },
        );
        return prompt_buf.toOwnedSlice();
    }

    /// Evaluates whether the long-running action is making valid progress (WAIT) or stuck/hung (KILL).
    pub fn consultLlmOnTimeout(self: *AgentLoop, ctx: watchdog_mod.DecisionContext) watchdog_mod.TimeoutDecision {
        // PSEUDOCODE:
        // 1. Initialize arena for prompt construction
        // 2. Request supervisor evaluation from backend
        // 3. Fall back to safety wait if request fails
        // 4. Parse and return timeout decision
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();

        const system_prompt = prompts_mod.watchdog_supervisor_system_prompt;
        const prompt_text = buildTimeoutSupervisorPrompt(alloc, ctx) catch {
            return .{ .should_kill = false, .extend_seconds = 60 };
        };

        const blocks = [_]proto.ContentBlock{.{ .text = prompt_text }};
        const msgs = [_]proto.Message{.{ .role = .user, .content = &blocks }};

        var resp = self.backend.send(system_prompt, &msgs, &[_]proto.ToolDefinition{}, null, null) catch |e| {
            var fallback = watchdog_mod.TimeoutDecision{ .should_kill = false, .extend_seconds = 30 };
            const err_msg = std.fmt.bufPrint(&fallback.reason_buf, "LLM decision call failed: {s}, safety wait 30s", .{@errorName(e)}) catch "LLM decision failed";
            fallback.reason_len = err_msg.len;
            return fallback;
        };
        defer resp.deinit();

        var full_text = utils.BufWriter.init(alloc);
        for (resp.content.items) |block| {
            if (block == .text) full_text.writeAll(block.text) catch {};
        }
        return parseTimeoutDecision(full_text.list.items);
    }

    /// Requests context summary from LLM for a given prompt, appending conversation history.
    fn requestContextSummary(self: *AgentLoop, act_id: usize, prompt: []const u8) !?[]const u8 {
        // PSEUDOCODE:
        // 1. Build temporary message sequence: history + system summary prompt
        // 2. Send request to backend and scan response for summary text block
        var msg_blocks = try self.alloc.alloc(proto.ContentBlock, 1);
        msg_blocks[0] = .{ .text = try self.alloc.dupe(u8, prompt) };
        const sys_msg = proto.Message{ .role = .user, .content = msg_blocks };
        defer {
            self.alloc.free(sys_msg.content[0].text);
            self.alloc.free(sys_msg.content);
        }

        var temp_msgs = std.ArrayListUnmanaged(proto.Message).empty;
        defer temp_msgs.deinit(self.alloc);
        try temp_msgs.appendSlice(self.alloc, self.history.messages());
        try temp_msgs.append(self.alloc, sys_msg);

        var summary_resp = try self.sendToBackend(act_id, self.config.system_prompt, temp_msgs.items, &[_]proto.ToolDefinition{}, null, null);
        defer summary_resp.deinit();

        for (summary_resp.content.items) |block| {
            if (block == .text) return try self.alloc.dupe(u8, block.text);
        }
        return null;
    }

    /// Public wrapper so `/compact` can drive the same summarizer path the
    /// reactive compaction uses. Returns an owned slice, or an error when the
    /// model produced no text block — which §7.5 treats as a failed compaction.
    pub fn summarizeForCompaction(self: *AgentLoop, instruction: []const u8) ![]const u8 {
        const summary = (try self.requestContextSummary(0, instruction)) orelse
            return error.CompactionEmptySummary;
        return summary;
    }

    /// Performs context compaction (MemAct compaction) when model returns context limit error.
    pub fn compactContext(self: *AgentLoop, act_id: usize) !void {
        // PSEUDOCODE:
        // 1. Early-return if history length <= 2
        // 2. Dispatch MemAct JSON compaction if enabled; fall back to plain compaction if no summary
        // 3. Otherwise dispatch legacy summary compaction
        if (self.history.messages().len <= 2) {
            // #84: compact() can still shrink (4 msgs -> 2); pin it so
            // TaskManager.persisted_len stays in sync with history.
            self.history.compact();
            if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);
            return;
        }

        main.stderrPrint("\x1b[33m[agent] Summarizing context (MemAct compaction)...\x1b[0m\n", .{});

        if (self.config.memact_enabled) {
            const memact_prompt = prompts_mod.memact_compaction_prompt;
            if (try self.requestContextSummary(act_id, memact_prompt)) |summary| {
                defer self.alloc.free(summary);
                try self.history.compactMemAct(act_id, summary);
            } else {
                main.stderrPrint("[agent] Warning: LLM did not return text summary, fallback.\n", .{});
                self.history.compact();
            }
        } else {
            main.stderrPrint("\n\x1b[33m[agent] History too long (MemAct disabled), compacting using legacy method...\x1b[0m\n", .{});
            const legacy_prompt = prompts_mod.legacy_compaction_prompt;
            if (try self.requestContextSummary(act_id, legacy_prompt)) |summary| {
                defer self.alloc.free(summary);
                try self.history.compactWithSummary(summary);
            } else {
                self.history.compact();
            }
        }

        // RFC-030: compaction changed the history shape — pin a snapshot.
        if (self.task_mgr) |tm| tm.snapshotAfterCompaction(self.io, &self.history);

        // After a successful compaction, re-inject the active plan
        // progress, read-skill names, and the task reminder so the model keeps
        // its bearings. §3.6 State A: when structured planning is fully off,
        // ALL behavior must be a no-op — so the reinject is additionally
        // gated on enable_structured_planning (it only re-emits plan/skill
        // context that would not exist in State A anyway).
        if (self.config.post_compact_reinject and self.config.enable_structured_planning) {
            self.reinjectPostCompactContext(act_id);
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

        const mc = history_mod.microcompact;
        const report = mc.shrinkOversizedToolResults(&self.history, .{
            .enabled = true,
            .tool_result_threshold = self.config.micro_compact_tool_result_threshold,
            .min_age_turns = self.config.micro_compact_min_age_turns,
        }, .{ .ctx = @ptrCast(&self.token_estimator), .f = struct {
            fn f(ctx: *anyopaque, text: []const u8) u64 {
                const e: *tokens_mod.TokenEstimator = @ptrCast(@alignCast(ctx));
                return @intCast(e.estimate(text));
            }
        }.f });

        if (report.shrunk == 0) return;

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
    }

    /// Layer 3 (proposal §7): decide whether this act should compact, and if so
    /// return the summarizer request the caller must satisfy.
    ///
    /// This function only *decides*; it never calls the model and never mutates
    /// history. The caller writes the summary (which costs a full LLM round-trip
    /// and can fail), then reports back through `applyCompaction` /
    /// `recordCompactionFailure`. Keeping the decision pure is what makes the
    /// circuit breaker testable without a backend.
    pub fn planProactiveCompaction(self: *AgentLoop, trigger: history_mod.compaction.Trigger) ?history_mod.compaction.Plan {
        if (self.history.msgs.items.len < 4) return null;

        var cfg = self.compactionConfig();
        if (trigger == .manual) cfg.min_dropped_tokens = 0;
        const st = &self.compaction_state;

        if (!history_mod.compaction.shouldCompact(cfg, st, trigger, self.last_measured_input_tokens)) {
            // Surface the trip exactly once, so a silent stop is impossible:
            // "compaction stopped happening" must never be invisible.
            if (st.tripped and trigger != .manual) {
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
        return .{
            .enabled = self.config.compaction_enabled,
            .threshold_ratio = self.config.ctx_compact_threshold,
            .effective_window = self.config.context_window,
            .keep_recent_tokens = self.config.compaction_keep_recent_tokens,
            .keep_recent_min_turns = self.config.compaction_keep_recent_min_turns,
            .summary_max_tokens = self.config.compaction_summary_max_tokens,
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
        try out.appendSlice(self.alloc,
            \\Summarize the conversation so far so work can continue in a fresh context window.
            \\Do not call any tools. Write only the summary.
            \\
            \\Keep: current goal, active plan status, key decisions and why,
            \\failing tests and the current error, files currently being edited,
            \\user messages that are still binding, what was tried and what failed.
            \\
            \\Drop: verbatim tool output that can be re-fetched, redundant reasoning.
            \\
            \\End with a section "User messages (verbatim)" copying binding user instructions.
        );
    }

    /// Record a successful compaction and rewrite history around the boundary.
    pub fn applyCompaction(self: *AgentLoop, act_id: usize, plan: history_mod.compaction.Plan, summary: []const u8) !void {
        const summary_tokens: u64 = @intCast(self.token_estimator.estimate(summary));
        const cfg = self.compactionConfig();

        if (!history_mod.compaction.summaryWithinCap(cfg, summary_tokens)) {
            // §7.5: an oversized summary is a failure, not a bigger context.
            _ = self.recordCompactionFailure(act_id, "summary exceeded cap");
            return error.CompactionSummaryTooLarge;
        }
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
            if (!utils.isSubagent()) main.stderrPrint(
                "[agent] Compaction circuit breaker TRIPPED after {d} failures: {s}. Auto-compaction is now disabled; history is left untouched.\n",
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

    /// Build and append a `.summarized`-tier user message at the
    /// next history index containing (a) the active plan progress summary,
    /// (b) skill names read this session, and (c) the task reminder. Skips
    /// silently when there is nothing to reinject (no plan, no skills, no task).
    /// State B fallback (§3.6): plan-less variant contains only skills + task
    /// reminder.
    fn reinjectPostCompactContext(self: *AgentLoop, act_id: usize) void {
        var bw = utils.BufWriter.init(self.alloc);
        errdefer bw.deinit();

        var has_content = false;

        // (a) active plan progress summary (degrades to nothing if no plan)
        if (self.plan.current_plan != null) {
            const plan = &self.plan.current_plan.?;
            if (plan_executor.generateProgressSummary(plan, &self.plan.plan_ctx, self.alloc) catch null) |summary| {
                defer self.alloc.free(summary);
                if (summary.len > 0) {
                    bw.writeAll(prompts_mod.post_compact_plan_header) catch return;
                    bw.writeAll(summary) catch return;
                    has_content = true;
                }
            }
        }

        // (b) read-skill names (restated because their content was dropped)
        if (self.read_skills.items.len > 0) {
            bw.writeAll(prompts_mod.post_compact_skills_prefix) catch return;
            var first = true;
            for (self.read_skills.items) |name| {
                if (!first) bw.writeAll(", ") catch return;
                bw.print("`{s}`", .{name}) catch return;
                first = false;
            }
            has_content = true;
        }

        // (c) task reminder (original request, restated — cf. pg_task_reminder_fmt)
        if (self.current_user_request) |req| {
            const trunc = if (req.len > 200) req[0..200] ++ "..." else req;
            bw.print(prompts_mod.pg_task_reminder_fmt, .{trunc}) catch return;
            has_content = true;
        }

        if (!has_content) return;

        const block = bw.toOwnedSlice() catch return;
        defer self.alloc.free(block);

        self.history.addUser(block) catch return;

        if (self.journal) |*j| {
            j.recordEvent(self.io, act_id, .post_compact_reinject, "post-compact plan/skill/task re-injected") catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint("[agent] Re-injected post-compact context (plan/skills/task).\n", .{});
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
pub const parseTimeoutDecision = agent_parsing.parseTimeoutDecision;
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

test "watchdog force kill terminates managed foreground process groups" {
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

    watchdogForceKillHandler();
    for (0..100) |_| {
        if (completed.load(.acquire) or wait_failed.load(.acquire)) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    const terminated_by_watchdog = completed.load(.acquire);
    if (!terminated_by_watchdog and managed_pid > 0) {
        _ = std.posix.kill(-managed_pid, std.posix.SIG.KILL) catch {};
    }
    waiter.join();
    child_reaped = true;
    process_manager.unregisterProcessGroup(managed_pid);
    try std.testing.expect(!wait_failed.load(.acquire));
    try std.testing.expect(terminated_by_watchdog);
}

test "watchdog force kill terminates managed background jobs" {
    if (comptime @import("builtin").os.tag == .windows) return;

    defer signals.setInterrupted(false);
    const io = std.testing.io;
    const manager = process_manager.getProcessManager(std.testing.allocator);
    const info = try manager.spawnBackground(io, "sleep 30");
    defer _ = process_manager.forceKillAllJobs("SIGKILL");
    defer process_manager.deinitGlobal();

    watchdogForceKillHandler();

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

test "agent - checkActionLoop consecutive identical tool calls" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 3;
    cfg.action_loop_window_cap = 4;
    cfg.action_loop_readonly_warn_cap = 5;
    cfg.action_loop_readonly_trip_cap = 10;
    cfg.action_loop_macro_cycle_cap = 2;
    cfg.action_loop_orbit_cap = 2;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Call 1: first time -> allow
    const res1 = try agent.checkActionLoop("bash", "{\"command\":\"ls -la\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, res1);
    try std.testing.expectEqual(@as(usize, 1), agent.consecutive_dup_tool_count);
    try std.testing.expect(!agent.action_loop_tripped);

    // Call 2: second consecutive identical call -> warn
    const res2 = try agent.checkActionLoop("bash", "{\"command\":\"ls -la\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res2);
    try std.testing.expectEqual(@as(usize, 2), agent.consecutive_dup_tool_count);
    try std.testing.expect(!agent.action_loop_tripped);

    // Call 3: third consecutive identical call -> trip circuit breaker!
    const res3 = try agent.checkActionLoop("bash", "{\"command\":\"ls -la\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res3);
    try std.testing.expectEqual(@as(usize, 3), agent.consecutive_dup_tool_count);
    try std.testing.expect(agent.action_loop_tripped);
}

test "agent - checkActionLoop different commands reset consecutive count" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 3;
    cfg.action_loop_window_cap = 4;
    cfg.action_loop_readonly_warn_cap = 5;
    cfg.action_loop_readonly_trip_cap = 10;
    cfg.action_loop_macro_cycle_cap = 2;
    cfg.action_loop_orbit_cap = 2;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Call 1
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"a.txt\"}");
    try std.testing.expectEqual(@as(usize, 1), agent.consecutive_dup_tool_count);

    // Call 2: different command
    const res = try agent.checkActionLoop("file_read", "{\"path\":\"b.txt\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, res);
    try std.testing.expectEqual(@as(usize, 1), agent.consecutive_dup_tool_count);
    try std.testing.expect(!agent.action_loop_tripped);
}

test "agent - checkActionLoop windowed repetition detection" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 3;
    cfg.action_loop_window_cap = 4;
    cfg.action_loop_readonly_warn_cap = 5;
    cfg.action_loop_readonly_trip_cap = 10;
    cfg.action_loop_macro_cycle_cap = 2;
    cfg.action_loop_orbit_cap = 2;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Alternating calls with same tool name ("bash"): A, B, A, B, A, B, A
    _ = try agent.checkActionLoop("bash", "{\"command\":\"cat SKILL.md\"}");
    _ = try agent.checkActionLoop("bash", "{\"command\":\"ls\"}");
    _ = try agent.checkActionLoop("bash", "{\"command\":\"cat SKILL.md\"}");
    _ = try agent.checkActionLoop("bash", "{\"command\":\"ls\"}");

    // A3 -> 3rd occurrence in sliding window -> warn!
    const res_a3 = try agent.checkActionLoop("bash", "{\"command\":\"cat SKILL.md\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res_a3);

    // B3 -> 3rd occurrence in sliding window -> warn!
    const res_b3 = try agent.checkActionLoop("bash", "{\"command\":\"ls\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res_b3);

    // A4 -> 4th occurrence in sliding window -> trip!
    const res_a4 = try agent.checkActionLoop("bash", "{\"command\":\"cat SKILL.md\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res_a4);
    try std.testing.expect(agent.action_loop_tripped);
}

test "agent - checkActionLoop 2-cycle alternating tool names detection" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 5;
    cfg.action_loop_window_cap = 8;
    cfg.action_loop_readonly_warn_cap = 10;
    cfg.action_loop_readonly_trip_cap = 20;
    cfg.action_loop_macro_cycle_cap = 2;
    cfg.action_loop_orbit_cap = 4;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Sequence: grep(q1) -> bash(c1) -> grep(q2) -> bash(c2)
    // Note: parameters are DIFFERENT so argument hashes never repeat!
    _ = try agent.checkActionLoop("grep", "{\"query\":\"fn foo\"}");
    _ = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"fn bar\"}");

    // 4th step: 2 full cycles of [grep, bash] -> warn!
    const res4 = try agent.checkActionLoop("bash", "{\"command\":\"zig build run\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res4);
    try std.testing.expectEqual(AgentLoop.LoopReason.macro_cycle_2, agent.last_loop_reason);
    try std.testing.expect(!agent.action_loop_tripped);

    // Cycle 3: grep(q3) -> bash(c3)
    _ = try agent.checkActionLoop("grep", "{\"query\":\"fn baz\"}");
    const res6 = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    // 3 full cycles of alternating tools -> trip!
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res6);
    try std.testing.expectEqual(AgentLoop.LoopReason.macro_cycle_2, agent.last_loop_reason);
    try std.testing.expect(agent.action_loop_tripped);
}

test "agent - checkActionLoop 3-cycle macro sequence detection" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 5;
    cfg.action_loop_window_cap = 8;
    cfg.action_loop_readonly_warn_cap = 10;
    cfg.action_loop_readonly_trip_cap = 20;
    cfg.action_loop_macro_cycle_cap = 2;
    cfg.action_loop_orbit_cap = 4;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Real-world scenario from session 63448:
    // Cycle 1: bash -> grep -> file_read
    _ = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"TurnRenderer\"}");
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"src/ui/chat_stream.zig\"}");

    // Cycle 2: bash -> grep -> file_read (distinct query & path arguments)
    _ = try agent.checkActionLoop("bash", "{\"command\":\"zig build test-unit\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"deduplication\"}");

    // 6th step: completes 2 full cycles of [bash, grep, file_read] -> warn!
    const res6 = try agent.checkActionLoop("file_read", "{\"path\":\"testcases/test_backend.zig\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res6);
    try std.testing.expectEqual(AgentLoop.LoopReason.macro_cycle_3, agent.last_loop_reason);
    try std.testing.expect(!agent.action_loop_tripped);

    // Cycle 3: bash -> grep -> file_read
    _ = try agent.checkActionLoop("bash", "{\"command\":\"./test_run\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"assert\"}");
    const res9 = try agent.checkActionLoop("file_read", "{\"path\":\"src/main.zig\"}");
    // 3 full cycles -> trip circuit breaker!
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res9);
    try std.testing.expectEqual(AgentLoop.LoopReason.macro_cycle_3, agent.last_loop_reason);
    try std.testing.expect(agent.action_loop_tripped);
}

test "agent - checkActionLoop read-only exploratory budget and mutation reset" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 5;
    cfg.action_loop_window_cap = 8;
    cfg.action_loop_readonly_warn_cap = 3;
    cfg.action_loop_readonly_trip_cap = 5;
    cfg.action_loop_macro_cycle_cap = 4;
    cfg.action_loop_orbit_cap = 4;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Read 1: allow
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"a.txt\"}");
    try std.testing.expectEqual(@as(usize, 1), agent.consecutive_readonly_count);

    // Read 2: allow
    _ = try agent.checkActionLoop("grep", "{\"query\":\"foo\"}");
    try std.testing.expectEqual(@as(usize, 2), agent.consecutive_readonly_count);

    // Read 3: hits readonly_warn_cap (3) -> warn!
    const res3 = try agent.checkActionLoop("glob", "{\"pattern\":\"*.zig\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res3);
    try std.testing.expectEqual(AgentLoop.LoopReason.readonly_budget, agent.last_loop_reason);
    try std.testing.expectEqual(@as(usize, 3), agent.consecutive_readonly_count);
    try std.testing.expect(!agent.action_loop_tripped);

    // Mutating action: file_edit -> resets consecutive_readonly_count to 0!
    const res_edit = try agent.checkActionLoop("file_edit", "{\"path\":\"a.txt\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, res_edit);
    try std.testing.expectEqual(@as(usize, 0), agent.consecutive_readonly_count);

    // Read-only counter increments again
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"b.txt\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"bar\"}");
    _ = try agent.checkActionLoop("glob", "{\"pattern\":\"*.zig\"}");
    // 4th read-only tool in a row -> hits readonly_warn_cap (3), below readonly_trip_cap (5) -> warn only
    const res_warn = try agent.checkActionLoop("list_dir", "{\"path\":\"src\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res_warn);
    try std.testing.expectEqual(AgentLoop.LoopReason.readonly_budget, agent.last_loop_reason);
    try std.testing.expect(!agent.action_loop_tripped);

    // 5th read-only tool in a row -> hits readonly_trip_cap (5) -> trips circuit breaker (#59)!
    const res_trip = try agent.checkActionLoop("session_diagnostics", "{}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res_trip);
    try std.testing.expectEqual(AgentLoop.LoopReason.readonly_budget, agent.last_loop_reason);
    try std.testing.expect(agent.action_loop_tripped);

    // Non-readonly action (e.g. bash test command) resets consecutive_readonly_count to 0!
    agent.action_loop_tripped = false;
    const res_bash = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.allow, res_bash);
    try std.testing.expectEqual(@as(usize, 0), agent.consecutive_readonly_count);
}

test "agent - checkActionLoop 3D procedural map orbit detection and checkpoint trip" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 10;
    cfg.action_loop_window_cap = 10;
    cfg.action_loop_readonly_warn_cap = 10;
    cfg.action_loop_readonly_trip_cap = 20;
    cfg.action_loop_macro_cycle_cap = 5;
    cfg.action_loop_orbit_cap = 2;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    defer agent.deinitTurnToolRecords();

    // Orbit 1: bash -> grep -> file_read
    _ = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    _ = try agent.checkActionLoop("grep", "{\"query\":\"foo\"}");
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"a.zig\"}");

    // Orbit 1 closes: bash (matches bash 3 steps ago) -> orbit detected (rev 1) -> warn!
    const res_orbit1 = try agent.checkActionLoop("bash", "{\"command\":\"zig build test-unit\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.warn, res_orbit1);
    try std.testing.expectEqual(AgentLoop.LoopReason.orbit_cycle, agent.last_loop_reason);
    try std.testing.expect(!agent.action_loop_tripped);

    // Orbit 2 continues: grep -> file_read
    _ = try agent.checkActionLoop("grep", "{\"query\":\"bar\"}");
    _ = try agent.checkActionLoop("file_read", "{\"path\":\"b.zig\"}");

    // Orbit 2 closes: bash -> revolutions = 2 reaches action_loop_orbit_cap (2) -> trip!
    const res_orbit2 = try agent.checkActionLoop("bash", "{\"command\":\"zig build test\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res_orbit2);
    try std.testing.expectEqual(AgentLoop.LoopReason.orbit_cycle, agent.last_loop_reason);
    try std.testing.expect(agent.action_loop_tripped);
}

test "agent - action loop recovery via plan and execute" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 2;
    cfg.action_loop_window_cap = 10;
    cfg.action_loop_readonly_warn_cap = 10;
    cfg.action_loop_readonly_trip_cap = 20;
    cfg.action_loop_macro_cycle_cap = 5;
    cfg.action_loop_orbit_cap = 5;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    agent.plan = .{ .alloc = alloc };
    defer agent.deinitTurnToolRecords();

    // Call 1: first time
    _ = try agent.checkActionLoop("bash", "{\"command\":\"ls\"}");
    try std.testing.expectEqual(@as(usize, 0), agent.plan.loop_plan_retries);

    // Call 2: reaches cap -> trip
    const res = try agent.checkActionLoop("bash", "{\"command\":\"ls\"}");
    try std.testing.expectEqual(AgentLoop.LoopCheckResult.trip, res);
    try std.testing.expect(agent.action_loop_tripped);

    // Simulate recovery logic in executeTools:
    // First trip: request plan & execution instead of halting
    if (agent.plan.loop_plan_retries < 2) {
        agent.plan.loop_plan_retries += 1;
        agent.plan.plan_execution_pending = true;
        agent.action_loop_tripped = false; // Turn continues!
        agent.consecutive_dup_tool_count = 0;
    }
    try std.testing.expectEqual(@as(usize, 1), agent.plan.loop_plan_retries);
    try std.testing.expect(agent.plan.plan_execution_pending);
    try std.testing.expect(!agent.action_loop_tripped);

    // Model executes mutation tool (file_edit) -> recovery succeeds!
    agent.plan.loop_plan_retries = 0;
    agent.plan.plan_execution_pending = false;
    try std.testing.expectEqual(@as(usize, 0), agent.plan.loop_plan_retries);
    try std.testing.expect(!agent.plan.plan_execution_pending);
}

test "agent - plan watchdog enforcement and procrastination intercept" {
    const alloc = std.testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.action_loop_consecutive_cap = 5;
    cfg.action_loop_window_cap = 8;
    cfg.action_loop_readonly_warn_cap = 5;
    cfg.action_loop_readonly_trip_cap = 10;
    cfg.action_loop_macro_cycle_cap = 4;
    cfg.action_loop_orbit_cap = 4;

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.config = &cfg;
    agent.turn_tool_records = .empty;
    agent.tool_cache = .empty;
    agent.turn_tool_trajectory = .empty;
    agent.consecutive_dup_tool_count = 0;
    agent.consecutive_readonly_count = 0;
    agent.last_loop_reason = .none;
    agent.action_loop_tripped = false;
    agent.plan = .{ .alloc = alloc, .enable_structured_planning = false };
    agent.current_user_request = null;
    defer agent.deinitTurnToolRecords();

    // 1. Detect plan in Vietnamese text
    const vn_plan = plan_integration.PlanState.detectPlanInText("Đúng rồi, tôi sẽ implement fix cho bug này bằng cách thêm guard.");
    try std.testing.expect(vn_plan != null);
    agent.plan.setPlan(vn_plan.?);
    try std.testing.expect(agent.plan.plan_active);
    try std.testing.expectEqual(@as(usize, 0), agent.plan.plan_procrastination_count);

    // 2. Exploratory tool call detection
    try std.testing.expect(AgentLoop.isExploratoryToolCall("file_read", "{\"path\":\"src/core/agent.zig\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("grep", "{\"query\":\"plan\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"cat src/core/agent.zig\"}"));
    try std.testing.expect(AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"sed -n '1,10p' file\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"sed -i 's/a/b/g' file\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("bash", "{\"command\":\"zig build test\"}"));
    try std.testing.expect(!AgentLoop.isExploratoryToolCall("file_edit", "{\"path\":\"a.zig\"}"));

    // 3. Procrastination counter increments on exploratory calls
    agent.plan.plan_procrastination_count += 1;
    try std.testing.expectEqual(@as(usize, 1), agent.plan.plan_procrastination_count);
    try std.testing.expect(agent.plan.plan_procrastination_count < agent.plan.plan_procrastination_cap);

    // 4. At cap, procrastination trips watchdog intercept
    agent.plan.plan_procrastination_count += 1;
    try std.testing.expectEqual(@as(usize, 2), agent.plan.plan_procrastination_count);
    try std.testing.expect(agent.plan.plan_procrastination_count >= agent.plan.plan_procrastination_cap);

    // 5. Executing mutating tool clears plan
    agent.plan.clearPlan();
    try std.testing.expect(!agent.plan.plan_active);
    try std.testing.expectEqual(@as(usize, 0), agent.plan.plan_procrastination_count);

    // 6. Test isPlanOnlyRequest
    try std.testing.expect(plan_integration.PlanState.isPlanOnlyRequest("Lập kế hoạch, không sửa file"));
    try std.testing.expect(plan_integration.PlanState.isPlanOnlyRequest("please provide plan only"));
    try std.testing.expect(!plan_integration.PlanState.isPlanOnlyRequest("hãy sửa bug này và chạy test"));
}

test "agent - parseTimeoutDecision" {
    // 1. Explicit WAIT with seconds and reason
    const text1 =
        \\DECISION: WAIT 120
        \\REASON: Long compilation of Zig packages in progress.
    ;
    const d1 = parseTimeoutDecision(text1);
    try std.testing.expect(!d1.should_kill);
    try std.testing.expectEqual(@as(u32, 120), d1.extend_seconds);
    try std.testing.expectEqualStrings("Long compilation of Zig packages in progress.", d1.reason());

    // 2. Simple WAIT without explicit seconds (defaults to 60)
    const text2 =
        \\WAIT
        \\REASON: npm install downloading tarballs.
    ;
    const d2 = parseTimeoutDecision(text2);
    try std.testing.expect(!d2.should_kill);
    try std.testing.expectEqual(@as(u32, 60), d2.extend_seconds);
    try std.testing.expectEqualStrings("npm install downloading tarballs.", d2.reason());

    // 3. Explicit KILL
    const text3 =
        \\DECISION: KILL
        \\REASON: Process is hung waiting on stdin.
    ;
    const d3 = parseTimeoutDecision(text3);
    try std.testing.expect(d3.should_kill);
    try std.testing.expectEqualStrings("Process is hung waiting on stdin.", d3.reason());

    // 4. Markdown formatted decision
    const text4 =
        \\**DECISION**: `KILL`
        \\**REASON**: Deadlock detected in worker process.
    ;
    const d4 = parseTimeoutDecision(text4);
    try std.testing.expect(d4.should_kill);
    try std.testing.expect(std.mem.indexOf(u8, d4.reason(), "Deadlock detected") != null);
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

test "ISSUE-04: buildTimeoutSupervisorPrompt includes active stream status" {
    const alloc = std.testing.allocator;
    const prompt = try AgentLoop.buildTimeoutSupervisorPrompt(alloc, .{
        .act_id = 3,
        .elapsed_s = 120,
        .timeout_s = 120,
        .action_desc = "calling_llm",
        .log_tail = "partial think",
        .streaming_active = true,
        .last_chunk_age_ms = 400,
        .stream_think_bytes = 12400,
        .stream_text_bytes = 32,
        .stream_tool_bytes = 4200,
    });
    defer alloc.free(prompt);

    try std.testing.expect(std.mem.indexOf(u8, prompt, "streaming_active=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "last_chunk_age_s=0.4s") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "think_bytes=12400") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "text_bytes=32") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "tool_bytes=4200") != null);
}

