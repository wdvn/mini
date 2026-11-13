# RFC 002: Queryable Observation Ledger — Session → Turn → Act → Tool

**Status:** Proposal (awaiting review)
**Author:** mini-agent
**Created:** 2026-11-13
**Related:** issue #4 (proactive observation masking), issue #10 (context bloat)

## 1. Problem Statement

Hiện tại context bơm vào LLM đến từ lịch sử tích lũy (issue #10: ~+496 tokens/act, 0 compaction). Issue #4 đã thêm `maskOlderObservations` — nhưng **mask = vứt bỏ thông tin**: model không thể truy hồi lại output cũ. Đây là bước lùi về năng lực.

**Mục tiêu:** Thay "mask mất info" bằng "mask → truy vấn được như database". Khi việc đó ổn, có thể **bỏ hẳn history khỏi turn** — model sống bằng:
- System prompt (thông tin cơ bản, ổn định)
- Ledger query (truy hồi quá khứ theo session/turn/act/tool)
- Scratch files (full output on disk)

## 2. Phát hiện: hạ tầng đã có sẵn

mini **không cần xây mới** — đã có primitives:
| Primitive | File | Dùng cho |
|---|---|---|
| Append-only JSONL event log | `core/journal.zig` (Ledger) | Lưu act lifecycle |
| Append-only entry store + index rebuild | `core/memact/store.zig` | Lưu observations bất biến |
| BM25 + RRF ranking | `core/memact/bm25.zig` | Query "tìm liên quan" |
| Dedicated obs file API (write/read/list) | `core/obs_store.zig` (MỚI) | Full output on disk |
| Query tool có sẵn | `tools/session_diagnostics.zig` | `list`/`detail`/`kill` |

> **Lưu ý:** `core/artifacts.zig` **không** được tái dùng cho observation. Artifacts là hệ
> artifact user-facing (file model chủ động tạo, có metadata + `expandArtifactReferences`,
> gắn `MINI_ARTIFACTS_DIR`). Observation log là dữ liệu nội bộ (tool output thô) — trộn vào
> artifacts sẽ làm bẩn `listArtifacts` và sai semantics. Observation có dir + API riêng.

**Gap thực sự cần lấp:**
1. Journal **không có `turn_id`** — không phân biệt được các lượt.
2. Journal **không lưu tool output** — chỉ metadata (usage, file_snapshots). Không truy hồi được nội dung.
3. `session_diagnostics` chưa có query phân cấp turn/act/tool.

## 3. Thiết kế đề xuất

### 3.1 Ledger schema mở rộng

Thêm vào `StateDelta` (journal.zig):
```zig
pub const StateDelta = struct {
    // ... existing fields ...
    turn_id:            ?usize  = null,  // NEW: group acts into turns
    tool_name:          ?[]const u8 = null,  // NEW: for tool-level queries
    tool_use_id:        ?[]const u8 = null,  // NEW: correlate with ContentBlock
    // ... existing ...
};
```

Thêm event type mới `tool_completed`:
```zig
tool_completed,  // NEW: emitted after each tool result, with summary + obs_id
```

Mỗi tool call khi hoàn thành → ghi 2 thứ:
1. **Journal event** `tool_completed` với `{act_id, turn_id, tool_name, tool_use_id, summary}` (summary ≤30 dòng, vào ledger).
2. **Full output file** tại `~/.mini/sessions/<sid>/obs/<obs_id>.log` (nếu vượt threshold), qua API obs store riêng:

```zig
// core/obs_store.zig (MỚI) — dedicated observation file store
pub fn obsDir(alloc, io, session_id) ![]u8       // ~/.mini/sessions/<sid>/obs/
pub fn writeObs(alloc, io, session_id, obs_id, content) !void
pub fn readObs(alloc, io, session_id, obs_id) ![]u8
pub fn listObs(alloc, io, session_id) ![]u8       // sorted lexicographically = chronological
```

### 3.2 Observation ID scheme (lexicographic = chronological)

```
obs_<turn>_<act>_<seq>    e.g. obs_003_002_01
```
- Trật tự thời gian suy ra từ ID (string sort).
- `seq` = 2 chữ số, đủ cho 99 tool/act.

### 3.3 Query API trong `session_diagnostics` (gộp, không tạo tool mới)

Mở rộng `operation` hiện có:

| operation | Mục đích | Trả về |
|---|---|---|
| `list` | (giữ) danh sách session | session table |
| `detail` (pid) | (giữ) tổng quan session | events + error + thinking |
| `ledger` (pid, scope) | **MỚI** truy vấn phân cấp | cây session→turn→act→tool |
| `search` (query, pid?) | **MỚI** BM25 trên summaries | `[{obs_id, turn, act, tool, summary}]` |
| `get` (obs_id) | **MỚI** full output từ đĩa | nội dung `.log` |
| `kill` (pid) | (giữ) | kill result |

`scope` cho `ledger` (mức tổng quan → chi tiết):
- `scope="session"` → toàn bộ cây (turns + acts + tools count)
- `scope="turn"` (turn_id) → acts trong turn đó
- `scope="act"` (act_id) → tools + summaries trong act
- `scope="tool"` (obs_id/tool_use_id) → summary + pointer full log

### 3.4 Thay `maskOlderObservations` bằng "mask → pointer"

Bỏ `maskOlderObservations` (issue #4) — thay bằng `archiveObservation`:
- Khi observation cũ (ngoài retention window):
  - Ghi full output ra `.log` + event `tool_completed` vào ledger.
  - Thay content trong history bằng **pointer có thể hành động**:
    ```
    [obs_003_002_01 archived | bash "zig build test" | 13/13 passed, exit 0
     | full: session_diagnostics(operation="get", obs_id="obs_003_002_01")]
    ```
- Model thấy tóm tắt + **đường truy hồi** → không mất năng lực.

### 3.5 Lộ trình tới "bỏ history khỏi turn"

```
Giờ:         history đầy đủ → mask mất info (issue #4)         ❌
RFC này:     mask → pointer + ledger query (session/turn/act/tool)  ✅
Giai đoạn 2: system prompt + ledger(search/get) + chỉ N act gần nhất raw
Giai đoạn 3: bỏ hẳn history — model sống bằng system prompt + ledger + scratch
```

## 4. Các quyết định thiết kế (đã chốt với user)

| Câu hỏi | Quyết định |
|---|---|
| Query surface | **Gộp vào `session_diagnostics`** (không tạo tool mới) |
| Mask | **Bỏ `maskOlderObservations`**, thay bằng pointer + archive |
| Phân cấp truy vấn | **session → turn → act → tool** (4 mức) |
| Mục tiêu | Model có cái nhìn tổng quan khi hoàn thành step trong ledger |

## 5. Files ảnh hưởng

- `src/core/journal.zig` — thêm `turn_id`, `tool_name`, `tool_use_id`, event `tool_completed`
- `src/core/agent/turn.zig` — set `turn_id` khi start turn; emit `tool_completed`
- `src/core/agent/execution.zig` — emit `tool_completed` sau mỗi tool result; gọi `archiveObservation`
- `src/core/history/append.zig` — thay `maskOlderObservations` bằng `archiveObservations`
- `src/tools/session_diagnostics.zig` — thêm `ledger`/`search`/`get` operations
- `src/core/obs_store.zig` — **MỚI**: dedicated observation file store (writeObs/readObs/listObs)
- `testcases/test_queryable_ledger.zig` — tests

## 6. Quyết định & câu hỏi mở

**Đã chốt (sau review L1):**
- **obs dir**: `~/.mini/sessions/<sid>/obs/` — dir riêng cho observation nội bộ, KHÔNG dùng `artifacts/`. (Bỏ `artifacts.zig` khỏi thiết kế.)

**Câu hỏi mở (cần chốt trước khi code):**
1. **Retention**: giữ vĩnh viễn theo session, hay TTL/LRU?
2. **BM25 scope**: index toàn session hay per-turn?
3. **Migration**: có cần backfill journal cũ không, hay chỉ session mới?
4. **Turn boundary**: turn = 1 user prompt (từ `addUser` đến act cuối)? Xác nhận.

## 7. Non-goals (ngoài scope RFC này)

- Giai đoạn 2 & 3 (bỏ history hoàn toàn) — chỉ thiết kế, chưa implement.
- Out-of-band full log GC.
