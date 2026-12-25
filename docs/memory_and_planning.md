# Memory, Layered Context Compaction & Procedural Graph

## 1. MemAct Long-Term Memory System

The **MemAct Memory System** equips `mini-agent` with persistent, project-localized memory that survives across independent process runs without requiring an external vector database.

### 1.1. Storage & Data Layout

MemAct stores all knowledge in an event-sourced, append-only JSONL log at:
```
~/.mini/memory/<project_hash>/memory.jsonl
```
Where `<project_hash>` is the FNV-1a 64-bit hash of the canonical project workspace root directory.

Each JSON record conforms to the following schema (`src/core/memact/store.zig`):
```json
{
  "id": "mem_19a1b2c3d4_1_a08c",
  "ts": 1729281234000,
  "type": "semantic",
  "content": "Project uses Zig 0.16.0 with standard library only; QuickJS is statically linked.",
  "keywords": ["zig", "quickjs", "build", "dependencies"],
  "source_session": "session_1",
  "confidence": 0.9,
  "supersedes": null,
  "node_ref": null,
  "access_count": 1,
  "last_access": 1729281234000
}
```
Deletions append a record with `"type": "tombstone"` and `"supersedes": "<target_id>"`, removing the target from the active index while preserving the JSONL audit trail.

### 1.2. Memory Categorization

MemAct organizes memories into three functional categories:
- **`semantic`**: Permanent architectural facts, invariants, design decisions, and external constraints.
- **`episodic`**: Records of past bug investigations, resolved incidents, and testing outcomes.
- **`project_state`**: Snapshots of ongoing migrations, feature branches, and temporary configuration states.

### 1.3. Retrieval Pipeline

1. **Query Formulation**: During context preparation, the agent extracts search terms from the latest user prompt.
2. **Dual-Path BM25 & Keyword Retrieval**:
   - Matches terms against an in-memory BM25 index built from the active memory log.
   - Evaluates ASCII case-insensitive keyword overlap.
   - Filters out entries marked as superseded or tombstoned.
3. **Budget Ranking & Injection**:
   - Ranks candidates by BM25 score and recency.
   - Takes up to `MINI_MEMACT_TOP_K` (default: 8) items within the token budget `MINI_MEMACT_MEMORY_BUDGET` (default: 2000 tokens).
   - Injects the resulting block into the system context.

### 1.4. Memory Lifecycle & Tools
- **Explicit Tooling**: Models can manage durable facts via `memory_write` (with policy gating, dedup, optional `keywords`, and `supersedes`), `memory_recall` (BM25 + substring fallback + recency decay), `memory_read` (lookup by ID or newest-first list), and `memory_delete` (event-sourced tombstone deletion preserving the JSONL audit trail). All four are also exposed in CodeAct as `mini.memoryWrite`, `mini.memoryRecall`, `mini.memoryRead`, and `mini.memoryDelete`.
- **Single-Shot Optimization**: In single-shot runs (`-e` / `--single`), end-of-turn `async` extraction is skipped automatically so headless workers exit without background teardown delays (override with `--memact-extract`; disable everywhere with `--no-memact-extract`). When extraction runs, reasoning effort is temporarily clamped to `"low"`.

---

## 2. Layered Context Compaction

Large tasks that span many turns can exhaust the model's context window. `mini-agent` manages context across three coordinated layers under `src/core/history/`:

### 2.1. Layer 2 — Micro-Compaction (`microcompact.zig`)
- Enabled by default (`MINI_MICRO_COMPACT_ENABLED=1`).
- Targets individual aged, oversized **re-fetchable** tool results (`file_read`, `bash`, `grep`, `glob`, `http_request`) above `MINI_MICRO_COMPACT_TOOL_RESULT_THRESHOLD` (default: `4000` estimated tokens) and older than `MINI_MICRO_COMPACT_MIN_AGE_TURNS` (default: `3` user turns).
- Mutation results (`file_edit`, `file_write`) are never shrunk here.

### 2.2. Layer 3 — Unified Compaction (`compaction.zig`)
Primary context compression path (`MINI_COMPACTION_ENABLED=1`), triggered by any of four signals:
1. **Token threshold**: context ratio crosses `MINI_CTX_COMPACT_THRESHOLD` (default: `0.75`) or absolute `MINI_COMPACT_TRIGGER_TOKENS` (taking the smaller when both are set).
2. **Phase boundary**: the model calls `compress_done(summary)` after finishing a self-contained phase.
3. **Manual command**: the user runs `/compact [instruction]` in the REPL (bypasses the circuit breaker).
4. **Overflow recovery**: backend returns HTTP 400 context-length exceeded.

Behavior and invariants:
- Replaces pre-boundary history with one structured summary (offloading the replaced raw messages to disk) and keeps a verbatim recent tail (`compaction_keep_recent_min_turns=2`, extending up to `compaction_keep_recent_tokens=20000`).
- Uses a cheap summarizer by default (`MINI_COMPACTION_CHEAP_SUMMARIZER=1`: lower reasoning effort and compact system prompt).
- Protected by a circuit breaker that disables automatic compaction after `MINI_COMPACTION_MAX_CONSECUTIVE_FAILURES` (default: `3`) consecutive failures.

### 2.3. Layer 1 — Tool-Result Clearing (`clearing.zig`)
- **Disabled by default** (`MINI_CLEARING_ENABLED=0`).
- Acts as an **emergency fallback** (`MINI_CLEARING_FALLBACK_ON_BREAKER=1`) if Layer 3 fails or its circuit breaker opens.
- Rewrites older `tool_result` bodies to a placeholder while preserving `tool_use` records, the most recent `MINI_CLEARING_KEEP_TOOL_USES` (default: `3`) tool uses, and excluded tools (`MINI_CLEARING_EXCLUDE_TOOLS`, default: `memory_write,compact`).

---

## 3. Procedural Knowledge Graph (PGraph)

While MemAct handles declarative facts, the **Procedural Graph Engine** records sequential operational knowledge: how tools transition during real-world tasks.

### 3.1. Architecture & Compact Representations

- **Event-Sourced Graph Log**: Stored at `~/.mini/memory/<project_hash>/pgraph.jsonl`.
- **Dual Representation**:
  - **Mutable Graph (`src/lib/graph/storage.zig`)**: Dynamic node and edge storage used during graph mutation and event replay.
  - **CSR/CSC Arrays (`src/lib/graph/csr.zig`)**: Compiled into **Compressed Sparse Row** and **Compressed Sparse Column** views for zero-allocation traversal and three-color DFS cycle repair.

For in-depth algorithmic and data structure specifications, refer to [Graph Engine Specification](core/graph.md).

### 3.2. Automated Transition Learning

When `MINI_MEMACT_PG_AUTO_POPULATE=1`:
- `AgentLoop` tracks pairwise tool transitions across acts and records them via `pg.recordTransition(...)`.
- If a specific tool sequence (e.g., `grep` → `file_read` → `file_edit`) occurs **3 or more times**, a directed edge is automatically committed to `pgraph.jsonl` with an incremented weight.

