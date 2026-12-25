# Built-in Tools Reference

`mini-agent` exposes **19 built-in native tool schemas** in `src/tooling/registry.zig` (when `MINI_DEFERRED_TOOLS=1`, 13 essential tools are sent upfront and 6 deferred tools are revealed on demand via `tool_search`). In addition, `glob` and `grep` remain internally dispatchable and available via `mini.*` in CodeAct mode, while omitted from exposed native schemas so the model prefers `bash` or CodeAct batching.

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
        "description": "Shell command line to execute"
      }
    },
    "required": ["command"]
  }
  ```
- **Execution Limits**:
  - Maximum output capture: 64 KB (head-truncated if exceeded).
  - Timeout: 120 seconds default.
- **Safety Filters**: Blocks dangerous commands matching blacklist patterns:
  - `rm -rf /` or root filesystem deletion.
  - Fork bombs (`:(){ :|:& };:`).
  - Direct block device manipulation (`dd if=... of=/dev/sd*`, `mkfs.*`).
  - System power operations (`shutdown`, `reboot`, `init 0`).

---

## 2. `file_read` *(Internal / CodeAct `mini.read`)*
Reads content from a file with line-number indexing and pagination support.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "path": { "type": "string", "description": "Path to file" },
      "offset": { "type": "integer", "description": "1-indexed starting line number (default: 1)" },
      "limit": { "type": "integer", "description": "Maximum lines to read (default: 2000, max: 2000)" }
    },
    "required": ["path"]
  }
  ```
- **Constraints**:
  - Maximum file size: 10 MB.
  - Maximum lines returned per call: 2000.
  - Binary files are automatically rejected.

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
      "url": { "type": "string", "description": "Fully qualified target URL" },
      "method": { "type": "string", "enum": ["GET", "POST", "PUT", "DELETE", "HEAD"], "default": "GET" },
      "headers": { "type": "object", "description": "HTTP request headers" },
      "body": { "type": "string", "description": "Request body payload" }
    },
    "required": ["url"]
  }
  ```
- **Constraints**: Response body is capped at 30 KB. Request timeout is 30 seconds.

---

## 8. `invoke_subagent` & `batch_invoke_subagents`
Spawns one or more isolated child subagents to execute discrete sub-tasks.

- **`invoke_subagent` Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "task": { "type": "string", "description": "Self-contained task description for subagent" }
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
        "description": "List of independent task descriptions"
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
      "name": { "type": "string", "description": "Filename of the artifact (e.g., 'plan.md')" },
      "content": { "type": "string", "description": "Markdown or document content" },
      "type": { "type": "string", "description": "MIME or format type (e.g., 'markdown', 'html')" }
    },
    "required": ["name", "content"]
  }
  ```
- Writing an artifact automatically triggers the `artifact_saved` hook for external live previews.

---

## 10. `session_diagnostics`
Analyzes session execution logs and health telemetry.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "action": { "type": "string", "enum": ["analyze_recent", "inspect_session"] },
      "limit": { "type": "integer", "description": "Number of recent sessions to inspect" },
      "session_id": { "type": "string", "description": "Specific session ID to detail" }
    },
    "required": ["action"]
  }
  ```
- **Features**: Reads `journal_*.jsonl`, classifies errors (rate limits, context overflow, 5xx outages), computes token usage distributions, and generates latency/thinking profiles.

---

## 11. `skills`
Discovers and inspects registered skills adhering to the Multi-Tier Skills standard.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "operation": { "type": "string", "enum": ["list", "detail"], "default": "list" },
      "name": { "type": "string", "description": "Skill identifier (required for 'detail')" },
      "file_path": { "type": "string", "description": "Relative path to sub-resource under references/, templates/, or scripts/" }
    }
  }
  ```

---

## 12. `tool_search`
Meta-tool for deferred tool discovery. When `MINI_DEFERRED_TOOLS=1`, non-core tool schemas are omitted from the initial system prompt to save context tokens. The model calls `tool_search` to discover tools matching specific keywords.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "query": { "type": "string", "description": "Keywords describing the capability needed" }
    },
    "required": ["query"]
  }
  ```

---

## 13. `compress_done`
Collapses a finished self-contained phase out of live conversation context into a concise `[Phase Summary]`, offloading raw intermediate tool calls and outputs to disk for crash recovery.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "summary": { "type": "string", "description": "One-line summary of the finished phase (what was done + key outputs/paths)" },
      "keep_tail": { "type": "string", "description": "Optional number of most-recent messages to keep verbatim (default: 8)" }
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

## 15. `file_read`
Deferred built-in tool (discoverable via `tool_search`) that reads local files natively. Text files return line-numbered content (optional `offset`/`limit`). Local image files (PNG, JPEG, GIF, and other supported raster formats, sniffed by magic bytes) return native multimodal image blocks attached directly to the tool result (`function_call_output.output` array on Responses API, `tool_result.content` array on Anthropic Messages API, `role: "tool"` + `user` `image_url` on Chat Completions). Controlled by `MINI_IMAGE_INPUT_ENABLED`, `MINI_IMAGE_INPUT_MAX_PER_TURN`, and `MINI_IMAGE_INPUT_MAX_BYTES`. MCP tools returning `type: "image"` content blocks use the exact same native multimodal pipeline.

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

---

## 16. `codeact`
Evaluates JavaScript synchronously in the embedded QuickJS engine with access to the full `mini.*` runtime API (`mini.read`, `mini.write`, `mini.patch`, `mini.sh`, `mini.glob`, `mini.grep`, `mini.http`, `mini.sessions`, `mini.sessionDetail`, `mini.sessionKill`, `mini.setThinking`, `mini.artifact`, `mini.skill`, `mini.memoryWrite`, `mini.memoryRecall`, `mini.memoryRead`, `mini.memoryDelete`, `mini.home`). Calling `mini.read` on a local image file returns the image summary string to JS and attaches the native image block to the CodeAct result.

- **Input Schema**:
  ```json
  {
    "type": "object",
    "properties": {
      "code": {
        "type": "string",
        "description": "JavaScript code to execute synchronously in the CodeAct VM. Must use console.log(...) to return outputs in the observation. Accesses the global mini.* API."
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
