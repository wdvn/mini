# RFC 003: Migrate Observation Ledger to SQLite

**Status:** Proposal (awaiting review)
**Author:** mini-agent
**Created:** 2026-11-13
**Related:** RFC 002 (queryable ledger), issue #4, issue #10

## 1. Problem Statement

RFC 002 thiết kế ledger query trên nền **JSONL append-only** (`journal.zig`, `store.zig`, `bm25.zig`). JSONL có nhược điểm:
- **Query chậm**: parse toàn bộ file mỗi lần (O(n) mỗi query), không index.
- **Không atomic**: crash giữa chừng → JSONL dở dang.
- **BM25 rebuild O(n)**: mỗi obs mới phải rebuild toàn bộ index.
- **Khó filter**: "lấy tất cả tool của act 5 trong turn 2" phải scan + parse hết.

**Mục tiêu:** Migrate ledger sang **SQLite** — bảng có index, query nhanh, atomic (WAL), filter/filter theo turn/act/tool trực tiếp bằng SQL.

## 2. Tiền đề (đã xác minh)

- **SQLite 3.46.1** có sẵn: `libsqlite3.so` + `sqlite3.h` + pkg-config (xác minh qua `ldconfig` + `pkg-config`).
- `build.zig` đã **reserved** libsqlite3 (comment dòng 13).
- mini đã dùng `@cImport` (quickjs_engine.zig:15) → pattern C binding đã có tiền lệ.
- `@cImport { @cInclude("sqlite3.h"); }` khả thi với Zig 0.16.

## 3. Thiết kế đề xuất

### 3.1 Schema SQLite

```sql
-- One DB per process: ~/.mini/sessions/<sid>/ledger_<pid>.db
-- Schema chuẩn hóa 4 cấp: session -> turn -> act -> tool_call (đúng phân cấp truy vấn RFC 002)

CREATE TABLE sessions (
  session_id  TEXT PRIMARY KEY,        -- = <sid> (journal dir)
  pid         INTEGER,                 -- process id (journal_<pid>.jsonl)
  mode        TEXT,                    -- 'repl' | 'subagent'
  started_at  INTEGER NOT NULL,
  closed_at   INTEGER                  -- NULL = còn chạy
);

CREATE TABLE turns (
  turn_id     INTEGER PRIMARY KEY,     -- auto-increment per session
  session_id  TEXT NOT NULL REFERENCES sessions(session_id),
  user_prompt TEXT,                    -- text gốc của turn (để query "turn nói về gì")
  started_at  INTEGER NOT NULL,
  ended_at    INTEGER
);
CREATE INDEX idx_turns_session ON turns(session_id);

CREATE TABLE acts (
  act_id      INTEGER PRIMARY KEY,
  turn_id     INTEGER NOT NULL REFERENCES turns(turn_id),
  stop_reason TEXT,
  response_validity TEXT,
  agent_decision TEXT,
  context_tokens INTEGER,
  created_at  INTEGER NOT NULL
);
CREATE INDEX idx_acts_turn ON acts(turn_id);

CREATE TABLE tool_calls (
  obs_id      TEXT PRIMARY KEY,        -- 'obs_<turn>_<act>_<seq>'
  act_id      INTEGER NOT NULL REFERENCES acts(act_id),
  turn_id     INTEGER NOT NULL REFERENCES turns(turn_id),
  session_id  TEXT NOT NULL REFERENCES sessions(session_id),
  tool_name   TEXT NOT NULL,
  tool_use_id TEXT,
  args        TEXT,                    -- JSON args (for display)
  summary     TEXT NOT NULL,           -- ≤30 dòng, vào history
  full_path   TEXT,                    -- ~/.mini/sessions/<sid>/obs/<obs_id>.log (nullable = lazy)
  is_error    INTEGER DEFAULT 0,
  created_at  INTEGER NOT NULL
);
CREATE INDEX idx_tc_act ON tool_calls(act_id);
CREATE INDEX idx_tc_turn ON tool_calls(turn_id);
CREATE INDEX idx_tc_session ON tool_calls(session_id);
CREATE INDEX idx_tc_name ON tool_calls(tool_name);

-- BM25 index built on summary+args; rebuild per-turn or on demand
CREATE TABLE obs_fts (
  obs_id TEXT PRIMARY KEY,
  tokens TEXT
);
```

### 3.2 API layer (`core/ledger_db.zig` — MỚI)

```zig
pub const Ledger = struct {
    db: *c.sqlite3,
    alloc: Allocator,
    pub fn open(alloc, session_id, pid) !Ledger   // ~/.mini/sessions/<sid>/ledger_<pid>.db
    pub fn initSchema(self) !void
    pub fn upsertSession(self, s) !void           // sessions row
    pub fn insertTurn(self, t) !void              // turns row (turn_id auto)
    pub fn insertAct(self, act) !void             // acts row
    pub fn insertToolCall(self, tc) !void         // tool_calls row
    // Truy vấn phân cấp session -> turn -> act -> tool
    pub fn queryTurns(self, session_id) ![]TurnRow
    pub fn queryActsByTurn(self, turn_id) ![]ActRow
    pub fn queryToolCallsByAct(self, act_id) ![]ToolCallRow
    pub fn searchObs(self, query, limit) ![]ToolCallRow  // FTS5 (fallback LIKE)
    pub fn close(self) void
};
```

### 3.3 Tích hợp

- `journal.zig`: `recordEvent` → ghi vào SQLite (thay vì append JSONL). **Giữ JSONL song song** (feature flag `MINI_LEDGER_BACKEND=sqlite|jsonl`, default `sqlite`).
- `obs_store.zig`: full output vẫn trên đĩa (`.log`), SQLite chỉ lưu metadata + pointer.
- `session_diagnostics.zig`: `ledger`/`search`/`get` query bằng SQL thay vì parse JSONL.
- `bm25.zig`: **bỏ** cho ledger (SQLite FTS5 hoặc LIKE thay thế); giữ cho memact memory (không đụng).

### 3.4 FTS5 vs LIKE

- **FTS5** (SQLite built-in full-text): nhanh, relevance rank. Cần `CREATE VIRTUAL TABLE obs_fts USING fts5(...)`.
- **LIKE** đơn giản: đủ cho session nhỏ, không cần FTS5.
- **Đề xuất:** FTS5 cho `searchObs`; fallback LIKE nếu FTS5 không available (compile-time check).

### 3.5 Migration JSONL → SQLite

- Không backfill (chỉ session mới ghi SQLite).
- Session cũ đọc JSONL (fallback) — `MINI_LEDGER_BACKEND=jsonl` cho session cũ.
- Cầu: `ledger_migrate` CLI/script đọc JSONL → insert SQLite (tùy chọn, sau).

## 4. Files ảnh hưởng

- `build.zig` — link `sqlite3` (`linkSystemLibrary("sqlite3")` + include path).
- `src/core/ledger_db.zig` — **MỚI**: SQLite wrapper (@cImport).
- `src/core/journal.zig` — ghi SQLite (giữ JSONL fallback).
- `src/core/obs_store.zig` — **MỚI** (từ RFC 002), metadata vào SQLite.
- `src/tools/session_diagnostics.zig` — query SQL.
- `src/core/memact/bm25.zig` — **không đụng** (memact dùng riêng).
- `testcases/test_ledger_sqlite.zig` — tests.

## 5. Quyết định & câu hỏi mở

**Đã chốt (sau review):**
- **DB per-PID**: `sessions/<sid>/ledger_<pid>.db` (khớp journal `journal_<pid>.jsonl` hiện tại). Không per-session.
- **Schema 4 bảng chuẩn hóa**: `sessions` → `turns` → `acts` → `tool_calls` (+ `obs_fts`), FK chuỗi đầy đủ, index trên mọi khóa truy vấn.

**Câu hỏi mở (cần chốt trước khi code):**
1. **FTS5 hay LIKE?** → Đề xuất FTS5 (nếu compile được), fallback LIKE.
2. **Giữ JSONL song song?** → Có, feature flag `MINI_LEDGER_BACKEND`, default sqlite; fallback jsonl cho session cũ.
3. **Migration backfill?** → Không, chỉ session mới.
4. **BM25 memact có đụng không?** → Không (memact memory riêng, giữ JSONL).
5. **WAL mode?** → Có (`PRAGMA journal_mode=WAL`).

## 6. Non-goals

- Không thay memact memory store (chỉ ledger observations).
- Không migrate session cũ (fallback JSONL).
- Không đụng pgraph (graph riêng).

## 7. Review notes (đối chiếu code)

- **`build.zig` chưa dùng `linkSystemLibrary`** — mini chỉ link static lib (qjs). Cần thêm pattern `exe_mod.linkSystemLibrary("sqlite3", .{ .use_pkg_config = true })` cho exe + test modules. Đây là thay đổi build mới, cần verify compile.
- **Journal hiện tại = 1 file per PID** (`journal_<pid>.jsonl`, journal.zig:141-152), KHÔNG per-session. SQLite "per-session" (`sessions/<sid>/ledger.db`) khác với journal hiện tại (per-PID). Cần chốt: SQLite per-PID (khớp journal) hay per-session (theo RFC 002)? → Đề xuất **per-PID** để khớp journal hiện tại, `sessions/<sid>/` chứa nhiều `ledger_<pid>.db`.
- **`@cImport` đã có tiền lệ** (quickjs_engine.zig:15) — OK.
- **memact bm25 không đụng** — đúng (memact memory riêng, JSONL).
