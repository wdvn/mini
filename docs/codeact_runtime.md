# CodeAct Runtime & JavaScript VM Specification

## 1. Overview

The **CodeAct Runtime** is the core execution engine of `mini-agent`. In contrast to conventional AI agents that rely on isolated, single-step JSON tool calls, `mini-agent` prompts the language model to write structured JavaScript (`ES2023+`) programs inside triple-backtick ` ```js ` blocks.

These programs execute within an embedded QuickJS-ng engine linked directly into the binary. A single JavaScript snippet can perform loops, conditions, file manipulation, shell command execution, and network calls synchronously or asynchronously in a single agent turn.

---

## 2. VM Architecture & Sandbox Isolation

### 2.1. Per-Act VM Isolation

To guarantee deterministic execution and eliminate side-effects across conversation turns:
- **Fresh `JSRuntime` & `JSContext` per Eval**: Before each evaluation, `resetContext()` tears down any previous `JSContext` and `JSRuntime` and initializes fresh instances.
- **Scope Contamination Prevention**: Top-level variables (`const`, `let`, `var`) and function declarations cannot collide across turns, preventing `SyntaxError: identifier already declared` failures when the model repeats variable names.
- **Context Teardown**: Upon completion of the Act, all runtime/context-specific allocations are freed, while `ProcessManager` and host C-ABI state remain persistent.

### 2.2. Resource Limits & Timeout Guards

QuickJS is configured with strict operational boundaries:
- **Memory Ceiling**: Maximum 128 MB heap allocation per runtime. Exceeding this limit throws an out-of-memory exception back to the agent loop.
- **Stack Limit**: Maximum 1 MB stack depth to prevent recursion overflow crashes.
- **CPU Burst Guard**: An interrupt handler checks elapsed CPU execution time. If a script executes continuously without returning control or performing I/O (`renewActivity()`) for more than **5.0 seconds**, the VM interrupts evaluation.
- **Per-Tool-Call Wall-Clock Deadline**: The same interrupt handler checks `tool_timeout.isCancelled()`, stopping even I/O-active scripts once the enclosing `codeact` call budget expires (default 600s, overridable via `timeout_ms` or `MINI_TOOL_TIMEOUT_CODEACT_MS`).

### 2.3. Output Capture & Truncation

- `console.log(...)`, `console.warn(...)`, and `console.error(...)` write into an internal memory buffer.
- The output buffer is capped at **64 KB** per Act. If the buffer overflows, earlier lines are truncated with a `[... output truncated ...]` notice, prioritizing the most recent observations.

---

## 3. JavaScript API Reference (`mini.*`)

The runtime exposes the `mini` global object to the JavaScript context via C-ABI exports (`src/runtime/js_bindings.zig`).

### 3.1. Filesystem APIs

#### `mini.read(path, offset?, limit?)`
Reads lines from a local text file, or attaches a local raster image (PNG, JPEG, GIF, WebP) as native multimodal content on the CodeAct result (up to `image_input_max_per_turn`).
- **Arguments**:
  - `path` (`string`): Absolute or relative file path.
  - `offset` (`number`, optional): 1-indexed line offset to start reading from. Default: `1`.
  - `limit` (`number`, optional): Maximum lines to read. Default: `2000`.
- **Returns**: `string` — Line-numbered file content for text files, or a short summary string when an image is attached.
- **Throws**: Error if file does not exist or exceeds the 10 MB size ceiling.
- **Example**:
  ```javascript
  const header = mini.read("src/main.zig", 1, 20);
  console.log(header);
  ```

#### `mini.write(path, content)`
Creates a new file or overwrites an existing file. Automatically creates intermediate parent directories.
- **Arguments**:
  - `path` (`string`): Target file path.
  - `content` (`string`): File content to write.
- **Returns**: `object` — `{ ok: boolean, message: string }`.
- **Security**: Denies writes to `/etc`, `/proc`, `/sys`, and `/dev`. Takes a SHA-256 CAS snapshot of the existing file prior to modification.
- **Example**:
  ```javascript
  const res = mini.write("build/output.txt", "Build completed successfully.\n");
  console.log(res.ok, res.message);
  ```

#### `mini.patch(path, oldStr, newStr)`
Performs a surgical string replacement in a file. `oldStr` must match uniquely in the target file.
- **Arguments**:
  - `path` (`string`): Target file path.
  - `oldStr` (`string`): Exact unique substring to find.
  - `newStr` (`string`): Replacement string.
- **Returns**: `object` — `{ ok: boolean, message: string }`.
- **Example**:
  ```javascript
  const res = mini.patch("src/main.zig", 'pub const VERSION = "1.0.0";', 'pub const VERSION = "1.1.0";');
  console.log(res.ok, res.message);
  ```

#### `mini.exists(path)`
Checks if a file or directory exists.
- **Arguments**: `path` (`string`).
- **Returns**: `boolean`.

#### `mini.stat(path)`
Retrieves metadata for a path. Throws an internal error if the path cannot be stat'd.
- **Arguments**: `path` (`string`).
- **Returns**: `object` — `{ size: number, isFile: boolean, isDir: boolean, modified: number }`.

---

### 3.2. Search & Pattern Matching APIs

#### `mini.glob(pattern, basePath?)`
Finds files matching wildcard patterns (`*`, `**`, `?`).
- **Arguments**:
  - `pattern` (`string`): Glob pattern (e.g. `**/*.zig`).
  - `basePath` (`string`, optional): Starting directory. Default: `"."`.
- **Returns**: `string[]` — Array of matching file paths.
- **Example**:
  ```javascript
  const testFiles = mini.glob("testcases/test_*.zig");
  console.log(`Found ${testFiles.length} test files`);
  ```

#### `mini.grep(pattern, path?)`
Searches file contents using literal strings or regular expressions.
- **Arguments**:
  - `pattern` (`string`): Search pattern.
  - `path` (`string`, optional): Search root directory or file path. Default: `"."`.
- **Returns**: `Array<{ path: string, line: number, text: string }>` — Array of parsed matches.
- **Example**:
  ```javascript
  const results = mini.grep("fn executeTool", "src/");
  for (const r of results) console.log(`${r.path}:${r.line}: ${r.text}`);
  ```

---

### 3.3. Command & Process Management APIs

#### `mini.sh(command, opts?)`
Executes a shell command synchronously and returns the structured result.
- **Arguments**:
  - `command` (`string`): Shell command to execute (prefers `/bin/bash -c`, falling back to `/usr/bin/bash`, then `/bin/sh`).
  - `opts` (`object`, optional): `{ timeout_ms?: number }` — optional nested deadline clamped to the outer `codeact` budget.
- **Returns**: `object` — `{ ok: boolean, exitCode: number, stdout: string, stderr: string }`.
- **Security**: Commands matching dangerous patterns (e.g., `rm -rf /`, `> /dev/sd*`) are blocked by the safety filter.
- **Example**:
  ```javascript
  const res = mini.sh("git rev-parse --abbrev-ref HEAD");
  console.log(`Current branch: ${res.stdout.trim()}`);
  ```

#### `mini.shStream(command)`
Executes a command with inherited stdio in a managed process group while polling the active tool deadline (`TERM` then `KILL` on expiry).
- **Arguments**: `command` (`string`).
- **Returns**: `number` — Exit code (or signal number).

#### `mini.shBackground(command)`
Spawns a detached background job managed by the internal `ProcessManager`.
- **Arguments**: `command` (`string`).
- **Returns**: `object` — `{ jobId: string, pid: number, logPath: string }`.
- **Example**:
  ```javascript
  const job = mini.shBackground("npm run dev");
  console.log(`Started dev server with Job ID: ${job.jobId} (PID ${job.pid})`);
  ```

#### `mini.jobStatus(jobId)`
Queries the execution status of a background job.
- **Arguments**: `jobId` (`string`).
- **Returns**: `{ running: boolean, pid: number, exitCode?: number } | null`.

#### `mini.jobLogs(jobId, lines?)`
Reads the recent log output of a running or terminated background job.
- **Arguments**:
  - `jobId` (`string`).
  - `lines` (`number`, optional): Number of trailing lines to read. Default: `50`.
- **Returns**: `string` — Sliced log content.

#### `mini.jobKill(jobId, signal?)`
Sends a termination signal to a background process group.
- **Arguments**:
  - `jobId` (`string`).
  - `signal` (`string`, optional): Signal name (e.g., `"SIGTERM"`, `"SIGKILL"`).
- **Returns**: `boolean` — `true` if signal was successfully sent.

---

### 3.4. Networking & HTTP APIs

#### `mini.http(method, url, opts?)`
Performs an HTTP request using Zig's native standard library HTTP client (`src/lib/http_request.zig`).
- **Arguments**:
  - `method` (`string`): `"GET" | "POST" | "PUT" | "DELETE" | "PATCH" | "HEAD"`.
  - `url` (`string`): Fully qualified URL.
  - `opts` (`object`, optional):
    - `headers` (`object`): Key-value pairs of request headers.
    - `body` (`string`): Request payload string.
    - `max_body_size` (`number`): Optional response body byte cap.
    - `timeout_s` (`number`): Timeout in seconds (clamped to the enclosing tool deadline). Default: `30`.
    - `timeout_ms` (`number`): Timeout in milliseconds (overrides `timeout_s`, rounded up to whole seconds, clamped to the enclosing tool deadline).
- **Returns**: `object` — `{ status: number, body: string, truncated: boolean, headers: object }`.
- **Example**:
  ```javascript
  const res = mini.http("GET", "https://api.github.com/repos/ziglang/zig/releases/latest", {
    headers: { "User-Agent": "mini-agent", "Accept": "application/json" }
  });
  if (res.status === 200) {
    const data = JSON.parse(res.body);
    console.log("Latest Zig release:", data.tag_name);
  }
  ```

---

### 3.5. Knowledge, Skills & Artifact APIs

#### `mini.skill(name, file_path?)`
Loads documentation, instructions, or sub-resources from a registered skill adhering to RFC-031.
- **Arguments**:
  - `name` (`string`): Name of the skill directory.
  - `file_path` (`string`, optional): Relative path to a sub-resource in `references/`, `templates/`, or `scripts/`.
- **Returns**: `string` — File contents of the skill guide or sub-resource.
- **Security**: Strictly prevents path traversal (`..` or absolute paths outside the skill directory).
- **Example**:
  ```javascript
  const guide = mini.skill("brainstorming");
  const spec = mini.skill("kubernetes-ops", "references/api_spec.md");
  ```

#### `mini.artifact(name, content)`
Persists a deliverable (such as an implementation plan, architectural diagram, or report) to the session artifact store (`~/.mini/artifacts/<session_id>/`).
- **Arguments**:
  - `name` (`string`): Artifact filename (e.g. `plan.md`, `preview.html`).
  - `content` (`string`): Content of the artifact.
- **Returns**: `string` — Status/path string returned by the artifact tool. Triggers the `artifact_saved` lifecycle hook for external live-preview consumers.

#### `mini.sessions()` / `mini.sessionDetail(pid)` / `mini.sessionKill(pid, signal?)`
Inspects active or recent session journals and manages child/peer session processes:
- `mini.sessions()`: Lists tracked sessions from `~/.mini/sessions/`.
- `mini.sessionDetail(pid)`: Returns parsed journal details for a process ID.
- `mini.sessionKill(pid, signal?)`: Sends a signal name (`"SIGTERM"` default, or `"SIGKILL"`) to a tracked PID.

---

### 3.6. MemAct Memory APIs

Direct bindings to the Layer 4 project memory store (`~/.mini/memory/<project_hash>/memory.jsonl`):

#### `mini.memoryWrite(content, opts?)`
- **Arguments**:
  - `content` (`string`): Self-contained fact worth surviving the session.
  - `opts` (`string | object`, optional): Kind string, or `{ kind?: string, keywords?: string[], supersedes?: string }`.
- **Returns**: `object` — `{ ok: boolean, message: string }`.

#### `mini.memoryRecall(query, opts?)`
- **Arguments**:
  - `query` (`string`): Search query or keywords.
  - `opts` (`number | object`, optional): Limit integer, or `{ limit?: number, type?: "semantic" | "episodic" | "project_state" }`.
- **Returns**: `string` — Formatted ranked matches.

#### `mini.memoryRead(opts?)`
- **Arguments**:
  - `opts` (`string | object`, optional): Memory `id` string, or `{ id?: string, type?: string, limit?: number, offset?: number }`.
- **Returns**: `string` — Full entry detail or newest-first list.

#### `mini.memoryDelete(id)`
- **Arguments**: `id` (`string`) — Active memory ID to tombstone.
- **Returns**: `object` — `{ ok: boolean, message: string }`.

---

### 3.7. Cognitive Control & Environment Properties

#### `mini.setThinking(levelOrTokens)`
Dynamically adjusts reasoning and thinking budget for subsequent turns.
- **Arguments**:
  - `levelOrTokens` (`string | number`): `"minimal"`, `"low"`, `"medium"`, `"high"`, `"none"`, `"off"`, or an explicit integer token budget (`<= 0` disables).
- **Returns**: `boolean`.
- **Effect**: Updates the model configuration for the next request. Use `"low"` for exploratory or repetitive tasks, and `"high"` for architecture and root-cause analysis.

#### `mini.env(varName)`
Reads an environment variable from the active process environment.
- **Arguments**: `varName` (`string`).
- **Returns**: `string | null`.

#### `mini.workspaceRoot`
- **Type**: `string`.
- **Description**: The resolved root directory of the active workspace.

#### `mini.sessionId`
- **Type**: `string`.
- **Description**: The active session identifier.

#### `mini.home`
- **Type**: `string`.
- **Description**: Resolved `MINI_HOME` root directory (default: `~/.mini`).

---

## 4. Security Guards & Policy Filtering

Policy-guarded `mini.*` bindings are routed through the central guards in `src/runtime/js_bindings.zig`:

1. **Policy + Same-Script Dedup + Pre-Hook (`guardAndDispatchPre`)**:
   - Applied to `mini.sh` (`bash`), `mini.read` (`file_read`), `mini.write` (`file_write`), `mini.patch` (`file_edit`), `mini.glob` (`glob`), `mini.grep` (`grep`), `mini.http` (`http_request`), and `mini.skill` (`skills`).
   - If a tool is disabled by `MINI_TOOL_ALLOWLIST` or `MINI_TOOL_BLOCKLIST`, calling the corresponding `mini.*` method immediately throws a JavaScript `TypeError` stating that the tool is blocked by policy.
   - Computes a fuzzy argument hash within the current Act; duplicate calls with identical arguments in the same script are rejected to prevent runaway loops.
2. **Policy + Pre/Post Hooks Without Dedup (`guardPolicyAndPreHook`)**:
   - Applied to `mini.memoryWrite` (`memory_write`), `mini.memoryRecall` (`memory_recall`), `mini.memoryRead` (`memory_read`), and `mini.memoryDelete` (`memory_delete`) so a single script can perform stateful `read -> write -> read` sequences.
3. **Lifecycle Hooks**:
   - Dispatches `pre-tool-use` and `post-tool-use` events to configured monitoring hooks.
