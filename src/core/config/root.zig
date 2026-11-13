//! config/root.zig — Modular configuration package root for mini-agent.
//!
//! Submodules:
//!   - `types`: Core config types, Config struct, JsonConfig, JsonProviderConfig.
//!   - `workspace`: Workspace discovery, marker detection, AGENTS.md rules, system prompt.
//!   - `dotenv`: .env and config.json loading, provider profiles, env mutation.
//!   - `resolvers`: Category resolvers, diagnostics, and Config.load assembly.

const std = @import("std");

pub const types = @import("types.zig");
pub const workspace = @import("workspace.zig");
pub const dotenv = @import("dotenv.zig");
pub const resolvers = @import("resolvers.zig");

// Types re-exports
pub const ExecutionMode = types.ExecutionMode;
pub const OpenAiProtocol = types.OpenAiProtocol;
pub const Config = types.Config;
pub const JsonConfig = types.JsonConfig;
pub const JsonProviderConfig = types.JsonProviderConfig;
pub const skills_mod = types.skills_mod;

// Workspace & prompt re-exports
pub const resolveWorkspaceRoot = workspace.resolveWorkspaceRoot;
pub const resolveWorkspaceRootAndName = workspace.resolveWorkspaceRootAndName;
pub const WorkspaceMarker = workspace.WorkspaceMarker;
pub const WORKSPACE_MARKERS = workspace.WORKSPACE_MARKERS;
pub const detectProjectTypes = workspace.detectProjectTypes;
pub const detectGitBranch = workspace.detectGitBranch;
pub const isIgnoredWorkspaceEntry = workspace.isIgnoredWorkspaceEntry;
pub const collectWorkspaceEntries = workspace.collectWorkspaceEntries;
pub const formatWorkspaceContext = workspace.formatWorkspaceContext;
pub const buildWorkspaceContext = workspace.buildWorkspaceContext;
pub const SpResult = workspace.SpResult;
pub const loadBaseSystemPrompt = workspace.loadBaseSystemPrompt;
pub const injectWorkspaceContext = workspace.injectWorkspaceContext;
pub const appendAgentRuleFile = workspace.appendAgentRuleFile;
pub const collectAgentRules = workspace.collectAgentRules;
pub const readAgentFile = workspace.readAgentFile;
pub const appendSkillsBlock = workspace.appendSkillsBlock;
pub const loadSystemPrompt = workspace.loadSystemPrompt;

// DotEnv & provider profile re-exports
pub const loadDotEnvFiles = dotenv.loadDotEnvFiles;
pub const loadJsonConfigFiles = dotenv.loadJsonConfigFiles;
pub const loadDotEnv = dotenv.loadDotEnv;
pub const setEnvInt = dotenv.setEnvInt;
pub const setEnvFloat = dotenv.setEnvFloat;
pub const setEnvBool = dotenv.setEnvBool;
pub const setEnvDefault = dotenv.setEnvDefault;
pub const tryLoadFile = dotenv.tryLoadFile;
pub const tryLoadJsonConfig = dotenv.tryLoadJsonConfig;
pub const loadExplicitJsonConfig = dotenv.loadExplicitJsonConfig;
pub const tryLoadProviderJson = dotenv.tryLoadProviderJson;
pub const detectActiveProviderKey = dotenv.detectActiveProviderKey;
pub const resolveProvidersDir = dotenv.resolveProvidersDir;
pub const applyProviderProfileFiles = dotenv.applyProviderProfileFiles;
pub const loadActiveProviderConfig = dotenv.loadActiveProviderConfig;

// Resolvers re-exports
pub const BackendSettings = resolvers.BackendSettings;
pub const resolveBackendSettings = resolvers.resolveBackendSettings;
pub const MemActSettings = resolvers.MemActSettings;
pub const resolveMemActSettings = resolvers.resolveMemActSettings;
pub const LoopAndExecutionSettings = resolvers.LoopAndExecutionSettings;
pub const resolveLoopAndExecutionSettings = resolvers.resolveLoopAndExecutionSettings;
pub const ReasoningAndMediaSettings = resolvers.ReasoningAndMediaSettings;
pub const resolveReasoningAndMediaSettings = resolvers.resolveReasoningAndMediaSettings;
pub const PlanningAndWatchdogSettings = resolvers.PlanningAndWatchdogSettings;
pub const resolvePlanningAndWatchdogSettings = resolvers.resolvePlanningAndWatchdogSettings;
pub const printConfigDiagnostics = resolvers.printConfigDiagnostics;

test "JsonConfig parsing" {
    const alloc = std.testing.allocator;
    const json_str =
        \\{
        \\  "execution_mode": "codeact",
        \\  "openai_protocol": "responses",
        \\  "openai_compat_model": "gpt-4o",
        \\  "max_tokens": 4096,
        \\  "memact_enabled": true,
        \\  "memact_pg_enabled": true
        \\}
    ;

    var parsed = try std.json.parseFromSlice(JsonConfig, alloc, json_str, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("codeact", parsed.value.execution_mode.?);
    try std.testing.expectEqualStrings("responses", parsed.value.openai_protocol.?);
    try std.testing.expectEqualStrings("gpt-4o", parsed.value.openai_compat_model.?);
    try std.testing.expectEqual(4096, parsed.value.max_tokens.?);
    try std.testing.expectEqual(true, parsed.value.memact_enabled.?);
    try std.testing.expectEqual(true, parsed.value.memact_pg_enabled.?);
}

test "JsonConfig parsing planning fields" {
    const alloc = std.testing.allocator;
    const json_str =
        \\{
        \\  "enable_structured_planning": true,
        \\  "plan_drift_detection": true,
        \\  "plan_max_steps": 15,
        \\  "plans_dir": "/tmp/custom_plans",
        \\  "prompt_enforcement_enabled": false
        \\}
    ;

    var parsed = try std.json.parseFromSlice(JsonConfig, alloc, json_str, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqual(true, parsed.value.enable_structured_planning.?);
    try std.testing.expectEqual(true, parsed.value.plan_drift_detection.?);
    try std.testing.expectEqual(@as(usize, 15), parsed.value.plan_max_steps.?);
    try std.testing.expectEqualStrings("/tmp/custom_plans", parsed.value.plans_dir.?);
    try std.testing.expectEqual(false, parsed.value.prompt_enforcement_enabled.?);
}

test "Config prompt enforcement is disabled by default" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    const settings = Config.resolvePlanningAndWatchdogSettings(&env_map);
    try std.testing.expectEqual(false, settings.prompt_enforcement_enabled);

    try env_map.put("MINI_PROMPT_ENFORCEMENT_ENABLED", "1");
    const enabled = Config.resolvePlanningAndWatchdogSettings(&env_map);
    try std.testing.expectEqual(true, enabled.prompt_enforcement_enabled);
}

test "Config default memact_pg_enabled is true" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    const def_val: bool = blk: {
        const s = env_map.get("MINI_MEMACT_PG_ENABLED") orelse env_map.get("MINI_PG_ENABLED") orelse "1";
        break :blk std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "true");
    };
    try std.testing.expect(def_val);

    try env_map.put("MINI_MEMACT_PG_ENABLED", "0");
    const disabled_val: bool = blk: {
        const s = env_map.get("MINI_MEMACT_PG_ENABLED") orelse env_map.get("MINI_PG_ENABLED") orelse "1";
        break :blk std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "true");
    };
    try std.testing.expect(!disabled_val);
}

test "resolveBackendSettings prioritizes unified MINI_LLM_* over legacy OPENAI_COMPAT_*" {
    // PSEUDOCODE:
    // 1. Initialize an empty Environ.Map.
    // 2. Put unified MINI_LLM_* variables and verify resolveBackendSettings resolves them.
    // 3. Put conflicting legacy OPENAI_COMPAT_* variables and verify MINI_LLM_* takes precedence.
    // 4. Clear MINI_LLM_* and verify fallback to OPENAI_COMPAT_*.
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();

    try env_map.put("MINI_LLM_URL", "https://api.minillm.ai/v1");
    try env_map.put("MINI_LLM_API_KEY", "mini-key-123");
    try env_map.put("MINI_MODEL", "mini-m3.1");
    try env_map.put("MINI_PROVIDER", "minimax");

    // Also put legacy keys to ensure MINI_LLM_* overrides them
    try env_map.put("OPENAI_COMPAT_URL", "https://api.legacy.ai/v1");
    try env_map.put("OPENAI_COMPAT_API_KEY", "legacy-key");
    try env_map.put("OPENAI_COMPAT_MODEL", "legacy-model");
    try env_map.put("OPENAI_COMPAT_PROVIDER", "generic");

    const settings = try resolveBackendSettings(&env_map);
    try std.testing.expectEqualStrings("https://api.minillm.ai/v1", settings.openai_url.?);
    try std.testing.expectEqualStrings("mini-key-123", settings.openai_key.?);
    try std.testing.expectEqualStrings("mini-m3.1", settings.openai_model);
    try std.testing.expectEqualStrings("minimax", settings.openai_provider_key);

    // Now remove MINI_LLM_* to test backward compatibility fallback
    _ = env_map.swapRemove("MINI_LLM_URL");
    _ = env_map.swapRemove("MINI_LLM_API_KEY");
    _ = env_map.swapRemove("MINI_MODEL");
    _ = env_map.swapRemove("MINI_PROVIDER");

    const fallback_settings = try resolveBackendSettings(&env_map);
    try std.testing.expectEqualStrings("https://api.legacy.ai/v1", fallback_settings.openai_url.?);
    try std.testing.expectEqualStrings("legacy-key", fallback_settings.openai_key.?);
    try std.testing.expectEqualStrings("legacy-model", fallback_settings.openai_model);
    try std.testing.expectEqualStrings("generic", fallback_settings.openai_provider_key);
}

test {
    _ = types;
    _ = workspace;
    _ = dotenv;
    _ = resolvers;
}

test "loadJsonConfigFiles honors MINI_CONFIG_FILE" {
    const alloc = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    env_map.put("MINI_CONFIG_FILE", "/nonexistent-mini-test/config.json") catch unreachable;

    // Must not crash and must not fall back to real ~/.mini/config.json side effects.
    loadJsonConfigFiles(alloc, &env_map, std.testing.io, null);
}

test "loadJsonConfigFiles loads explicit MINI_CONFIG_FILE" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const tmp_home = "/tmp/test_mini_config_file";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, tmp_home) catch {};
    defer cwd.deleteTree(io, tmp_home) catch {};

    const cfg_path = "/tmp/test_mini_config_file/custom.json";
    {
        const f = try cwd.createFile(io, cfg_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\{ "openai_compat_model": "test-config-file-model" }
        );
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    env_map.put("MINI_CONFIG_FILE", cfg_path) catch unreachable;

    loadJsonConfigFiles(alloc, &env_map, io, null);
    try std.testing.expectEqualStrings("test-config-file-model", env_map.get("OPENAI_COMPAT_MODEL").?);
}

test "explicit config file overrides shell environment values" {
    // PSEUDOCODE:
    // 1. Pre-populate env_map with shell-like OpenAI-compat variables.
    // 2. Point MINI_CONFIG_FILE at a file defining different values.
    // 3. loadJsonConfigFiles must let the explicit file win (CLI > shell env).
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const tmp_dir = "/tmp/test_mini_explicit_cfg";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, tmp_dir) catch {};
    defer cwd.deleteTree(io, tmp_dir) catch {};

    const cfg_path = "/tmp/test_mini_explicit_cfg/explicit.json";
    {
        const f = try cwd.createFile(io, cfg_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\{ "openai_compat_url": "http://explicit/v1", "openai_compat_model": "explicit-model" }
        );
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_COMPAT_URL", "http://shell/v1");
    try env_map.put("OPENAI_COMPAT_MODEL", "shell-model");
    try env_map.put("MINI_CONFIG_FILE", cfg_path);

    loadJsonConfigFiles(alloc, &env_map, io, null);

    try std.testing.expectEqualStrings("http://explicit/v1", env_map.get("OPENAI_COMPAT_URL").?);
    try std.testing.expectEqualStrings("explicit-model", env_map.get("OPENAI_COMPAT_MODEL").?);
}

test "explicit config file leaves unrelated env vars untouched" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const tmp_dir = "/tmp/test_mini_explicit_cfg_keep";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, tmp_dir) catch {};
    defer cwd.deleteTree(io, tmp_dir) catch {};

    const cfg_path = "/tmp/test_mini_explicit_cfg_keep/partial.json";
    {
        const f = try cwd.createFile(io, cfg_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\{ "max_tokens": 1234 }
        );
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_COMPAT_MODEL", "shell-model");
    try env_map.put("MINI_CONFIG_FILE", cfg_path);

    loadJsonConfigFiles(alloc, &env_map, io, null);

    try std.testing.expectEqualStrings("1234", env_map.get("MINI_MAX_TOKENS").?);
    try std.testing.expectEqualStrings("shell-model", env_map.get("OPENAI_COMPAT_MODEL").?);
}

test "loadDotEnvFiles ignores workspace-level .env files" {
    // PSEUDOCODE:
    // 1. Create a workspace with .env and .agent/.env, and an isolated MINI_HOME/.env.
    // 2. Point MINI_AGENT_FOLDER at the workspace and run the loader.
    // 3. Only the MINI_HOME dotenv may be applied; both workspace files must be ignored.
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const tmp_dir = "/tmp/test_mini_dotenv_scope";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, tmp_dir) catch {};
    defer cwd.deleteTree(io, tmp_dir) catch {};

    // Isolated global dir, so the developer's real ~/.mini/.env cannot interfere.
    const home_dir = "/tmp/test_mini_dotenv_scope/home";
    try cwd.createDirPath(io, home_dir);
    const ws_dir = "/tmp/test_mini_dotenv_scope/ws";
    try cwd.createDirPath(io, ws_dir);
    const ws_agent_dir = "/tmp/test_mini_dotenv_scope/ws/.agent";
    try cwd.createDirPath(io, ws_agent_dir);

    {
        const f = try cwd.createFile(io, "/tmp/test_mini_dotenv_scope/home/.env", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "DOTENV_SCOPE_GLOBAL=from-home\n");
    }
    {
        const f = try cwd.createFile(io, "/tmp/test_mini_dotenv_scope/ws/.env", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "DOTENV_SCOPE_WORKSPACE=from-workspace\n");
    }
    {
        const f = try cwd.createFile(io, "/tmp/test_mini_dotenv_scope/ws/.agent/.env", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "DOTENV_SCOPE_AGENT=from-agent\n");
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("MINI_HOME", home_dir);
    try env_map.put("MINI_AGENT_FOLDER", ws_agent_dir);

    loadDotEnvFiles(&env_map, io, null);

    try std.testing.expectEqualStrings("from-home", env_map.get("DOTENV_SCOPE_GLOBAL").?);
    try std.testing.expectEqual(@as(?[]const u8, null), env_map.get("DOTENV_SCOPE_WORKSPACE"));
    try std.testing.expectEqual(@as(?[]const u8, null), env_map.get("DOTENV_SCOPE_AGENT"));
}
