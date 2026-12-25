# Durable Tasks, Sessions & Write-Ahead Journaling

## 1. Durable Task Layer (RFC-030)

Traditional terminal coding agents hold multi-turn state exclusively in volatile process memory. If the process is interrupted (Ctrl+C), terminated, or killed due to a power outage or system crash, all progress is lost, forcing the user to re-state the problem and the model to repeat completed work.

`mini-agent` addresses this with the **Durable Task Layer (RFC-030)**.

```
┌────────────────────────────────────────────────────────┐
│ Turn Execution (Act N)                                 │
│ 1. LLM Streams Response                                │
│ 2. Tools Execute in VM                                 │
│ 3. CAS Captures File Snapshots                         │
└───────────────────────────┬────────────────────────────┘
                            │
                            ▼
┌────────────────────────────────────────────────────────┐
│ Act Boundary Checkpoint Commit                         │
│ 1. Append snapshot/delta to tasks/<hash>/<id>/history  │
│ 2. Append TaskRecord to tasks/<hash>/tasks.jsonl       │
│ 3. Flush journal event act_completed                   │
└───────────────────────────┬────────────────────────────┘
                            │
                            ▼
           [Process Crash / Power Loss / Ctrl+C]
                            │
                            ▼
┌────────────────────────────────────────────────────────┐
│ Recovery & Resume (mini --resume <task_id>)            │
│ 1. Read TaskRecord & verify consistency                │
│ 2. Replay history.jsonl into memory                    │
│ 3. Invalidate dangling intermediate state               │
│ 4. Re-enter Agent Loop with full context preserved     │
└────────────────────────────────────────────────────────┘
```

### 1.1. Storage Layout & Schema

Durable task metadata and per-task history logs are partitioned by `<project_hash>` (the FNV-1a 64-bit hash of the workspace root):
```
~/.mini/tasks/<project_hash>/
├── tasks.jsonl                  # Append-only TaskRecord log (last line per task_id wins)
└── <task_id>/
    └── history.jsonl            # Append-only history log (snapshot & delta lines; torn tail truncated on init)
```

#### `TaskRecord` Schema (`src/core/task/types.zig`)
```json
{
  "task_id": "a1b2c3d4e5f60718293a4b5c6d7e8f90",
  "project_hash": 1234567890123456789,
  "request_hash": 9876543210987654321,
  "status": "interrupted",
  "created_at": 1729281234000,
  "updated_at": 1729281290000,
  "history_seq": 4,
  "llm_calls": 4,
  "tool_calls": 9,
  "title": "Refactor protocol parser and add tests"
}
```
Valid `status` values: `running`, `completed`, `failed`, `interrupted`, `stalled`.

### 1.2. Resumption Semantics (`--resume` and `--continue`)

- **Resumption via ID**:
  ```bash
  mini-agent --resume a1b2c3d4e5f60718293a4b5c6d7e8f90
  ```
- **Continue Most Recent Task**:
  ```bash
  mini-agent --continue
  ```
  Automatically discovers and resumes the most recent resumable task in the current workspace.
- **Context Reconstruction**: The model context is reconstructed from the latest `snapshot` line plus all subsequent `delta` lines in `history.jsonl`. The model receives an explicit resumption note detailing that execution is continuing from a checkpoint, allowing it to inspect disk state and proceed without repeating completed actions.

---

## 2. Session Persistence

In addition to durable task checkpoints, `mini-agent` supports simple session saving and restoring for conversations that do not require full task lifecycle management.

### 2.1. Usage

```bash
# Start a named session (automatically saved to ~/.mini/sessions/refactor-ui.json)
mini-agent --session refactor-ui

# Continue the named session in a single-shot prompt
mini-agent --session refactor-ui -e "Continue with step 2"

# Use a direct session file path
mini-agent --session-file ./history.json
```

- When `--session` or `--session-file` is provided, the agent loads previous messages on startup, persists an **atomic per-act checkpoint** (`<path>.tmp.<pid>` renamed over `<path>` via `src/core/history/backup.zig`) after each completed act, and writes on clean turn exit (`main.zig` unwinds all `defer` blocks even on non-zero single-shot exits).
- History saving can be globally suppressed using `MINI_NO_HISTORY=1`.

---

## 3. Write-Ahead Journaling (WAL) & SQLite Telemetry (`metrics.db`)

`mini-agent` records both per-process JSONL event journals (`~/.mini/sessions/journal_<pid>.jsonl`) and a unified SQLite telemetry store (`~/.mini/metrics.db` via `src/core/metrics/`):

- **Retention**: `MINI_JOURNAL_KEEP` defaults to **100** most recent sessions (one `journal_<pid>.jsonl` per process; mirrored in `metrics.db`).
- **Explicit `SessionMode`**: Each session's `mode` (`repl`, `single_shot`, `acp`, or `subagent`) is passed explicitly from `src/main.zig` into `AgentLoop`, so `--single <file>` runs launched on a PTY are accurately recorded as `single_shot` rather than `repl`.
- **Tool Outcome Propagation**: Business-level failures (non-zero `bash` exit codes, missing `file_edit` matches, `file_write` permission errors) set `tool.ok = 0` in `metrics.db`.
- **Interrupt vs. Termination Clarity**: Interactive interrupts print `[Stopped by user (Ctrl+C)]` (`Act cancelled (interrupted by user SIGINT)`), while `SIGTERM`/`SIGHUP` termination prints `[Stopped by SIGTERM]` (`Act cancelled (terminated by SIGTERM)`).

### 3.1. Journal Event Taxonomy

Each line is a self-contained JSON object recording an `ActEventType` (`src/core/journal.zig`):

| Event Type | Description |
|---|---|
| `session_started` | Emitted once when a process opens its journal (`session_info`: `cwd`, `backend`, `model`, `protocol`, `mode`). |
| `turn_started` / `turn_ended` | Conversational turn boundaries (`turn_index`, `prompt_bytes`, `act_count`). |
| `act_started` | Beginning of a model turn / action cycle. |
| `act_completed` | Successful completion of an act, including delta token usage and latency. |
| `act_failed` | Turn failure with structured error classification. |
| `act_cancelled` | Dangling act closed on interrupt (`Act cancelled (terminated by SIGTERM)` vs `Act cancelled (interrupted by user SIGINT)`). |
| `tool_completed` | Per-tool-invocation telemetry (`seq`, `name`, `ok`, `dur_ms`, `budget_ms`). |
| `llm_call_throttled` | Upstream rate limit (HTTP 429) event with retry backoff duration. |
| `llm_provider_error` | Upstream outage (HTTP 500, 502, 503, Cloudflare 520, 522). |
| `llm_context_overflow` | Context-limit overflow signal returned by the backend. |
| `context_compacted` / `context_micro_compacted` / `context_cleared` / `memact_compacted` | Layered context compaction and clearing events. |
| `memory_written` | Layer 4 memory policy accepted a `memory_write` (add or dedup-update). |
| `act_generation_slow` | Act generation latency exceeded `MINI_SLOW_TURN_THRESHOLD_SECS`. |
| `task_completed` / `task_stalled` / `task_failed` / `task_interrupted` | Terminal task outcome events. |

### 3.2. Telemetry & Token Usage Tracking

The `act_completed` event records precise execution metrics (`src/core/journal.zig`):
```json
{
  "act_id": 3,
  "event_type": "act_completed",
  "timestamp": 1729281280000,
  "description": "Act completed",
  "session_uid": "41230@1729281200000",
  "pid": 41230,
  "project_hash": 1234567890123456789,
  "delta": {
    "act_id": 3,
    "file_snapshots": [],
    "usage": {
      "input_tokens": 1240,
      "output_tokens": 310,
      "cached_tokens": 600,
      "reasoning_tokens": 180,
      "total_tokens": 1550
    },
    "context_tokens": 8450,
    "gen_ms": 1420,
    "exec_ms": 120
  }
}
```

These journal logs and `~/.mini/metrics.db` are consumed by `session_diagnostics` and `/stats` to generate latency percentiles, slowest-tool tables, and provider reliability metrics.

---

## 4. Content-Addressed Storage (CAS) & Rollback

To guard against destructive or unintended modifications, `mini-agent` integrates a Content-Addressed Storage (CAS) mechanism (`src/core/cas.zig`).

### 4.1. File Snapshotting

- Before any mutation tool (`file_write`, `file_edit`, `mini.write`, `mini.patch`) alters a file on disk, the current contents are hashed using SHA-256.
- The snapshot blob is stored under `~/.mini/cas/<sha256>`.
- The session journal links the file modification to the CAS hash.

### 4.2. Rollback Capability

If a task fails or the user requests an undo:
- The agent reads the pre-modification CAS hash from the journal.
- Restores the original content from the CAS blob store without relying on git state or version control working trees.
