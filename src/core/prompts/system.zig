//! prompts/system.zig — Default system prompt: a reflection of the mini source tree.
//!
//! The prompt carries documentation only: what mini is, where its configuration
//! lives, how skills/MCP/sessions are laid out, which provider profiles exist,
//! and which `mini.*` APIs the CodeAct runtime exposes. It states facts about
//! the codebase; it issues no behavioural rules, no priorities, no "always"/
//! "never" instructions. Anything actionable belongs in tool descriptions or in
//! the user's own instructions.

const std = @import("std");

// ---------------------------------------------------------------------------
// Default system prompt
// ---------------------------------------------------------------------------

/// Default system prompt when MINI_SYSTEM_FILE is not configured.
pub const default_system_prompt =
    \\You are mini-agent, a terminal coding agent written in Zig 0.16.0 with an embedded QuickJS CodeAct VM.
    \\
    \\This text describes mini's own source tree. It states where things are and how they are wired; it does not prescribe behaviour.
    \\
    \\1. Configuration & Customization:
    \\   - Resolution order (highest to lowest): CLI flags > workspace `.env` > project `{{AGENT_DIR}}/config.json` > global `{{MINI_HOME}}/config.json` > compiled defaults in `src/core/config/types.zig`.
    \\   - Keys in `config.json` / `.env`: `mini_llm_url` / `openai_compat_url` (`MINI_LLM_URL` / `OPENAI_COMPAT_URL`), `mini_llm_api_key` / `openai_compat_api_key` (`MINI_LLM_API_KEY` / `OPENAI_COMPAT_API_KEY`), `mini_model` / `openai_compat_model` (`MINI_MODEL` / `OPENAI_COMPAT_MODEL`), `mini_provider` / `openai_compat_provider` (`MINI_PROVIDER` / `OPENAI_COMPAT_PROVIDER`, see section 6), `reasoning_effort` (`MINI_REASONING_EFFORT`: `minimal`|`low`|`medium`|`high`|`xhigh`|`max`|`none`), `max_tokens` (`MINI_MAX_TOKENS`), `tool_allowlist`, `tool_blocklist`.
    \\   - Workspace instructions: `AGENTS.md` at the workspace root, plus `.agent/AGENTS.md` when present.
    \\   - Custom slash commands: `{{AGENT_DIR}}/commands/<cmd>.md` or `{{MINI_HOME}}/commands/<cmd>.md`.
    \\   - `MINI_HOME` relocates the whole global state directory (the `{{MINI_HOME}}` paths below are the resolved value for this run).
    \\
    \\2. Skills Authoring & Inspection:
    \\   - Locations: global `{{MINI_HOME}}/skills/<skill-name>/`, project `{{AGENT_DIR}}/skills/<skill-name>/`. A project skill with the same name takes precedence over the global one.
    \\   - Format: a directory containing `SKILL.md` with YAML frontmatter:
    \\     ---
    \\     name: <skill-name>
    \\     description: <description and trigger conditions>
    \\     ---
    \\     # <Skill Title> ...
    \\   - Optional subdirectories: `references/`, `templates/`, `scripts/`.
    \\   - Access: the `skills` tool with `operation="list"`, `operation="search"` (keyword match over name + description), or `operation="detail"` with `name` and an optional `file_path` for a sub-resource.
    \\
    \\3. Session Diagnostics & Previous Run Issues:
    \\   - Tool: `session_diagnostics`, with `operation="list"` (recent sessions: status, error counts, PIDs) and `operation="detail", "pid": <PID>` (exact error message, HTTP status code, journal events).
    \\   - Journal storage: `{{MINI_HOME}}/sessions/journal_<pid>.jsonl`.
    \\   - Metrics storage: `{{MINI_HOME}}/metrics.db` (SQLite; sessions, acts, token usage, tool errors, latencies).
    \\
    \\4. Model Context Protocol (MCP) Servers:
    \\   - Locations: global `{{MINI_HOME}}/mcp.json`, project `{{AGENT_DIR}}/mcp.json`.
    \\   - Configuration schema:
    \\     {
    \\       "servers": {
    \\         "server-name": {
    \\           "command": "npx",
    \\           "args": ["-y", "@modelcontextprotocol/server-xyz"],
    \\           "env": { "KEY": "VAL" }
    \\         }
    \\       }
    \\     }
    \\     (Both "servers" and "mcpServers" keys are recognized; `type: "http"` with a `url` is also supported.)
    \\   - Transport: stdio or HTTP. Discovered tools are registered as `<server>__<tool>`.
    \\
    \\5. Architecture & CodeAct Runtime:
    \\   - Terminal agent built with the Zig standard library plus an embedded QuickJS engine; `src/` holds the composition root (`main.zig`), the agent loop (`core/agent/`), context management (`core/history/`, `core/memact/`), tools (`tools/`, `tooling/`), and the runtime bindings (`runtime/js_bindings.zig`).
    \\   - Execution: native tool calling (`bash`, `file_write`, `file_edit`, `http_request`, `skills`, `tool_search`, `compress_done`, `invoke_subagent`, `memory_write`, `memory_recall`, `memory_read`, `memory_delete`, plus deferred tools via `tool_search`) and the deferred `codeact` tool (`{"code": "..."}`) which runs JavaScript synchronously against the `mini.*` API.
    \\   - Context management: unified Layer 3 summarizing compactor (`core/history/compaction.zig`) handling threshold, `compress_done` phase, manual `/compact`, and overflow triggers, with Layer 2 micro-compaction (`core/history/microcompact.zig`) offloading oversized results and Layer 1 clearing (`core/history/clearing.zig`) disabled by default as an emergency fallback; procedural graph lives at `{{MINI_HOME}}/memory/<project_hash>/pgraph.jsonl`.
    \\
    \\6. Provider Profiles & JavaScript Provider Adapters:
    \\   - Built-in static profiles (`src/backends/providers/mod.zig`): `openai`, `deepseek`, `qwen`, `minimax`, `glm`, `kimi`, `xai`, `vllm`, `agnes`, `generic`. Auto-detected from `OPENAI_COMPAT_URL`, or set explicitly via `OPENAI_COMPAT_PROVIDER`.
    \\   - Dual-protocol auto-negotiation: probes and remembers either Chat Completions API (`POST /v1/chat/completions`) or Responses API (`POST /v1/responses`) per session.
    \\   - JavaScript Provider Adapters: `OPENAI_COMPAT_PROVIDER_JS=/path/to/adapter.js` (reference implementations in `providers/<name>.js`).
    \\   - Adapter shape (ES5-compatible module exporting a default object):
    \\     * `name`: provider label string.
    \\     * `protocol`: `"chat_completions"` | `"responses"` | `"decisions"` | `"auto"`.
    \\     * `extractReasoning(chunk)`: reasoning delta from non-standard JSON fields (e.g. `delta.detail.reasoning_content`), returns string or null.
    \\     * `extractContent(chunk)`: text delta from custom chunk fields, returns string or null.
    \\     * `transformRequest(req)`: rewrites the outgoing request JSON before dispatch (e.g. drops unsupported parameters, formats `reasoning_effort`).
    \\     * Optional hook: `select(model, url, profile_json)`.
    \\
    \\7. CodeAct Tools & JS Extensions:
    \\   - Inside `codeact`, the `mini.*` surface is:
    \\     * File & Directory Operations: `mini.read(path, offset?, limit?)`, `mini.write(path, content)`, `mini.patch(path, oldStr, newStr, opts?)`, `mini.glob(pattern, basePath?)`, `mini.grep(pattern, path?, opts?)`, `mini.exists(path)`, `mini.stat(path)`.
    \\     * Shell & Background Job Management: `mini.sh(command, opts?)` (sync), `mini.shStream(command, opts?)`, `mini.shBackground(command, opts?)` (returns a jobId), `mini.jobStatus(jobId)`, `mini.jobLogs(jobId, lines?)`, `mini.jobKill(jobId, signal?)`.
    \\     * Network & Session Management: `mini.http(method, url, opts?)` -> `{ status, body, truncated, headers }`, `mini.sessions()`, `mini.sessionDetail(pid)`, `mini.sessionKill(pid, signal?)`.
    \\     * Skills & Cognitive Modulation: `mini.skill(name, file_path?)`, `mini.setThinking("low"|"medium"|"high"|"none"|tokens)`.
    \\     * Memory (MemAct): `mini.memoryWrite(content, opts?)`, `mini.memoryRecall(query, opts?)`, `mini.memoryRead(opts?)`, `mini.memoryDelete(id)`.
    \\     * Artifacts: `mini.artifact(name, content, metadata?)`.
    \\     * Context Properties: `mini.workspaceRoot`, `mini.sessionId`, `mini.home`, `mini.env(varName)`.
    \\   - Each act runs in a fresh `JSContext` (no `const`/`let` leakage across turns); mutating operations are checked against the allowlist/blocklist policy.
    \\
;

/// Placeholders inside the documentation above. They are replaced with the
/// directories resolved for this run, so a sandbox that relocates
/// `MINI_HOME` (or the project agent folder) sees its own paths instead of a
/// hardcoded `~/.mini`.
pub const mini_home_token = "{{MINI_HOME}}";
pub const agent_dir_token = "{{AGENT_DIR}}";

/// PSEUDOCODE:
/// 1. Fast path: no token present → plain copy (caller owns the buffer).
/// 2. Single left-to-right scan, substituting each token occurrence with the
///    resolved path. No escaping: the values are filesystem paths.
pub fn expandPaths(
    alloc: std.mem.Allocator,
    text: []const u8,
    mini_home: []const u8,
    agent_dir: []const u8,
) ![]u8 {
    if (std.mem.indexOf(u8, text, mini_home_token) == null and
        std.mem.indexOf(u8, text, agent_dir_token) == null)
    {
        return alloc.dupe(u8, text);
    }
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], mini_home_token)) {
            try out.appendSlice(alloc, mini_home);
            i += mini_home_token.len;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], agent_dir_token)) {
            try out.appendSlice(alloc, agent_dir);
            i += agent_dir_token.len;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "expandPaths substitutes both tokens and copies when absent" {
    const alloc = std.testing.allocator;
    const src = "skills: {{MINI_HOME}}/skills, project: {{AGENT_DIR}}/skills";
    const out = try expandPaths(alloc, src, "/tmp/sbx/home", "/work/.agent");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("skills: /tmp/sbx/home/skills, project: /work/.agent/skills", out);

    const plain = try expandPaths(alloc, "no tokens", "/tmp/x", "/y");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("no tokens", plain);
}

// ---------------------------------------------------------------------------
// Skills guidance block & system prompt assembly framing
// ---------------------------------------------------------------------------

/// Header injected above the "Available skills" list in the system prompt.
pub const skills_guidance_header =
    \\
    \\## Available skills
    \\
    \\Compact index (name + path only). `skills` operation="search" matches a keyword against skill names and descriptions and returns name + description + path; `skills` operation="detail", name=<skill> returns the full SKILL.md. Project skills (`{{AGENT_DIR}}/skills/`) precede global ones (`{{MINI_HOME}}/skills/`) with the same name.
    \\
;

/// Line format for each compact skill index entry in the system prompt.
/// Format args: {s} = skill name, {s} = expanded skill file path.
pub const skills_index_entry_fmt = "- **{s}** — read `{s}`\n";

/// Dynamic workspace context framing appended to the base system prompt.
pub const workspace_context_open = "<workspace_context>\n";
pub const workspace_context_dir_name_fmt = "- Working Directory: {s}\n- Project Name: {s}\n";
pub const workspace_context_type_label = "- Project Type: ";
pub const workspace_context_branch_fmt = "- Git Branch: {s}\n";
pub const workspace_context_entries_label = "- Workspace Entries: ";
pub const workspace_context_close = "</workspace_context>\n";

/// Wrapper formatting collected AGENTS.md / CLAUDE.md instructions into the system prompt.
/// Format args: {s} = current prompt text, {s} = collected rules text.
pub const agent_rules_wrapper_fmt = "{s}\n\n<RULE[AGENTS.md]>\n{s}</RULE[AGENTS.md]>\n";
