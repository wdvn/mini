//! config/dotenv.zig — Environment file (.env, config.json) and provider profile loader.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("../utils.zig");
const main = @import("../../main.zig");
const provider_mod = @import("../../backends/provider.zig");
const types_mod = @import("types.zig");
const JsonConfig = types_mod.JsonConfig;
const JsonProviderConfig = types_mod.JsonProviderConfig;

/// Loads environment variables from .env files in priority order:
///   1. $MINI_ENV_FILE — explicit path
///   2. ~/.mini/.env   — user-level (legacy fallback; preferred: ~/.mini/config.json)
///
/// Workspace-level dotenv files (`<workspace_root>/.env`, `<workspace_root>/.agent/.env`)
/// are intentionally NOT read: project settings belong in `.agent/config.json`, which keeps
/// a single, documented source of truth per scope.
pub fn loadDotEnvFiles(env_map: *std.process.Environ.Map, io: std.Io, home: ?[]const u8) void {
    // PSEUDOCODE:
    // 1. Gather candidate .env paths: MINI_ENV_FILE, MINI_HOME/.env (or ~/.mini/.env)
    // 2. Call tryLoadFile on each existing candidate
    var paths: [2][512]u8 = undefined;
    var path_lens: [2]usize = .{ 0, 0 };
    var n: usize = 0;

    if (env_map.get("MINI_ENV_FILE")) |explicit| {
        if (explicit.len > 0 and explicit.len < 512) {
            @memcpy(paths[n][0..explicit.len], explicit);
            path_lens[n] = explicit.len;
            n += 1;
        }
    }

    if (env_map.get("MINI_HOME")) |mh| {
        if (mh.len > 0) {
            const p = std.fmt.bufPrint(&paths[n], "{s}/.env", .{mh}) catch "";
            path_lens[n] = p.len;
            if (p.len > 0) n += 1;
        }
    } else if (home) |h| {
        const p = std.fmt.bufPrint(&paths[n], "{s}/.mini/.env", .{h}) catch "";
        path_lens[n] = p.len;
        if (p.len > 0) n += 1;
    }

    for (0..n) |i| {
        tryLoadFile(env_map, io, paths[i][0..path_lens[i]]);
    }
}

pub fn loadJsonConfigFiles(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io, home: ?[]const u8) void {
    // PSEUDOCODE:
    // 1. Check MINI_CONFIG_FILE (explicit --config override)
    // 2. Check MINI_AGENT_FOLDER/config.json
    // 3. Check MINI_HOME/config.json or ~/.mini/config.json
    if (env_map.get("MINI_CONFIG_FILE")) |explicit_cfg| {
        if (explicit_cfg.len > 0) {
            loadExplicitJsonConfig(alloc, env_map, io, explicit_cfg);
            return;
        }
    }

    if (env_map.get("MINI_AGENT_FOLDER")) |agent_dir| {
        if (agent_dir.len > 0) {
            var json_path_buf: [512]u8 = undefined;
            if (std.fmt.bufPrint(&json_path_buf, "{s}/config.json", .{agent_dir})) |jp| {
                tryLoadJsonConfig(alloc, env_map, io, jp);
            } else |_| {}
        }
    }

    if (env_map.get("MINI_HOME")) |mh| {
        if (mh.len > 0) {
            var json_path_buf: [512]u8 = undefined;
            if (std.fmt.bufPrint(&json_path_buf, "{s}/config.json", .{mh})) |jp| {
                tryLoadJsonConfig(alloc, env_map, io, jp);
            } else |_| {}
        }
    } else if (home) |h| {
        var json_path_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(&json_path_buf, "{s}/.mini/config.json", .{h})) |jp| {
            tryLoadJsonConfig(alloc, env_map, io, jp);
        } else |_| {}
    }
}

pub fn loadDotEnv(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io) void {
    // PSEUDOCODE:
    // 1. Load .env file candidates
    // 2. Load config.json file candidates
    // 3. Load active provider configuration and adapter
    const home = env_map.get("HOME");
    loadDotEnvFiles(env_map, io, home);
    loadJsonConfigFiles(alloc, env_map, io, home);
    loadActiveProviderConfig(alloc, env_map, io);
}

pub fn setEnvInt(comptime T: type, env_map: *std.process.Environ.Map, key: []const u8, val: T) usize {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch return 0;
    return setEnvDefault(env_map, key, s);
}

pub fn setEnvFloat(env_map: *std.process.Environ.Map, key: []const u8, val: f64) usize {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d:.4}", .{val}) catch return 0;
    return setEnvDefault(env_map, key, s);
}

pub fn setEnvBool(env_map: *std.process.Environ.Map, key: []const u8, val: bool) usize {
    return setEnvDefault(env_map, key, if (val) "1" else "0");
}

pub fn setEnvDefault(env_map: *std.process.Environ.Map, key: []const u8, val: []const u8) usize {
    if (env_map.get(key) != null) return 0;
    env_map.put(key, val) catch return 0;
    return 1;
}

pub fn tryLoadFile(env_map: *std.process.Environ.Map, io: std.Io, path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, path, .{}) catch return;
    defer file.close(io);

    var buf: [16384]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const r = file.readStreaming(io, &.{buf[total..]}) catch break;
        if (r == 0) break;
        total += r;
    }

    var loaded: usize = 0;
    var lines = std.mem.splitScalar(u8, buf[0..total], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        // Strip "export " prefix
        const eff = if (std.mem.startsWith(u8, line, "export "))
            std.mem.trim(u8, line["export ".len..], " \t")
        else
            line;

        const eq = std.mem.indexOfScalar(u8, eff, '=') orelse continue;
        const key = std.mem.trim(u8, eff[0..eq], " \t");
        var val = std.mem.trim(u8, eff[eq + 1 ..], " \t");

        // Strip surrounding quotes
        if (val.len >= 2) {
            if ((val[0] == '"' and val[val.len - 1] == '"') or
                (val[0] == '\'' and val[val.len - 1] == '\''))
                val = val[1 .. val.len - 1];
        }

        if (key.len == 0 or key.len > 255 or val.len > 4095) continue;

        // Do not overwrite if already present in shell env
        if (env_map.get(key) != null) continue;
        env_map.put(key, val) catch continue;
        loaded += 1;
    }

    if (loaded > 0) {
        if (!utils.isSubagent()) main.stderrPrint("[config] Loaded {d} vars from {s}\n", .{ loaded, path });
    }
}

pub fn applyGeneralAndModelJsonConfig(cfg: *const JsonConfig, env_map: *std.process.Environ.Map) usize {
    var count: usize = 0;
    if (cfg.execution_mode) |val| count += setEnvDefault(env_map, "MINI_EXECUTION_MODE", val);
    if (cfg.mini_protocol orelse cfg.openai_protocol) |val| count += setEnvDefault(env_map, "MINI_PROTOCOL", val);
    if (cfg.mini_llm_url) |val| count += setEnvDefault(env_map, "MINI_LLM_URL", val);
    if (cfg.openai_compat_url) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_URL", val);
    if (cfg.mini_llm_api_key) |val| count += setEnvDefault(env_map, "MINI_LLM_API_KEY", val);
    if (cfg.openai_compat_api_key) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_API_KEY", val);
    if (cfg.openai_compat_api_header) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_API_HEADER", val);
    if (cfg.mini_model) |val| count += setEnvDefault(env_map, "MINI_MODEL", val);
    if (cfg.openai_compat_model) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_MODEL", val);
    if (cfg.openai_compat_use_completion_tokens) |val| count += setEnvBool(env_map, "MINI_USE_COMPLETION_TOKENS", val);
    if (cfg.mini_provider_js orelse cfg.openai_compat_provider_js) |val| count += setEnvDefault(env_map, "MINI_PROVIDER_JS", val);
    if (cfg.mini_provider) |val| count += setEnvDefault(env_map, "MINI_PROVIDER", val);
    if (cfg.openai_compat_provider orelse cfg.openai_provider) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER", val);
    if (cfg.anthropic_api_key) |val| count += setEnvDefault(env_map, "ANTHROPIC_API_KEY", val);
    if (cfg.claude_model) |val| count += setEnvDefault(env_map, "CLAUDE_MODEL", val);
    if (cfg.ollama_host) |val| count += setEnvDefault(env_map, "OLLAMA_HOST", val);
    if (cfg.ollama_model) |val| count += setEnvDefault(env_map, "OLLAMA_MODEL", val);
    if (cfg.max_tokens) |val| count += setEnvInt(u32, env_map, "MINI_MAX_TOKENS", val);
    if (cfg.tool_allowlist) |val| count += setEnvDefault(env_map, "MINI_TOOL_ALLOWLIST", val);
    if (cfg.tool_blocklist) |val| count += setEnvDefault(env_map, "MINI_TOOL_BLOCKLIST", val);
    if (cfg.deferred_tool_loading) |val| count += setEnvBool(env_map, "MINI_DEFERRED_TOOLS", val);
    return count;
}

pub fn applyThinkingAndMemActJsonConfig(cfg: *const JsonConfig, env_map: *std.process.Environ.Map) usize {
    var count: usize = 0;
    if (cfg.reasoning_effort) |val| count += setEnvDefault(env_map, "MINI_REASONING_EFFORT", val);
    if (cfg.reasoning_effort_disabled) |val| count += setEnvBool(env_map, "MINI_REASONING_EFFORT_DISABLED", val);
    if (cfg.reasoning_max_tokens) |val| count += setEnvInt(u32, env_map, "MINI_REASONING_MAX_TOKENS", val);
    if (cfg.slow_turn_threshold_secs) |val| count += setEnvInt(u32, env_map, "MINI_SLOW_TURN_THRESHOLD_SECS", val);
    if (cfg.thinking_budget_tokens) |val| count += setEnvInt(u32, env_map, "MINI_THINKING_BUDGET", val);
    if (cfg.thinking_temperature) |val| count += setEnvFloat(env_map, "MINI_THINKING_TEMPERATURE", val);
    if (cfg.max_tokens_continue_cap) |val| count += setEnvInt(usize, env_map, "MINI_MAX_TOKENS_CONTINUE_CAP", val);
    if (cfg.dynamic_thinking_enabled) |val| count += setEnvBool(env_map, "MINI_DYNAMIC_THINKING", val);
    if (cfg.drop_thinking_in_history) |val| count += setEnvBool(env_map, "MINI_DROP_THINKING_IN_HISTORY", val);
    if (cfg.memact_enabled) |val| count += setEnvBool(env_map, "MINI_MEMACT_ENABLED", val);
    if (cfg.context_window) |val| count += setEnvInt(u32, env_map, "MINI_CONTEXT_WINDOW", val);
    if (cfg.ctx_safety_margin) |val| count += setEnvFloat(env_map, "MINI_CTX_SAFETY_MARGIN", val);
    if (cfg.ctx_compact_threshold) |val| count += setEnvFloat(env_map, "MINI_CTX_COMPACT_THRESHOLD", val);
    if (cfg.memact_top_k) |val| count += setEnvInt(u32, env_map, "MINI_MEMACT_TOP_K", val);
    if (cfg.memact_memory_budget) |val| count += setEnvInt(u32, env_map, "MINI_MEMACT_MEMORY_BUDGET", val);
    if (cfg.memact_extract) |val| count += setEnvDefault(env_map, "MINI_MEMACT_EXTRACT", val);
    if (cfg.memact_expansion) |val| count += setEnvBool(env_map, "MINI_MEMACT_EXPANSION", val);
    if (cfg.memory_dir) |val| count += setEnvDefault(env_map, "MINI_MEMORY_DIR", val);
    if (cfg.memact_pg_enabled) |val| count += setEnvBool(env_map, "MINI_MEMACT_PG_ENABLED", val);
    if (cfg.memact_pg_advisory) |val| count += setEnvBool(env_map, "MINI_MEMACT_PG_ADVISORY", val);
    if (cfg.memact_pg_h) |val| count += setEnvInt(u32, env_map, "MINI_MEMACT_PG_H", val);
    if (cfg.memact_pg_w) |val| count += setEnvInt(u32, env_map, "MINI_MEMACT_PG_W", val);
    if (cfg.memact_pg_auto_populate) |val| count += setEnvBool(env_map, "MINI_MEMACT_PG_AUTO_POPULATE", val);
    return count;
}

pub fn applyMediaJsonConfig(cfg: *const JsonConfig, env_map: *std.process.Environ.Map) usize {
    var count: usize = 0;
    if (cfg.budget_max_tokens) |val| count += setEnvInt(usize, env_map, "MINI_BUDGET_MAX_TOKENS", val);
    if (cfg.mcp_config) |val| count += setEnvDefault(env_map, "MINI_MCP_CONFIG", val);
    if (cfg.history_enabled) |val| count += setEnvDefault(env_map, "MINI_NO_HISTORY", if (val) "0" else "1");
    if (cfg.hook_command) |val| count += setEnvDefault(env_map, "MINI_HOOK_COMMAND", val);
    if (cfg.hooks_config_path) |val| count += setEnvDefault(env_map, "MINI_HOOKS_CONFIG", val);
    if (cfg.session_id) |val| count += setEnvDefault(env_map, "MINI_SESSION", val);
    if (cfg.session_file) |val| count += setEnvDefault(env_map, "MINI_SESSION_FILE", val);
    if (cfg.image_input_enabled) |val| count += setEnvBool(env_map, "MINI_IMAGE_INPUT_ENABLED", val);
    if (cfg.image_input_max_per_turn) |val| count += setEnvInt(u8, env_map, "MINI_IMAGE_INPUT_MAX_PER_TURN", val);
    if (cfg.image_input_max_bytes) |val| count += setEnvInt(usize, env_map, "MINI_IMAGE_INPUT_MAX_BYTES", val);
    return count;
}

pub fn applyPlanningJsonConfig(cfg: *const JsonConfig, env_map: *std.process.Environ.Map) usize {
    var count: usize = 0;
    if (cfg.tool_timeout_default_ms) |val| count += setEnvInt(u32, env_map, "MINI_TOOL_TIMEOUT_DEFAULT_MS", val);
    if (cfg.clearing_enabled) |val| count += setEnvBool(env_map, "MINI_CLEARING_ENABLED", val);
    if (cfg.clearing_fallback_on_breaker) |val| count += setEnvBool(env_map, "MINI_CLEARING_FALLBACK_ON_BREAKER", val);
    if (cfg.clearing_trigger_tokens) |val| count += setEnvInt(u64, env_map, "MINI_CLEARING_TRIGGER_TOKENS", val);
    if (cfg.clearing_keep_tool_uses) |val| count += setEnvInt(usize, env_map, "MINI_CLEARING_KEEP_TOOL_USES", val);
    if (cfg.clearing_clear_at_least) |val| count += setEnvInt(u64, env_map, "MINI_CLEARING_CLEAR_AT_LEAST", val);
    if (cfg.clearing_exclude_tools) |val| count += setEnvDefault(env_map, "MINI_CLEARING_EXCLUDE_TOOLS", val);
    if (cfg.micro_compact_enabled) |val| count += setEnvBool(env_map, "MINI_MICRO_COMPACT_ENABLED", val);
    if (cfg.micro_compact_tool_result_threshold) |val| count += setEnvInt(u64, env_map, "MINI_MICRO_COMPACT_TOOL_RESULT_THRESHOLD", val);
    if (cfg.micro_compact_min_age_turns) |val| count += setEnvInt(usize, env_map, "MINI_MICRO_COMPACT_MIN_AGE_TURNS", val);
    if (cfg.compaction_enabled) |val| count += setEnvBool(env_map, "MINI_COMPACTION_ENABLED", val);
    if (cfg.compaction_trigger_ratio) |val| count += setEnvFloat(env_map, "MINI_CTX_COMPACT_THRESHOLD", val);
    if (cfg.compaction_trigger_tokens) |val| count += setEnvInt(u64, env_map, "MINI_COMPACT_TRIGGER_TOKENS", val);
    if (cfg.compaction_keep_recent_tokens) |val| count += setEnvInt(u64, env_map, "MINI_COMPACTION_KEEP_RECENT_TOKENS", val);
    if (cfg.compaction_keep_recent_min_turns) |val| count += setEnvInt(usize, env_map, "MINI_COMPACTION_KEEP_RECENT_MIN_TURNS", val);
    if (cfg.compaction_summary_max_tokens) |val| count += setEnvInt(u64, env_map, "MINI_COMPACTION_SUMMARY_MAX_TOKENS", val);
    if (cfg.compaction_max_consecutive_failures) |val| count += setEnvInt(usize, env_map, "MINI_COMPACTION_MAX_CONSECUTIVE_FAILURES", val);
    if (cfg.compaction_custom_instruction) |val| count += setEnvDefault(env_map, "MINI_COMPACTION_CUSTOM_INSTRUCTION", val);
    if (cfg.compaction_cheap_summarizer) |val| count += setEnvBool(env_map, "MINI_COMPACTION_CHEAP_SUMMARIZER", val);
    if (cfg.repeat_command_threshold) |val| count += setEnvInt(usize, env_map, "MINI_REPEAT_COMMAND_THRESHOLD", val);
    if (cfg.read_only_ratio_guard) |val| count += setEnvFloat(env_map, "MINI_READ_ONLY_RATIO_GUARD", val);
    return count;
}

/// Loads an explicitly requested config file (`--config <path>` or `MINI_CONFIG_FILE`).
///
/// CLI arguments outrank shell environment variables, so values defined by this file
/// overwrite existing env entries — unlike implicitly discovered config files, which
/// only fill gaps (`setEnvDefault`). Path/JSON problems are reported as warnings
/// instead of being silently ignored.
pub fn loadExplicitJsonConfig(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io, path: []const u8) void {
    // PSEUDOCODE:
    // 1. Open and stat the file (<= 64KB); warn and return on any failure
    // 2. Apply JSON categories into a throwaway env map, so only keys the file defines are produced
    // 3. Copy every produced pair into the real env map (put overwrites)
    // 4. Report the applied count
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, path, .{}) catch |e| {
        main.stderrPrint("[config] Warning: cannot open config file '{s}': {s}\n", .{ path, @errorName(e) });
        return;
    };
    defer file.close(io);

    const stat = file.stat(io) catch {
        main.stderrPrint("[config] Warning: cannot stat config file '{s}'\n", .{path});
        return;
    };
    if (stat.size == 0 or stat.size > 64 * 1024) {
        main.stderrPrint("[config] Warning: config file '{s}' is empty or too large ({d} bytes)\n", .{ path, stat.size });
        return;
    }

    const buf = alloc.alloc(u8, @intCast(stat.size)) catch return;
    defer alloc.free(buf);

    const n = utils.readAll(io, file, buf) catch {
        main.stderrPrint("[config] Warning: cannot read config file '{s}'\n", .{path});
        return;
    };

    var parsed = std.json.parseFromSlice(JsonConfig, alloc, buf[0..n], .{ .ignore_unknown_fields = true }) catch {
        main.stderrPrint("[config] Warning: invalid JSON in config file '{s}'\n", .{path});
        return;
    };
    defer parsed.deinit();

    var staged = std.process.Environ.Map.init(alloc);
    defer staged.deinit();
    const cfg = parsed.value;
    _ = applyGeneralAndModelJsonConfig(&cfg, &staged);
    _ = applyThinkingAndMemActJsonConfig(&cfg, &staged);
    _ = applyMediaJsonConfig(&cfg, &staged);
    _ = applyPlanningJsonConfig(&cfg, &staged);

    const keys = staged.keys();
    const values = staged.values();
    for (keys, values) |key, val| env_map.put(key, val) catch continue;

    if (keys.len > 0 and !utils.isSubagent()) {
        main.stderrPrint("[config] Loaded {d} settings from {s} (explicit)\n", .{ keys.len, path });
    }
}

pub fn tryLoadJsonConfig(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io, path: []const u8) void {
    // PSEUDOCODE:
    // 1. Open and stat config JSON file up to 64KB
    // 2. Parse JsonConfig slice
    // 3. Delegate to modular category setters to update env_map
    // 4. Emit loaded count if positive
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, path, .{}) catch return;
    defer file.close(io);

    const stat = file.stat(io) catch return;
    if (stat.size == 0 or stat.size > 64 * 1024) return;

    const buf = alloc.alloc(u8, @intCast(stat.size)) catch return;
    defer alloc.free(buf);

    const n = utils.readAll(io, file, buf) catch return;
    var parsed = std.json.parseFromSlice(JsonConfig, alloc, buf[0..n], .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();

    const cfg = parsed.value;
    var count: usize = 0;
    count += applyGeneralAndModelJsonConfig(&cfg, env_map);
    count += applyThinkingAndMemActJsonConfig(&cfg, env_map);
    count += applyMediaJsonConfig(&cfg, env_map);
    count += applyPlanningJsonConfig(&cfg, env_map);

    if (count > 0 and !utils.isSubagent()) {
        main.stderrPrint("[config] Loaded {d} settings from {s}\n", .{ count, path });
    }
}

pub fn tryLoadProviderJson(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io, path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, path, .{}) catch return false;
    defer file.close(io);

    const stat = file.stat(io) catch return false;
    if (stat.size == 0 or stat.size > 64 * 1024) return false;

    const buf = alloc.alloc(u8, @intCast(stat.size)) catch return false;
    defer alloc.free(buf);

    const n = utils.readAll(io, file, buf) catch return false;
    const data = buf[0..n];

    var parsed = std.json.parseFromSlice(JsonProviderConfig, alloc, data, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();

    const cfg = parsed.value;
    var count: usize = 0;

    if (cfg.protocol) |val| count += setEnvDefault(env_map, "OPENAI_PROTOCOL", val);
    if (cfg.url orelse cfg.base_url) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_URL", val);
    if (cfg.api_key) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_API_KEY", val);
    if (cfg.api_header) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_API_HEADER", val);
    if (cfg.model) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_MODEL", val);
    if (cfg.use_completion_tokens) |val| count += setEnvDefault(env_map, "MINI_USE_COMPLETION_TOKENS", if (val) "1" else "0");
    if (cfg.provider_js) |val| count += setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER_JS", val);

    if (count > 0 and !utils.isSubagent()) {
        main.stderrPrint("[config] Loaded {d} provider setting(s) from {s}\n", .{ count, path });
    }
    return true;
}

pub fn detectActiveProviderKey(env_map: *const std.process.Environ.Map) []const u8 {
    if (env_map.get("OPENAI_COMPAT_PROVIDER") orelse env_map.get("MINI_PROVIDER")) |p| {
        if (p.len > 0) return p;
    }
    if (env_map.get("OPENAI_COMPAT_URL")) |url| {
        const detected = provider_mod.detectFromUrl(url);
        if (!std.mem.eql(u8, detected, "generic")) return detected;
    }
    return "";
}

pub fn resolveProvidersDir(env_map: *const std.process.Environ.Map, dir_buf: *[512]u8) []const u8 {
    if (env_map.get("MINI_HOME")) |mh| {
        if (mh.len == 0) return "";
        return std.fmt.bufPrint(dir_buf, "{s}/providers", .{mh}) catch "";
    }
    if (env_map.get("HOME")) |h| {
        if (h.len == 0) return "";
        return std.fmt.bufPrint(dir_buf, "{s}/.mini/providers", .{h}) catch "";
    }
    return "";
}

pub fn applyProviderProfileFiles(
    alloc: Allocator,
    env_map: *std.process.Environ.Map,
    io: std.Io,
    provider_key: []const u8,
    json_path: []const u8,
    js_path: []const u8,
    has_json: bool,
    has_js: bool,
) void {
    if (has_json) {
        _ = tryLoadProviderJson(alloc, env_map, io, json_path);
        _ = setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER", provider_key);
        if (env_map.get("OPENAI_COMPAT_PROVIDER_JS") == null) {
            _ = setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER_JS", if (has_js) js_path else json_path);
        }
        if (!utils.isSubagent()) main.stderrPrint("[config] Provider profile: auto-loaded {s}\n", .{json_path});
        return;
    }
    if (has_js) {
        _ = setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER", provider_key);
        _ = setEnvDefault(env_map, "OPENAI_COMPAT_PROVIDER_JS", js_path);
        if (!utils.isSubagent()) main.stderrPrint("[config] Provider adapter: auto-loaded {s}\n", .{js_path});
    }
}

pub fn loadActiveProviderConfig(alloc: Allocator, env_map: *std.process.Environ.Map, io: std.Io) void {
    // PSEUDOCODE:
    // 1. Detect provider key from env or URL
    // 2. Resolve providers directory ($MINI_HOME or ~/.mini)
    // 3. Probe existence of <provider>.json and <provider>.js
    // 4. Apply provider profile files if found
    const provider_key = detectActiveProviderKey(env_map);
    if (provider_key.len == 0) return;

    var dir_buf: [512]u8 = undefined;
    const providers_dir = resolveProvidersDir(env_map, &dir_buf);
    if (providers_dir.len == 0) return;

    const cwd = std.Io.Dir.cwd();
    var json_buf: [512]u8 = undefined;
    var js_buf: [512]u8 = undefined;
    const json_path = std.fmt.bufPrint(&json_buf, "{s}/{s}.json", .{ providers_dir, provider_key }) catch return;
    const js_path = std.fmt.bufPrint(&js_buf, "{s}/{s}.js", .{ providers_dir, provider_key }) catch return;

    const has_json = if (cwd.openFile(io, json_path, .{})) |f| blk: {
        f.close(io);
        break :blk true;
    } else |_| false;
    const has_js = if (cwd.openFile(io, js_path, .{})) |f| blk: {
        f.close(io);
        break :blk true;
    } else |_| false;

    applyProviderProfileFiles(alloc, env_map, io, provider_key, json_path, js_path, has_json, has_js);
}
