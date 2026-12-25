# Built-in Tools Reference

`mini-agent` exposes **19 built-in native tool schemas** in `src/tooling/registry.zig` (when `MINI_DEFERRED_TOOLS=1`, 13 essential tools are sent upfront and 6 deferred tools are revealed on demand via `tool_search`). In addition, `glob` and `grep` remain internally dispatchable and available via `mini.*` in CodeAct mode, while omitted from exposed native schemas so the model prefers `bash` or CodeAct batching.

Every tool schema receives a compile-time injected `timeout_ms` property (clamped `1000..3600000`). Model-supplied estimates are floored at `defaultMs / 2` for the tool's kind; explicit operator environment overrides (`MINI_TOOL_TIMEOUT_<KIND>_MS`, `MINI_TOOL_TIMEOUT_<TOOL>_MS`, `MINI_TOOL_TIMEOUT_DEFAULT_MS`) take precedence and bypass the floor.

All tools pass through the centralized policy guard in `src/tooling/registry.zig`, which strictly enforces allowlist and blocklist rules (`MINI_TOOL_ALLOWLIST`, `MINI_TOOL_BLOCKLIST`). Business-level failures (e.g., non-zero `bash` exit codes or failed `file_edit` matches) propagate `is_error = true` to both model observations and `~/.mini/metrics.db` (`tool.ok = 0`).

---

## 1. `bash`
Executes a shell command on the host system, preferring `/bin/bash -c` (falling back to `/usr/bin/bash`, then `/bin/sh` if bash is absent), so bashisms such as `${PIPESTATUS[0]}`, arrays, and `set -o pipefail` work reliably. Returns combined standard output and standard error, setting `is_error = true` whenever exit status is non-zero or terminated by a signal.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "command": {
        "type": "string",
        "description": "The exact shell command to execute. Must be a non-empty string.",
        "minLength": 1
      },
      "timeout_ms": {
        "type": "integer",
        "description": "Optional per-call timeout in milliseconds (default 600000, clamped 1000..3600000)."
      }
    },
    "required": ["command"]
  }
  ```
- **Execution Limits**:
  - Maximum output capture: 64 KB (head-truncated if exceeded).
  - Timeout: 600 seconds (`600000` ms) default (overridable via `timeout_ms` or `MINI_TOOL_TIMEOUT_BASH_MS`).
- **Safety Filters**: Blocks dangerous commands matching blacklist patterns:
  - `rm -rf /` or root filesystem deletion.
  - Fork bombs (`:(){ :|:& };:`).
  - Direct block device manipulation (`dd if=... of=/dev/sd*`, `mkfs.*`).
  - System power operations (`shutdown`, `reboot`, `init 0`).

---

## 2. `file_read`
Essential built-in tool (always exposed upfront) that reads local files natively. Text files return line-numbered content (optional `offset`/`limit`). Local image files (PNG, JPEG, GIF, WebP, sniffed by magic bytes) return native multimodal image blocks attached directly to the tool result (`function_call_output.output` array on Responses API, `tool_result.content` array on Anthropic Messages API, `role: "tool"` + `user` `image_url` on Chat Completions). Controlled by `MINI_IMAGE_INPUT_ENABLED`, `MINI_IMAGE_INPUT_MAX_PER_TURN`, and `MINI_IMAGE_INPUT_MAX_BYTES`. MCP tools returning `type: "image"` content blocks use the exact same native multimodal pipeline.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "path": { "type": "string", "description": "Path to local text or image file" },
      "offset": { "type": "integer", "description": "1-based starting line offset for text files (default: 0)" },
      "limit": { "type": "integer", "description": "Maximum lines to read for text files (default: 2000)" }
    },
    "required": ["path"]
  }
  ```
- **Constraints**:
  - Maximum text file size: 10 MB; maximum lines returned per call: 2000.
  - Supported raster images are returned as native multimodal blocks; other binary files are rejected.

---

## 3. `file_write`
Creates a new file or overwrites an existing file with the provided content.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "path": { "type": "string", "description": "Target file path" },
      "content": { "type": "string", "description": "Full file content" }
    },
    "required": ["path", "content"]
  }
  ```
- **Safety & Guarantees**:
  - Automatically creates intermediate parent directories.
  - Automatically captures a SHA-256 CAS snapshot of the previous version before modifying the file.
  - Denies writes targeting system directories (`/etc`, `/proc`, `/sys`, `/dev`).

---

## 4. `file_edit`
Performs an exact string replacement within an existing file.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "path": { "type": "string", "description": "Target file path" },
      "old_string": { "type": "string", "description": "Unique string to replace" },
      "new_string": { "type": "string", "description": "Replacement string" }
    },
    "required": ["path", "old_string", "new_string"]
  }
  ```
- **Requirements**:
  - `old_string` must match exactly one occurrence in the target file.
  - If `old_string` is not found or occurs multiple times, the tool aborts with an error without mutating the file.

---

## 5. `glob` *(Internal / CodeAct `mini.glob`)*
Finds files matching wildcard patterns relative to a target directory.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "pattern": { "type": "string", "description": "Glob pattern (e.g., '**/*.zig')" },
      "path": { "type": "string", "description": "Directory to search (default: '.')" }
    },
    "required": ["pattern"]
  }
  ```
- **Returns**: Newline-delimited list of matching relative file paths.

---

## 6. `grep` *(Internal / CodeAct `mini.grep`)*
Searches text across files in a directory using literal strings or regular expressions.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "pattern": { "type": "string", "description": "Search pattern or regex" },
      "path": { "type": "string", "description": "Directory or file path (default: '.')" },
      "case_insensitive": { "type": "string", "description": "'true' or 'false'" }
    },
    "required": ["pattern"]
  }
  ```
- **Constraints**:
  - Result limit: 200 lines maximum.
  - Automatically ignores binary files and files larger than 1 MB.

---

## 7. `http_request`
Performs an outbound HTTP request using Zig's native `std.http.Client` (`src/lib/http_request.zig`).

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "url": { "type": "string", "description": "Full URL (e.g. https://api.example.com/data)" },
      "method": { "type": "string", "enum": ["GET", "POST", "PUT", "DELETE", "PATCH"], "description": "HTTP method (default: GET)" },
      "headers": { "type": "object", "description": "JSON object with headers (e.g. {\"Content-Type\": \"application/json\"})" },
      "body": { "type": "string", "description": "Request body (for POST, PUT, PATCH)" }
    },
    "required": ["url"]
  }
  ```
- **Constraints**: Response body is capped at 30 KB by default. Per-request HTTP library default timeout is 30 seconds; enclosing tool-call deadline defaults to 120 seconds (`MINI_TOOL_TIMEOUT_HTTP_MS`).

---

## 8. `invoke_subagent` & `batch_invoke_subagents`
Spawns one or more isolated child subagents to execute discrete sub-tasks.

- **`invoke_subagent` Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "task": { "type": "string", "description": "Detailed task for subagent" }
    },
    "required": ["task"]
  }
  ```
- **`batch_invoke_subagents` Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "tasks": {
        "type": "array",
        "items": { "type": "string" },
        "description": "List of tasks for parallel subagents"
      }
    },
    "required": ["tasks"]
  }
  ```

---

## 9. `artifact_write`, `artifact_read`, `artifact_list`
Manages session deliverables (plans, diffs, walkthroughs, diagrams) saved to disk.

- **Storage Path**: `~/.mini/artifacts/<session_id>/<name>`
- **`artifact_write` Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "name": { "type": "string", "description": "Artifact filename (e.g., plan.md, walkthrough.md, preview.html, diagram.svg)" },
      "content": { "type": "string", "description": "Artifact content" },
      "title": { "type": "string", "description": "Short title for artifact" },
      "type": { "type": "string", "enum": ["markdown", "html", "svg", "code", "diff", "text"], "description": "Artifact type (default: markdown)" },
      "summary": { "type": "string", "description": "Brief summary of artifact content" },
      "user_facing": { "type": "string", "enum": ["true", "false"], "description": "true if intended for user presentation" }
    },
    "required": ["name", "content"]
  }
  ```
- Writing an artifact automatically triggers the `artifact_saved` hook for external live previews.

---

## 10. `session_diagnostics`
Diagnoses previous run issues, inspects session logs (`~/.mini/sessions/journal_<pid>.jsonl`), manages running processes, and reads aggregate telemetry from the metrics store (`~/.mini/metrics.db`, default `MINI_LEDGER_BACKEND=sqlite` with `jsonl` fallback).

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "operation": {
        "type": "string",
        "enum": ["list", "detail", "kill", "stats"],
        "description": "list (session list), detail (session detail by PID), kill (stop process), stats (aggregate telemetry from the metrics store)"
      },
      "pid": { "type": "integer", "description": "PID of mini-agent or subagent process (detail, kill)" },
      "signal": { "type": "string", "description": "Signal for kill (default: SIGTERM or SIGKILL)" },
      "since": { "type": "string", "description": "stats only: time window such as 7d, 24h, 90m (default: all retained history)" },
      "model": { "type": "string", "description": "stats only: filter by model name" },
      "tool": { "type": "string", "description": "stats only: filter by tool name" },
      "project_hash": { "type": "integer", "description": "stats only: filter by project (fnv1a_64 of the workspace root)" }
    },
    "required": ["operation"]
  }
  ```
- **Features**: Classifies errors (rate limits, context overflow, 5xx outages), computes latency percentiles, slowest tools, provider errors, and thinking profiles.

---

## 11. `skills`
Discovers and inspects registered skills adhering to the Multi-Tier Skills standard.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "operation": { "type": "string", "enum": ["list", "search", "detail"], "description": "list, search, or detail" },
      "name": { "type": "string", "description": "Skill or tool name (for detail)" },
      "query": { "type": "string", "description": "Keyword to match skill names and descriptions (for search)" },
      "limit": { "type": "integer", "description": "Max matches to return (for search, default 10)" },
      "file_path": { "type": "string", "description": "Optional sub-path relative to skill folder (e.g. 'references/api.md', 'templates/spec.md')" }
    },
    "required": []
  }
  ```

---

## 12. `tool_search`
Meta-tool for deferred tool discovery. When `MINI_DEFERRED_TOOLS=1`, non-essential tool schemas are omitted from the initial system prompt to save context tokens. The model calls `tool_search` to discover matching hidden built-in and MCP tools (and triggers lazy stdio MCP server discovery via `ensureServersForSearch`).

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "query": { "type": "string", "description": "Tool name or keyword to match against hidden tool names and descriptions" },
      "limit": { "type": "integer", "description": "Max matches to return (default 10)" }
    },
    "required": ["query"]
  }
  ```

---

## 13. `compress_done`
Runs unified Layer 3 context compaction after completing a self-contained phase: offloads older messages to disk and replaces them with a structured summary incorporating your phase note.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "summary": { "type": "string", "description": "Concise summary of what the finished phase accomplished and key outputs/paths." }
    },
    "required": ["summary"]
  }
  ```

---

## 14. `memory_write`, `memory_recall`, `memory_read`, `memory_delete`
Full Layer 4 MemAct tool suite backed by `~/.mini/memory/<project_hash>/memory.jsonl` (with aliases `memory_search` → `memory_recall`, `memory_list` → `memory_read`, `memory_forget` → `memory_delete`).

- **`memory_write`** — persists a durable fact with secret filtering, per-entry token cap, per-session write cap, exact-duplicate skip, near-duplicate `supersedes` dedup, optional `keywords`, and explicit `supersedes`:
  ```json
  {
    "type": "object",
    "properties": {
      "content": { "type": "string", "description": "Self-contained fact worth surviving the session" },
      "kind": { "type": "string", "description": "Optional label: decision | constraint | failing_test | file_state | semantic | episodic | project_state" },
      "keywords": { "type": "array", "items": { "type": "string" }, "description": "Optional retrieval keywords (up to 8)" },
      "supersedes": { "type": "string", "description": "Optional active memory ID to supersede" }
    },
    "required": ["content"]
  }
  ```
- **`memory_recall`** — searches active memories via BM25 ranking (with ASCII case-insensitive substring fallback) and recency decay (`query` required, optional `limit` 1..50 and `type` filter).
- **`memory_read`** — reads a specific active memory entry by `id`, or lists active entries newest-first (optional `type`, `limit` 1..100, `offset`).
- **`memory_delete`** — deletes an active memory entry by `id` via an event-sourced tombstone record (preserving the JSONL audit trail).

---

## 15. `codeact`
Evaluates JavaScript synchronously in the embedded QuickJS engine with access to the full `mini.*` runtime API (`mini.read`, `mini.write`, `mini.patch`, `mini.sh`, `mini.glob`, `mini.grep`, `mini.http`, `mini.sessions`, `mini.sessionDetail`, `mini.sessionKill`, `mini.setThinking`, `mini.artifact`, `mini.skill`, `mini.memoryWrite`, `mini.memoryRecall`, `mini.memoryRead`, `mini.memoryDelete`, `mini.home`). Calling `mini.read` on a local image file returns the image summary string to JS and attaches the native image block to the CodeAct result.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "code": {
        "type": "string",
        "description": "JavaScript code to execute synchronously in the CodeAct VM. Must use console.log(...) to return outputs in the observation. Accesses the global mini.* API."
      },
      "timeout_ms": {
        "type": "integer",
        "description": "Optional per-call timeout in milliseconds for the whole script (default 600000, clamped 1000..3600000)."
      }
    },
    "required": ["code"]
  }
  ```
- **Execution Constraints**:
  - Code runs synchronously (no top-level `await`, no `Promise`).
  - Output capture requires `console.log(...)` — data printed to stdout appears in the `[CodeAct Execution Output]` observation block.
  - Multi-operation batching: multiple file reads, grep searches, and shell commands can be executed together in a single script turn.
  - Dual execution paths: Models can invoke `codeact` via native JSON tool calls or write raw triple-backtick ` ```js ` blocks.
