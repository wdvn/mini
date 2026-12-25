# mini-agent

[![Zig 0.16.0](https://img.shields.io/badge/Zig-0.16.0-orange.svg)](https://ziglang.org/)
[![Architecture](https://img.shields.io/badge/Architecture-Code--Centric%20%7C%20QuickJS%20VM-blue.svg)](#core-architecture--codeact-paradigm)
[![Tests](https://img.shields.io/badge/Tests-3--Tier%20All--In--One-brightgreen.svg)](#testing--verification)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

**`mini-agent`** is a high-performance, autonomous terminal AI coding agent written in **Zig 0.16.0**. It employs a **Code-Centric** execution model: instead of invoking isolated tools one-by-one via repetitive JSON RPC roundtrips, the agent writes structured JavaScript (`ES2023+`) executed inside an embedded, sandboxed QuickJS engine, interacting with the host system via high-speed C-ABI bindings (`mini.*`).

All agent subsystems—including an interactive line editor with bracketed paste, an event-sourced knowledge graph, crash-safe durable task resumption, and an Agent Client Protocol (ACP) server—compile into a **single self-contained binary** with zero external runtime dependencies.

---

## Technical Documentation Index

For in-depth architectural and developer documentation, consult the dedicated manuals in `docs/`:

| Technical Manual | Scope & Contents |
|---|---|
| 📐 [**System Architecture**](docs/architecture.md) | Architectural topology, component decomposition, state machines, and threading model. |
| ⚡ [**CodeAct Runtime & JS VM**](docs/codeact_runtime.md) | QuickJS sandboxing, Per-Act VM isolation, and complete `mini.*` JavaScript API reference. |
| ⚙️ [**Configuration & Environment**](docs/configuration.md) | Precedence hierarchy, `.env` file loading, and complete environment variables dictionary. |
| 🛠️ [**Built-in Tools Reference**](docs/tools.md) | 19 exposed built-in tools (13 essential + 6 deferred), JSON schemas, operational limits, and safety filters. |
| 🎯 [**Agent Skills & Commands**](docs/skills.md) | RFC-031 multi-tier skills standard, directory layout, YAML frontmatter, and custom slash commands. |
| 🔌 [**Model Context Protocol (MCP)**](docs/mcp.md) | External tool integration over stdio and Streamable HTTP JSON-RPC 2.0, `mcp.json` schema, and policy guards. |
| 🧠 [**Memory, Compaction & Procedural Graph**](docs/memory_and_planning.md) | MemAct long-term store, Layered Context Compaction, and Procedural Graph (CSR/CSC). |
| 🔌 [**AI Backends & Wire Protocols**](docs/backends_and_providers.md) | OpenAI Dual-Protocol Auto-Negotiation, Claude Messages API, Ollama, and provider profiles. |
| 💾 [**Durable Tasks & Sessions**](docs/durable_tasks_and_sessions.md) | RFC-030 durable checkpoints, cross-session resume (`--resume`), WAL journaling, and CAS. |
| 🖥️ [**Agent Client Protocol (ACP)**](docs/acp_server.md) | JSON-RPC 2.0 stdio specification and integration guides for Zed AI and JetBrains IDEs. |
| 🧪 [**Testing & Benchmarks**](docs/testing_and_benchmarks.md) | 3-tier test suite, mock LLM server, and SWE-bench benchmark harness. |
| 📊 [**Graph Engine Internals**](docs/core/graph.md) | Low-level data structures, CSR/CSC traversal views, and graph cycle repair algorithms. |

---

## System Architecture

```
                          ┌────────────────────────────┐
                          │   Terminal / IDE Client    │
                          │ (REPL, Single-Shot, ACP)   │
                          └──────────────┬─────────────┘
                                         │ User Prompt / Input
                                         ▼
                          ┌────────────────────────────┐
                          │     src/main.zig           │
                          │  (Composition Root / CLI)  │
                          └──────────────┬─────────────┘
                                         │
                 ┌───────────────────────┴───────────────────────┐
                 ▼                                               ▼
     ┌────────────────────────┐                     ┌────────────────────────┐
     │   Interactive REPL     │                     │     ACP Server         │
     │   (src/ui/repl.zig)    │                     │   (src/acp/server.zig) │
     └───────────┬────────────┘                     └───────────┬────────────┘
                 │                                               │
                 └───────────────────────┬───────────────────────┘
                                         ▼
                          ┌────────────────────────────┐
                          │    Agent Loop (Core)       │
                          │   (src/core/agent.zig)     │
                          └──────┬───────────────▲─────┘
             1. Query / Context  │               │ 4. Observation / Tool Results
                                 ▼               │
    ┌───────────────────────────────────┐        │
    │        Backend Adapter Layer      │        │
    │ (`src/backends/adaptive.zig`)     │        │
    │  - Dual-Protocol Auto-Negotiation │        │
    │  - Chat / Responses / Messages    │        │
    └─────────────────┬─────────────────┘        │
                      │ 2. SSE Tokens / JS Block │
                      ▼                          │
    ┌───────────────────────────────────┐        │
    │    CodeAct Runtime Sandbox        │        │
    │ (src/runtime/quickjs_engine.zig)  │        │
    │  - Per-Act VM Isolation           │        │
    │  - Resource Limits (128M / 5s)    │        │
    └─────────────────┬─────────────────┘        │
                      │ 3. mini.* Tool Invocations
                      ▼                          │
    ┌───────────────────────────────────┐        │
    │      Tool Registry & Policy       ├────────┘
    │   (src/tooling/registry.zig)      │
    │  - Allowlist / Blocklist Guard    │
    │  - Builtin Tools & MCP Dispatcher │
    └─────────────────┬─────────────────┘
                      ▼
    ┌────────────────────────────────────────────────────────┐
    │ Persistence, Telemetry & Storage Engine                │
    │  - MemAct Memory Store (~/.mini/memory/<hash>/memory.jsonl)
    │  - Procedural Graph (~/.mini/memory/<hash>/pgraph.jsonl)
    │  - SQLite Metrics Store (~/.mini/metrics.db)           │
    │  - Durable Task Store (~/.mini/tasks/)                 │
    │  - CAS File Snapshots (~/.mini/cas/)                   │
    │  - Write-Ahead Journal (~/.mini/sessions/journal_*.jsonl)
    └────────────────────────────────────────────────────────┘
```

---

## Core Capabilities

- **CodeAct JavaScript Engine**: Evaluates programs inside QuickJS with **Per-Act VM Isolation** (independent `JSRuntime` and `JSContext` per act to eliminate global scope pollution), a 5.0s CPU burst guard, and per-tool-call wall-clock timeouts (`src/core/tool_timeout.zig`).
- **Dual-Protocol Auto-Negotiation**: Automatically arbitrates between the Chat Completions API (`/v1/chat/completions`), Responses API (`/v1/responses`), and Anthropic Messages API (`/v1/messages`) for reasoning models, caching the negotiated protocol per session.
- **Layered Context Compaction**: Combines a unified Layer 3 summarizing compactor (triggered by context ratio threshold `0.75`, `compress_done` phase boundaries, manual `/compact`, or HTTP 400 overflow) with Layer 2 micro-compaction for aged oversized tool results and Layer 1 clearing (disabled by default as an emergency fallback).
- **Durable Task Checkpoints (RFC-030)**: Crash-safe task resumption (`--resume [id]`, `--continue`) via append-only history logs at act boundaries.
- **Multi-Tier Skills Standard (RFC-031)**: Structured skill packages with `SKILL.md`, `references/`, `templates/`, `scripts/`, rich YAML frontmatter, and path-traversal sandboxing.
- **Procedural Knowledge Graph**: Event-sourced graph serialized to `pgraph.jsonl`, compiling to CSR/CSC views for cycle repair and automatic tool-transition learning ($N \ge 3$).
- **Content-Addressed Storage (CAS)**: SHA-256 pre-mutation snapshots enabling instantaneous rollback and audit logging.
- **Agent Client Protocol (ACP)**: Native JSON-RPC 2.0 stdio server for integration into Zed AI, JetBrains, and external IDE clients.

---

## Quickstart

### 1. Prerequisites

- Linux (x86_64, aarch64), macOS (Apple Silicon, Intel), or Windows (WSL2/native).
- **Zig 0.16.0**:
  ```bash
  curl -LO https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz
  tar -xf zig-x86_64-linux-0.16.0.tar.xz
  export PATH="$PWD/zig-x86_64-linux-0.16.0:$PATH"
  ```

### 2. Build & Install

```bash
git clone https://github.com/wdvn/mini.git && cd mini
zig build

# Initialize user environment (~/.mini/ directory, skills library, config templates)
./scripts/setup_home_mini.sh

# Optional: Install to system PATH
sudo cp zig-out/bin/mini /usr/local/bin/mini-agent
```

### 3. Configure AI Backend

Configure your preferred backend in `~/.mini/config.json` or your shell:

```bash
# Option A: Unified / OpenAI-compatible (OpenAI, OpenRouter, LM Studio, vLLM, DeepSeek)
# (Legacy aliases OPENAI_COMPAT_URL / OPENAI_COMPAT_API_KEY / OPENAI_COMPAT_MODEL also work.)
export MINI_LLM_URL="https://api.openai.com/v1"
export MINI_LLM_API_KEY="sk-..."
export MINI_MODEL="gpt-4o"

# Option B: Anthropic Claude
export ANTHROPIC_API_KEY="sk-ant-..."
export CLAUDE_MODEL="claude-opus-4-5"

# Option C: Local Ollama (zero configuration fallback)
export OLLAMA_HOST="http://localhost:11434"
export OLLAMA_MODEL="qwen2.5-coder:32b"
```

### 4. Run

```bash
# Single-shot prompt
mini-agent -e "Analyze the repository structure and list top modules"

# Interactive REPL
mini-agent
```

---

## Execution Modes

| Mode | Command | Description |
|---|---|---|
| **Interactive REPL** | `mini-agent` | Terminal line editor with streaming markdown, real-time thinking displays, bracketed paste, and slash commands. |
| **Single-Shot** | `mini-agent -e "<prompt>"` | Executes a prompt, runs required tools or JavaScript in the VM, prints the final result, and exits. |
| **ACP Server** | `mini-agent --acp` | Runs as a JSON-RPC 2.0 daemon over stdio for IDE integration (Zed AI, JetBrains). |
| **Task Resume** | `mini-agent --resume [id]` | Restores full context from a durable checkpoint (RFC-030) after an interruption or crash. |
| **Task Continue** | `mini-agent --continue` | Automatically locates and continues the most recent unfinished task in the current workspace. |
| **Cron Setup** | `mini-agent --install-cron "*/10 * * * *" -e "..."` | Installs an automated recurring single-shot execution into system `crontab`. |

---

## CodeAct JavaScript Reference (`mini.*`)

When running in CodeAct mode, the language model composes JavaScript using the `mini.*` runtime bridge:

```javascript
// Search repository and inspect files
const files = mini.glob("**/*.zig", "src");
console.log(`Found ${files.length} source files`);

const mainCode = mini.read("src/main.zig", 1, 50);

// Perform exact string substitution
mini.patch("src/main.zig", 'const VERSION = "1.0.0";', 'const VERSION = "1.1.0";');

// Execute shell command synchronously
const gitStatus = mini.sh("git status --short");
console.log("Git Status:\n", gitStatus.stdout);

// Launch background service and inspect logs
const job = mini.shBackground("npm run dev");
const status = mini.jobStatus(job.jobId);
console.log(`Dev server running on PID ${status.pid}`);

// Fetch external API
const res = mini.http("GET", "https://api.github.com/zen");
console.log("Zen:", res.body);

// Adjust cognitive reasoning effort for upcoming turns
mini.setThinking("high");
```

Full API specifications and error handling rules: [CodeAct Runtime Manual](docs/codeact_runtime.md).

---

## Built-in Tools Summary

The registry exposes 19 native tool schemas (6 deferred behind `tool_search` by default when `MINI_DEFERRED_TOOLS=1`) plus internal/CodeAct search dispatch (`glob`, `grep`):

| Tool | Category | Summary Description |
|---|---|---|
| `bash` | Execution | Runs shell commands via `/bin/bash` (fallback `/bin/sh`) with safety filters preventing destructive operations. |
| `file_read` | Filesystem / Vision | Reads local text files (line-numbered with offset/limit) and raster images (PNG, JPEG, GIF, WebP) as native multimodal content. |
| `file_write` | Filesystem | Writes or overwrites files with automatic CAS pre-mutation snapshotting. |
| `file_edit` | Filesystem | Performs exact, unique string replacement. |
| `http_request` | Network | Outbound HTTP requests via pure Zig `std.http.Client` with timeout and size bounds. |
| `invoke_subagent` | Multi-Agent | Spawns an isolated child agent to complete a dedicated sub-task. |
| `batch_invoke_subagents` | Multi-Agent | Executes multiple subagents in parallel for independent tasks. |
| `compress_done` | Context | Triggers Layer 3 compaction after a finished phase, offloading older messages to disk and inserting a summary. |
| `memory_write` | Memory | Persists durable semantic/project-state facts (with dedup, secret filter, keywords, and `supersedes`) to the MemAct project store. |
| `memory_recall` | Memory | Searches active MemAct memories using BM25 ranking, substring fallback, and recency decay. |
| `memory_read` | Memory | Reads a specific MemAct memory by ID or lists active entries newest-first. |
| `memory_delete` | Memory | Deletes a MemAct memory entry by appending an event-sourced tombstone. |
| `artifact_write` | Deliverables | Persists plans, diffs, or reports to session storage with live-preview hooks. |
| `artifact_read` | Deliverables | Reads saved session artifacts. |
| `artifact_list` | Deliverables | Lists all deliverables in the active session. |
| `session_diagnostics` | Telemetry | Inspects session logs, error taxonomy, SQLite `metrics.db` stats, and thinking profiles. |
| `skills` | Knowledge | Discovers and inspects RFC-031 multi-tier skills and sub-resources. |
| `tool_search` | Meta | Performs deferred keyword discovery for hidden built-in and MCP tool schemas. |
| `codeact` | Runtime | Direct JavaScript evaluation inside QuickJS (`mini.*` including `mini.read`, `mini.glob`, `mini.grep`, `mini.memoryWrite`, `mini.memoryRecall`, `mini.memoryRead`, `mini.memoryDelete`). |

> `glob` and `grep` are intentionally hidden from exposed tool schemas to prefer `bash` or CodeAct batching, while remaining supported internally and via `mini.glob`/`mini.grep`. Extensible media generation (image/video) is delegated to MCP servers.

Detailed JSON schemas and operational constraints: [Built-in Tools Reference](docs/tools.md).

---

## CLI & REPL Commands

### CLI Options

```
Usage: mini [options] [prompt]

Options:
  -e, --exec <prompt>      Execute prompt in single-shot mode and exit
  --single <file>          Read prompt from file in single-shot mode and exit
  --mode, -m <mode>        Execution mode: auto (default), codeact, tools
  --model <backend>        Select backend: openai, claude, ollama
  --system <file>          Path to custom markdown system prompt
  --session <id>           Session identifier (stored at ~/.mini/sessions/<id>.json)
  --session-file <path>    Direct path to session JSON file
  --resume [task_id]       Resume task from durable checkpoint (RFC-030)
  --continue               Resume most recent unfinished task in workspace
  --acp                    Start in Agent Client Protocol server mode (stdio JSON-RPC)
  --install-cron <expr>    Install cron job for single-shot execution
  --hook-command <cmd>     Lifecycle hook command
  --no-mcp                 Disable Model Context Protocol server connections
  --no-memact-extract      Skip end-of-turn MemAct memory extraction
  --memact-extract         Force MemAct extraction even in single-shot mode
  --mcp-config <path>      Custom path to mcp.json
  --config <path>          Explicit config.json file (overrides shell env & MINI_CONFIG_FILE)
  -v, --version            Display version information and build timestamp
  -h, --help               Display help message
```

### Interactive REPL Slash Commands

Within interactive REPL mode, commands start with `/`:

- `/help` — Display list of available commands, runtime options, and environment variables.
- `/clear` — Clear terminal screen and reset turn history.
- `/model <backend> [model]` — Switch backend (`openai`, `claude`, `ollama`) or model on the fly.
- `/provider <key>` — Switch OpenAI provider profile (`openai`, `deepseek`, `qwen`, `minimax`, `glm`, `kimi`, `xai`, `vllm`, `agnes`, `openrouter`, `generic`).
- `/config [show | help | protocol <auto|chat|responses> | thinking <on|off> | reasoning <auto|minimal|low|medium|high|xhigh|max|none>]` — Inspect or adjust runtime configuration.
- `/stats [--project <hash>] [--model <name>] [--tool <name>] [--since <win>]` — Show aggregate telemetry from `~/.mini/metrics.db`.
- `/context` — Inspect current context window token breakdown.
- `/compact [instruction]` — Manually trigger Layer 3 conversation compaction with an optional custom instruction.
- `/artifact` — List or inspect saved session artifacts.
- `/terminal-setup` — Inspect or configure terminal keybindings/setup.
- `/quit`, `/exit`, `/q` — Orderly process exit.
- `/<custom>` — Any markdown prompt defined in `.agent/commands/<name>.md` (supports `$ARGUMENTS` and `$1`..`$9`).

---

## Configuration Architecture: Global vs. Project

`mini-agent` features a two-tier configuration system that separates machine-wide user defaults from repository-specific constraints:

| Scope | Location | Role & Contents | Precedence & Overrides |
|---|---|---|---|
| **Global Level** | `~/.mini/`<br>(or `$MINI_HOME`) | Machine-wide user credentials & settings (`config.json`), universal rules (`AGENTS.md`), global skills (`skills/`), and persistent stores (`memory/`, `tasks/`, `cas/`, `sessions/`). | Serves as user defaults across all projects. |
| **Project Workspace** | `<workspace_root>/`<br>`.agent/` | Repository settings (`.agent/config.json`), project instructions (`AGENTS.md`, `.agent/AGENTS.md`), project skills (`.agent/skills/`), and custom commands (`.agent/commands/`). | **Overrides Global**: Project settings & skills override global counterparts. Rules (`AGENTS.md`) are **concatenated / inherited**. |

### Key Inheritance & Resolution Rules

- **Settings Overrides**: Keys in `.agent/config.json` override keys in `~/.mini/config.json`.
- **Environment Overrides**: Active shell environment variables take absolute priority over all `config.json` files and dotenv files. Workspace dotenv files (`./.env`, `.agent/.env`) are **not** read; use `.agent/config.json` for project settings.
- **Rule Inheritance (`AGENTS.md`)**: Rules are **additive**. The agent aggregates `<workspace_root>/AGENTS.md` + `.agent/AGENTS.md` + `~/.mini/AGENTS.md` directly into the system prompt.
- **Skills Precedence**: A project skill in `.agent/skills/<name>/` completely overrides a global skill of the same name in `~/.mini/skills/<name>/`.
- **Storage Isolation**: Long-term memory and procedural graphs (`~/.mini/memory/<project_hash>/`) are partitioned by the FNV-1a 64-bit hash of the workspace directory.

---

## Configuration Cheatsheet

Configuration values resolve hierarchically: **CLI Flags** > **`--config <path>`** > **Shell Environment** > **`$MINI_ENV_FILE`** > **`.agent/config.json`** > **`~/.mini/config.json`** > **Defaults**.

### Global Configuration (`~/.mini/config.json`)

Single-file, unified configuration for all backends and agent behavior. Unknown keys are ignored (`ignore_unknown_fields`), so older files keep working:

```json
{
  "openai_compat_url": "https://api.openai.com/v1",
  "openai_compat_api_key": "sk-...",
  "openai_compat_model": "gpt-4o-mini",
  "openai_protocol": "auto",
  "openai_compat_provider": "generic",
  "anthropic_api_key": null,
  "claude_model": "claude-opus-4-5",
  "ollama_host": "http://localhost:11434",
  "ollama_model": "llama3",
  "execution_mode": "auto",
  "max_tokens": 8192,
  "reasoning_effort": "medium",
  "dynamic_thinking_enabled": true,
  "memact_enabled": true,
  "context_window": 128000
}
```

Key groups accepted by the loader (`src/core/config/types.zig` → `JsonConfig`):

| Group | Keys |
|---|---|
| **Unified provider** (preferred) | `mini_llm_url`, `mini_llm_api_key`, `mini_model`, `mini_provider`, `mini_protocol`, `mini_provider_js` |
| **OpenAI-compatible** | `openai_compat_url`, `openai_compat_api_key`, `openai_compat_api_header`, `openai_compat_model`, `openai_compat_provider`, `openai_provider`, `openai_compat_provider_js`, `openai_compat_use_completion_tokens`, `openai_protocol` |
| **Anthropic / Ollama** | `anthropic_api_key`, `claude_model`, `ollama_host`, `ollama_model` |
| **Agent & tools** | `execution_mode`, `max_tokens`, `tool_allowlist`, `tool_blocklist`, `deferred_tool_loading` |
| **Reasoning** | `reasoning_effort`, `reasoning_effort_disabled`, `reasoning_max_tokens`, `thinking_budget_tokens`, `thinking_temperature`, `dynamic_thinking_enabled`, `drop_thinking_in_history`, `slow_turn_threshold_secs`, `max_tokens_continue_cap` |
| **MemAct, Compaction & PGraph** | `memact_enabled`, `context_window`, `ctx_safety_margin`, `ctx_compact_threshold`, `memact_top_k`, `memact_memory_budget`, `memact_extract`, `memact_expansion`, `memory_dir`, `micro_compact_enabled`, `micro_compact_tool_result_threshold`, `micro_compact_min_age_turns`, `clearing_enabled`, `clearing_fallback_on_breaker`, `clearing_trigger_tokens`, `clearing_keep_tool_uses`, `clearing_clear_at_least`, `clearing_exclude_tools`, `compaction_enabled`, `compaction_trigger_ratio`, `compaction_trigger_tokens`, `compaction_keep_recent_tokens`, `compaction_keep_recent_min_turns`, `compaction_max_consecutive_failures`, `compaction_custom_instruction`, `compaction_cheap_summarizer`, `memact_pg_enabled`, `memact_pg_advisory`, `memact_pg_h`, `memact_pg_w`, `memact_pg_auto_populate` |
| **Budget** | `budget_max_tokens` |
| **Loop Guard & Timeouts** | `repeat_command_threshold`, `read_only_ratio_guard`, `tool_timeout_default_ms` |
| **MCP / hooks / history / session** | `mcp_config`, `hook_command`, `hooks_config_path`, `history_enabled`, `session_id`, `session_file` |
| **Vision Input** | `image_input_enabled`, `image_input_max_per_turn`, `image_input_max_bytes` |

Notes:
- `~/.mini/config.json` is initialized by `./scripts/setup_home_mini.sh` (template written to `~/.mini/config.json.example`).
- Every JSON key maps 1:1 to an environment variable in `src/core/config/dotenv.zig` (full table: [Configuration Guide](docs/configuration.md#2-environment-variables-reference)). Implicitly loaded JSON (`.agent/config.json`, `~/.mini/config.json`) only fills gaps, so shell variables win; an explicit `--config <path>` file is the exception and overrides the shell.
- Provider-specific defaults can be split into `~/.mini/providers/<name>.json` (`name`, `url`, `api_key`, `model`, `protocol`, `reasoning_field`, `echo_policy`, `thinking_tags`).

### Project Settings (`.agent/config.json`)

Project-level settings live in `.agent/config.json` (workspace dotenv files are no longer read):

```json
{
  "openai_compat_model": "gpt-4o-mini",
  "execution_mode": "auto",
  "max_tokens": 8192,
  "dynamic_thinking_enabled": true,
  "tool_allowlist": "bash,file_read,file_write,file_edit,glob,grep"
}
```

Exhaustive configuration reference & JSON schema: [Configuration Guide](docs/configuration.md).

---

## Testing & Verification

`mini-agent` features a 3-tier pre-commit test suite covering unit tests, security/VM integration testcases, and 10 E2E mock LLM flows (0 leaks under `DebugAllocator`):

```bash
# Run entire All-In-One test suite (Unit + Security Integration + E2E Mock LLM)
zig build test --summary all

# Run unit and integration tests only (no Node.js required)
zig build test-unit

# Run E2E tests against local mock LLM server
zig build test-e2e
```

Full testing specifications and benchmark evaluation harnesses: [Testing Manual](docs/testing_and_benchmarks.md).

---

## Contributing

1. **Pseudocode First**: Outline changes in comments before modifying code.
2. **Standard Library**: Do not introduce external dependencies; use Zig standard library facilities.
3. **Pre-commit Gate**: Ensure `zig build test --summary all` passes across all unit, integration testcase, and E2E steps prior to proposing changes.

---

## License

This project is licensed under the MIT License — see the [LICENSE](LICENSE) file for details.
