# Configuration & Environment Variables Reference

## 1. Two-Tier Configuration Architecture: Global vs. Project

`mini-agent` uses a two-tier configuration hierarchy that cleanly separates machine-wide user defaults from repository-specific settings. All global settings (including API keys, model selections, and agent parameters) are unified into `~/.mini/config.json`, while project-specific settings and instructions reside in `.agent/` (`.agent/config.json`). Workspace dotenv files (`./.env`, `.agent/.env`) are not read.

```
┌────────────────────────────────────────────────────────────────────────┐
│ Global Level (~/.mini/ or $MINI_HOME)                                  │
│  - Unified machine-wide config & API keys (~/.mini/config.json)        │
│  - Universal agent behavior rules (~/.mini/AGENTS.md)                  │
│  - Global skills library (~/.mini/skills/)                             │
│  - Global MCP server definitions (~/.mini/mcp.json)                    │
│  - Project-isolated stores (~/.mini/memory/<hash>/, ~/.mini/tasks/)    │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ Overridden / Supplemented by
                                    ▼
┌────────────────────────────────────────────────────────────────────────┐
│ Project Workspace Level (<workspace_root>/ & .agent/)                  │
│  - Project runtime settings (.agent/config.json)                       │
│  - Project guidelines & conventions (AGENTS.md, .agent/AGENTS.md)      │
│  - Project-specific skills (.agent/skills/ -> overrides global)        │
│  - Project custom slash commands (.agent/commands/<name>.md)           │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ Overridden by
                                    ▼
┌────────────────────────────────────────────────────────────────────────┐
│ Runtime Process & CLI Level                                            │
│  - Shell environment variables (export OPENAI_COMPAT_URL=...)          │
│  - Explicit dotenv file ($MINI_ENV_FILE)                               │
│  - Command-line flags (--model, --mode, --session, --resume)           │
└────────────────────────────────────────────────────────────────────────┘
```

### 1.1. Tier Comparison Matrix

| Component | Global Level (`~/.mini/`) | Project Workspace Level (`.agent/` & `<root>/`) | Precedence & Inheritance Behavior |
|---|---|---|---|
| **Configuration File** | `~/.mini/config.json` | `.agent/config.json` | **Override**: Settings in `.agent/config.json` override keys in `~/.mini/config.json`. |
| **Environment (`.env`)** | `$MINI_ENV_FILE`, then `~/.mini/.env` (legacy) | *(not read)* | **Global only**: Workspace dotenv files are no longer loaded. Use `.agent/config.json` for project settings; shell variables take absolute precedence. |
| **Instructions (`AGENTS.md`)** | `~/.mini/AGENTS.md` | `<workspace_root>/AGENTS.md`<br>`.agent/AGENTS.md` | **Additive / Concatenated**: All files are read and appended together into `<RULE[AGENTS.md]>` in the system prompt. |
| **Skills Library** | `~/.mini/skills/<name>/` | `.agent/skills/<name>/` | **Override**: Skills in `.agent/skills/` with matching names completely override global skills of the same name. |
| **Slash Commands** | `~/.mini/commands/<name>.md` | `.agent/commands/<name>.md` | **Registered**: Project commands become `/<name>` in REPL; global commands serve as defaults. |
| **MCP Servers** | `~/.mini/mcp.json` | Configured via `MINI_MCP_CONFIG` | **Direct**: Defaults to `~/.mini/mcp.json` unless overridden by environment variable or project JSON config. |
| **Memory & Graph** | `~/.mini/memory/<hash>/` | Keyed by workspace root hash | **Isolated**: Data is stored under `~/.mini/`, but strictly partitioned by the SHA-256 hash of the workspace directory. |
| **Checkpoints & Tasks** | `~/.mini/tasks/<task_id>/` | Bounded to `workspace_root` | **Global Store, Local Scope**: Task directories live in `~/.mini/tasks/` but store the canonical workspace path. |

---

### 1.2. Configuration Resolution Order

When resolving configuration settings, `mini-agent` evaluates sources in the following strict order (highest to lowest priority):

1. **CLI Arguments**: Command-line flags (e.g. `--model`, `--mode`, `--session`) take absolute precedence.
2. **Explicit JSON Config File**: File passed via `--config <path>` (or `MINI_CONFIG_FILE`). Because it is requested from the command line, its keys **override** shell environment variables.
3. **Shell Environment Variables**: Variables explicitly exported in the current shell process (`export OPENAI_COMPAT_URL=...`).
4. **Explicit Dotenv File**: File specified via `MINI_ENV_FILE`.
5. **Project JSON Configuration**: `.agent/config.json` in the active workspace.
6. **Global User Configuration**: `~/.mini/config.json` (unifies all global defaults and credentials).
7. **Global Legacy Dotenv**: `~/.mini/.env` (only when `MINI_HOME` / `HOME` is set; superseded by `config.json`).
8. **Provider Profiles**: Active provider JSON defaults from `~/.mini/providers/<name>.json` or builtin definitions.
9. **Hardcoded Defaults**: Safe fallbacks defined in `src/core/config/types.zig`.

> [!NOTE]
> Implicitly discovered sources (`.agent/config.json`, `~/.mini/config.json`, `~/.mini/.env`) only fill gaps: environment variables already present in the active shell are **never overwritten** by them. The sole exception is the explicitly requested `--config <path>` file, which outranks the shell environment because it is a command-line request. Configuration files that cannot be opened, are empty, or contain invalid JSON are reported as warnings on stderr instead of being skipped silently.

---

### 1.3. Global Configuration Schema (`~/.mini/config.json`)

Initialized via `./scripts/setup_home_mini.sh`, `~/.mini/config.json` provides a single file for all default backend credentials, model endpoints, and agent preferences:

```json
{
  "openai_compat_url": "https://api.openai.com/v1",
  "openai_compat_api_key": "sk-proj-...",
  "openai_compat_model": "gpt-4o-mini",
  "openai_protocol": "auto",
  "anthropic_api_key": "sk-ant-...",
  "claude_model": "claude-opus-4-5",
  "ollama_host": "http://localhost:11434",
  "ollama_model": "llama3",
  "execution_mode": "auto",
  "max_tokens": 8192,
  "dynamic_thinking_enabled": true,
  "memact_enabled": true,
  "context_window": 128000
}
```

---

### 1.4. Project JSON Configuration Schema (`.agent/config.json`)

Projects can define a `.agent/config.json` to lock in repository-specific settings (such as model, allowed tools, execution mode, or reasoning tokens) without requiring team members to configure shell variables manually:

```json
{
  "execution_mode": "auto",
  "openai_compat_model": "gpt-4o",
  "tool_allowlist": "bash,file_read,file_write,file_edit,glob,grep",
  "max_tokens": 8192,
  "dynamic_thinking_enabled": true,
  "reasoning_effort": "high",
  "memact_enabled": true,
  "memact_top_k": 8,
  "enable_structured_planning": true,
  "plan_drift_detection": true,
  "action_loop_consecutive_cap": 3,
  "action_loop_readonly_trip_cap": 10
}
```

This file is typically committed to version control so all agents operating on the codebase adhere to identical runtime constraints. Section [2](#2-environment-variables-reference) lists every supported key alongside the equivalent environment variable.

---

### 1.5. Rule Inheritance & Aggregation (`AGENTS.md`)

Unlike configurations where local values override global keys, behavioral rules follow an **additive inheritance model**:

1. **Workspace Root Rules**: `<workspace_root>/AGENTS.md` (or `CLAUDE.md`) is read first, establishing project coding conventions and repository layout instructions.
2. **Agent Directory Rules**: `.agent/AGENTS.md` is appended, specifying agent-specific operational constraints and workflows.
3. **Global Machine Rules**: `~/.mini/AGENTS.md` is appended last, adding universal preferences (e.g. personal style preferences, sensitive data redaction policies).

All discovered rules are concatenated and enclosed in `<RULE[AGENTS.md]>` tags directly inside the system prompt before every turn.

## 2. Environment Variables Reference

Every key in `config.json` maps 1:1 to an environment variable. The **JSON Key** column names the field to use in `~/.mini/config.json`, `.agent/config.json`, or an explicit `--config <path>` file; using JSON is preferred over exporting shell variables. Where a row lists two JSON keys, the first is the unified (`MINI_LLM_*`) name and the second is the legacy (`openai_compat_*`) alias — both are accepted, and the unified one wins if both are set.

> Environment variables with no JSON key (marked `—`) are runtime/process settings that cannot be expressed in `config.json`.

### 2.1. AI Provider & Backend Settings

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_LLM_URL` | `mini_llm_url` | String | — | Unified base URL for the OpenAI-compatible endpoint. Takes precedence over `OPENAI_COMPAT_URL`. |
| `OPENAI_COMPAT_URL` | `openai_compat_url` | String | — | Base URL for OpenAI-compatible endpoint (e.g., `https://api.openai.com/v1`). Legacy alias. |
| `MINI_LLM_API_KEY` | `mini_llm_api_key` | String | — | Unified API key. Takes precedence over `OPENAI_COMPAT_API_KEY`. |
| `OPENAI_COMPAT_API_KEY` | `openai_compat_api_key` | String | — | API key for the OpenAI-compatible endpoint. Legacy alias. |
| `MINI_MODEL` | `mini_model` | String | `gpt-4o-mini` | Unified model identifier. Takes precedence over `OPENAI_COMPAT_MODEL`. |
| `OPENAI_COMPAT_MODEL` | `openai_compat_model` | String | `gpt-4o-mini` | Model identifier. Legacy alias. |
| `OPENAI_COMPAT_API_HEADER` | `openai_compat_api_header` | String | `Authorization` | HTTP header name containing the API key. |
| `MINI_PROTOCOL` | `mini_protocol`, `openai_protocol` | Enum | `auto` | Protocol mode: `auto` (auto-negotiates `/chat/completions` vs `/responses`), `chat_completions`, `responses`, `messages`, or `decisions`. |
| `MINI_PROVIDER` | `mini_provider` | String | `generic` | Provider profile identifier (`deepseek`, `qwen`, `minimax`, `glm`, `kimi`, `xai`, `openai`, `vllm`, `agnes`, `generic`). |
| `OPENAI_COMPAT_PROVIDER` | `openai_compat_provider`, `openai_provider` | String | `generic` | Legacy alias for the provider profile identifier. |
| `MINI_PROVIDER_JS` | `mini_provider_js`, `openai_compat_provider_js` | String | — | Path to a custom JavaScript provider adapter script. |
| `MINI_USE_COMPLETION_TOKENS` | `openai_compat_use_completion_tokens` | Boolean | `0` | Set `1` to send `max_completion_tokens` instead of `max_tokens` in request payloads. |
| `ANTHROPIC_API_KEY` | `anthropic_api_key` | String | — | Anthropic API key. Activates Claude backend if OpenAI URL is not set. |
| `CLAUDE_MODEL` | `claude_model` | String | `claude-opus-4-5` | Model ID for Anthropic backend. |
| `OLLAMA_HOST` | `ollama_host` | String | `http://localhost:11434` | Base URL for local Ollama server. Fallback backend. |
| `OLLAMA_MODEL` | `ollama_model` | String | `llama3` | Model name for local Ollama execution. |

### 2.2. Execution Mode & Agent Parameters

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_HOME` | — | Path | `~/.mini` | Root directory for configuration, sessions, artifacts, skills, and memory logs. Bootstrap variable: cannot be set from `config.json`. |
| `MINI_EXECUTION_MODE` | `execution_mode` | Enum | `auto` | Execution mode: `auto` (model decides format), `codeact` (forces JavaScript in VM), or `tools` (native JSON schemas). |
| `MINI_MAX_TOKENS` | `max_tokens` | Integer | `24000` | Maximum generation tokens requested per turn. |
| `MINI_SYSTEM_FILE` | — | Path | — | Path to a custom markdown file (`.md`) defining the base system prompt. |
| `MINI_TOOL_ALLOWLIST` | `tool_allowlist` | String | — | Comma-separated list of permitted tool names. If set, all other tools are blocked. |
| `MINI_TOOL_BLOCKLIST` | `tool_blocklist` | String | — | Comma-separated list of blocked tool names. |
| `MINI_DEFERRED_TOOLS` | `deferred_tool_loading` | Boolean | `1` | Set `0` to disable deferred tool loading via the `tool_search` meta-tool. |
| `MINI_BUDGET_MAX_TOKENS` | `budget_max_tokens` | Integer | `10000000` | Cumulative token budget cap for an entire task. |
| `MINI_MAX_ACTS_PER_TURN` | `max_acts_per_turn` | Integer | `100` | Maximum number of acts allowed in a single turn. |

### 2.3. Reasoning & Thinking Controls

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_REASONING_EFFORT` | `reasoning_effort` | String | `null` | Initial/default reasoning effort for supported models: `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`, or `"none"`. |
| `MINI_REASONING_MAX_EFFORT` | — | String | `null` | Hard upper ceiling on dynamically modulated reasoning effort (`"none"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`). |
| `MINI_REASONING_EFFORT_DISABLED` | `reasoning_effort_disabled` | Boolean | `0` | Set `1` to strip reasoning effort parameters from all API requests. |
| `MINI_REASONING_MAX_TOKENS` | `reasoning_max_tokens` | Integer | `null` | Explicit token budget ceiling for reasoning/thinking blocks. |
| `MINI_DYNAMIC_THINKING` | `dynamic_thinking_enabled` | Boolean | `1` | Enables adaptive thinking governor, adjusting reasoning effort per turn based on complexity. |
| `MINI_DROP_THINKING_IN_HISTORY` | `drop_thinking_in_history` | Boolean | `1` | Set `0` to keep reasoning blocks in multi-turn conversation history. |
| `MINI_THINKING_TEMPERATURE` | `thinking_temperature` | Float | `1.0` | Temperature applied while the thinking governor is active. |
| `MINI_SLOW_TURN_THRESHOLD_SECS` | `slow_turn_threshold_secs` | Integer | `120` | Execution latency threshold (in seconds) before emitting a slow-turn diagnostic alert. |
| `MINI_THINKING_BUDGET` | `thinking_budget_tokens` | Integer | `null` | Anthropic extended thinking token budget. Values below `1024` are ignored. |
| `MINI_MAX_TOKENS_CONTINUE_CAP` | `max_tokens_continue_cap` | Integer | `3` | Maximum automatic continuation turns if generation is truncated by `max_tokens`. |

### 2.4. MemAct Context & Memory Management

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_MEMACT_ENABLED` | `memact_enabled` | Boolean | `1` | Set `0` to completely disable long-term memory retrieval and extraction. |
| `MINI_CONTEXT_WINDOW` | `context_window` | Integer | Auto | Model context window size in tokens (auto-detected from model capabilities). |
| `MINI_CTX_COMPACT_THRESHOLD` | `ctx_compact_threshold` | Float | `0.85` | Ratio of context window usage that triggers reactive compaction. |
| `MINI_CTX_SAFETY_MARGIN` | `ctx_safety_margin` | Float | `0.15` | Safety margin deducted from total context capacity. |
| `MINI_MEMACT_TOP_K` | `memact_top_k` | Integer | `8` | Maximum relevant memory records injected into the context prompt. |
| `MINI_MEMACT_MEMORY_BUDGET` | `memact_memory_budget` | Integer | `2000` | Maximum token allotment reserved for the retrieved memory block. |
| `MINI_MEMACT_EXTRACT` | `memact_extract` | Enum | `async` | Long-term memory extraction mode: `async` (background task), `sync`, or `off`. Automatically skipped in single-shot mode (`-e`/`--single`) unless `--memact-extract` is passed (`--no-memact-extract` disables extraction in all modes). |
| `MINI_MEMACT_EXPANSION` | `memact_expansion` | Boolean | `1` | Set `0` to disable dual-path BM25 query expansion during memory retrieval. |
| `MINI_MEMORY_DIR` | `memory_dir` | Path | `~/.mini/memory` | Custom directory for persisting project memory and knowledge stores. |
| `MINI_CLEARING_ENABLED` | `clearing_enabled` | Boolean | `1` | Enable automatic old tool-result clearing as context usage rises. |
| `MINI_CLEARING_TRIGGER_TOKENS` | `clearing_trigger_tokens` | Integer | `0` | Explicit token count threshold to trigger clearing (`0` uses `MINI_CLEARING_THRESHOLD_RATIO`). |
| `MINI_CLEARING_THRESHOLD_RATIO` | — | Float | `0.55` | Fraction of `clearing_effective_window` triggering clearing when trigger tokens is `0`. |
| `MINI_CLEARING_EFFECTIVE_WINDOW` | — | Integer | `0` | Effective window override for clearing (`0` uses resolved `context_window`). |
| `MINI_CLEARING_KEEP_TOOL_USES` | `clearing_keep_tool_uses` | Integer | `3` | Number of most recent tool uses whose outputs are preserved untouched. |
| `MINI_CLEARING_CLEAR_AT_LEAST` | `clearing_clear_at_least` | Integer | `5000` | Minimum tokens reclaimed before clearing runs. |
| `MINI_CLEARING_EXCLUDE_TOOLS` | `clearing_exclude_tools` | String | `memory_write,plan_update,compact` | Comma-separated tool names whose results are never cleared. |
| `MINI_MICRO_COMPACT_ENABLED` | `micro_compact_enabled` | Boolean | `1` | Compact oversized individual tool outputs after aging across turns. |
| `MINI_MICRO_COMPACT_TOOL_RESULT_THRESHOLD` | `micro_compact_tool_result_threshold` | Integer | `8000` | Byte threshold above which aged tool results are micro-compacted. |
| `MINI_MICRO_COMPACT_MIN_AGE_TURNS` | `micro_compact_min_age_turns` | Integer | `3` | Minimum turn age before micro-compaction applies to a tool result. |

### 2.5. Procedural Graph (PGraph)

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_MEMACT_PG_ENABLED` | `memact_pg_enabled` | Boolean | `1` | Set `0` to disable the Procedural Knowledge Graph engine. |
| `MINI_MEMACT_PG_ADVISORY` | `memact_pg_advisory` | Boolean | `1` | Set `0` to silence procedural advisory and checkpoint notifications in stderr. |
| `MINI_MEMACT_PG_H` | `memact_pg_h` | Integer | `2` | Hop distance ($H$) for extracting localized graph neighborhoods around active tools. |
| `MINI_MEMACT_PG_W` | `memact_pg_w` | Integer | `3` | Window size ($W$) of recent trajectory acts evaluated for graph localization. |
| `MINI_MEMACT_PG_AUTO_POPULATE` | `memact_pg_auto_populate` | Boolean | `1` | Automatically learn and persist frequent tool transitions ($N \ge 3$) across sessions. |

### 2.6. Action Loop Circuit Breaker

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_LOOP_CONSECUTIVE_CAP` | `action_loop_consecutive_cap` | Integer | `3` | Maximum consecutive identical tool calls before circuit breaker trips. |
| `MINI_LOOP_WINDOW_CAP` | `action_loop_window_cap` | Integer | `4` | Maximum identical tool calls within a sliding window before tripping. |
| `MINI_LOOP_READONLY_WARN` | `action_loop_readonly_warn_cap` | Integer | `5` | Consecutive exploratory/read-only actions (including read-only `bash` commands) before a warning advisory is logged. |
| `MINI_LOOP_READONLY_TRIP` | `action_loop_readonly_trip_cap` | Integer | `10` | Consecutive exploratory/read-only actions (including read-only `bash` commands such as `cd ... && cat/sed/grep/git diff`) before tripping the `readonly_budget` breaker. |
| `MINI_LOOP_MACRO_CYCLE_CAP` | `action_loop_macro_cycle_cap` | Integer | `2` | Repetition threshold for alternating macro-tool cycles. |
| `MINI_LOOP_ORBIT_CAP` | `action_loop_orbit_cap` | Integer | `2` | Repetition threshold for orbiting (A→B→A→B) tool sequences. |
| `MINI_ACTION_LOOP_DISPLAY` | `action_loop_display` | Boolean | `1` | Set `0` to suppress action loop warnings from terminal output. |

### 2.7. Structured Planning System

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_ENABLE_STRUCTURED_PLANNING` | `enable_structured_planning` | Boolean | `1` | Enables DAG-based planning engine and plan parsing. |
| `MINI_PLAN_DRIFT_DETECTION` | `plan_drift_detection` | Boolean | `1` | Automatically detects when agent actions diverge from the active plan. |
| `MINI_PLAN_MAX_STEPS` | `plan_max_steps` | Integer | `20` | Upper limit on steps allowed in a single generated plan. |
| `MINI_PLANS_DIR` | `plans_dir` | Path | `~/.mini/plans` | Storage directory for active and archived plans. |
| `MINI_PROMPT_ENFORCEMENT_ENABLED` | `prompt_enforcement_enabled` | Boolean | `0` | Set `1` to hard-enforce plan adherence in the system prompt. |
| `MINI_PLAN_VERIFICATION_GATE` | `plan_verification_gate` | Boolean | `0` | Set `1` to require automated verification checks before marking plan steps complete. |
| `MINI_PLAN_APPROVAL_GATE` | `plan_approval_gate` | Boolean | `0` | Set `1` to prompt user for explicit interactive approval before executing a plan. |
| `MINI_PLAN_SUBAGENT_DISPATCH` | `plan_subagent_dispatch` | Boolean | `0` | Set `1` to dispatch independent plan steps to parallel subagents. |
| `MINI_PLAN_REVIEW_GATE` | `plan_review_gate` | Boolean | `0` | Set `1` to mandate a two-stage code review after subagent execution. |
| `MINI_POST_COMPACT_REINJECT` | `post_compact_reinject` | Boolean | `1` | Set `0` to skip re-injecting the active plan after context compaction. |

### 2.8. Durable Tasks, Sessions & Journaling

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_SESSION` | `session_id` | String | — | Session identifier. Automatically loads and saves to `~/.mini/sessions/<id>.json`. |
| `MINI_SESSION_FILE` | `session_file` | Path | — | Direct path to a specific session JSON file. |
| `MINI_NO_HISTORY` | `history_enabled` | Boolean | `0` | Set via `history_enabled: false` in JSON; `1` for the env var means history persistence is disabled. |
| `MINI_JOURNAL_KEEP` | — | Integer | `100` | Number of most recent sessions retained before automatic pruning. One `journal_<pid>.jsonl` file is one session, so this is the file cap as well. |
| `MINI_ACT_TIMEOUT_SECS` | `act_timeout_secs` | Integer | `120` | Per-act LLM request timeout in seconds. |
| `MINI_WATCHDOG_TRACKING_S` | `watchdog_tracking_interval_s` | Integer | `10` | Watchdog tracking interval in seconds. |
| `MINI_WATCHDOG_RECAP_INTERVAL` | `watchdog_recap_interval` | Integer | `10` | Number of acts between watchdog recap summaries. |
| `MINI_WATCHDOG_INTERVAL_MS` | `watchdog_interval_ms` | Integer | `200` | Watchdog poll interval in milliseconds. |

### 2.9. Vision Input (Image Attachments)

> Note: Built-in image/video generation settings (`MINI_IMAGE_GEN_*`, `MINI_VIDEO_GEN_*`, `MINI_MEDIA_OUTPUT_DIR`) were removed; extensible media generation is delegated to external MCP servers (`~/.mini/mcp.json`).

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_IMAGE_INPUT_ENABLED` | `image_input_enabled` | Boolean | `1` | Enables `@image:<path>` prompt parsing and the `image_attach` / `mini.media("attach", path)` vision loop-back tool. |
| `MINI_IMAGE_INPUT_MAX_PER_TURN` | `image_input_max_per_turn` | Integer | `5` | Maximum image attachments parsed/attached in a single turn. |
| `MINI_IMAGE_INPUT_MAX_BYTES` | `image_input_max_bytes` | Integer | `10485760` | Maximum file size for input images (default: 10 MB). |

### 2.10. Observability & Lifecycle Hooks

| Variable | JSON Key | Type | Default | Description |
|---|---|---|---|---|
| `MINI_HOOK_COMMAND` | `hook_command` | String | — | Shell command executed on agent lifecycle events. Receives event payload via stdin. |
| `MINI_HOOKS_CONFIG` | `hooks_config_path` | Path | — | Path to a structured `hooks.json` configuration file. |
| `MINI_MCP_CONFIG` | `mcp_config` | Path | `~/.mini/mcp.json` | Path to Model Context Protocol server configuration file. |

### 2.11. JSON Keys Without an Environment Variable

A few `config.json` fields are intentionally JSON-only, because a single environment variable cannot express them (aliases handled by a resolver, or nested provider data):

| JSON Key | Location | Meaning |
|---|---|---|
| `openai_provider` | `~/.mini/config.json` | Legacy alias for `OPENAI_COMPAT_PROVIDER`; folded into `MINI_PROVIDER`/`OPENAI_COMPAT_PROVIDER` when read. |
| `history_enabled` | `~/.mini/config.json` | Inverse of `MINI_NO_HISTORY`: `true` (default) persists history, `false` disables it. |
| (entire file) | `~/.mini/providers/<name>.json` | Provider profile defaults (`url`, `api_key`, `model`, `protocol`, `reasoning_field`, `echo_policy`, `thinking_tags`, ...). See section 1.3. |

---

## 3. Example Configurations

### OpenAI GPT-4o with Native Reasoning
```bash
export OPENAI_COMPAT_URL="https://api.openai.com/v1"
export OPENAI_COMPAT_API_KEY="sk-proj-..."
export OPENAI_COMPAT_MODEL="gpt-4o"
export OPENAI_PROTOCOL="auto"
export MINI_DYNAMIC_THINKING="1"
```

### Anthropic Claude 3.5 Sonnet / 3.7 Sonnet
```bash
export ANTHROPIC_API_KEY="sk-ant-..."
export CLAUDE_MODEL="claude-3-7-sonnet-20250219"
export MINI_THINKING_BUDGET="4096"
```

Equivalent `config.json` (preferred, since shell exports are easy to lose):

```json
{
  "anthropic_api_key": "$ANTHROPIC_API_KEY",
  "claude_model": "claude-3-7-sonnet-20250219",
  "thinking_budget_tokens": 4096
}
```

### Local Ollama Server
```bash
export OLLAMA_HOST="http://localhost:11434"
export OLLAMA_MODEL="qwen2.5-coder:32b"
export MINI_EXECUTION_MODE="codeact"
```

### OpenRouter Multi-Provider Setup
```bash
export OPENAI_COMPAT_URL="https://openrouter.ai/api/v1"
export OPENAI_COMPAT_API_KEY="sk-or-..."
export OPENAI_COMPAT_MODEL="deepseek/deepseek-chat"
export OPENAI_COMPAT_PROVIDER="deepseek"
```
