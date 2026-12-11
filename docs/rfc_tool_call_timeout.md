# RFC: Bỏ watchdog — timeout cho mọi tool call (mini)

> Trạng thái: triển khai trong branch `feat/tool-call-timeouts`, chưa merge.
> Phạm vi: repo `wdvn/mini` (agent dùng trong ocypode). Không đụng ocypode.

## 1. Vấn đề

Watchdog cũ (Thread 2) giám sát toàn act: poll 200ms, timeout theo act
(`MINI_ACT_TIMEOUT_S`, mặc định 0 = tắt), khi quá hạn gọi interrupt handler
(SIGTERM) rồi force-kill (SIGKILL), và có thể hỏi supervisor LLM để gia hạn/kill.
Hệ quả:

- Một tool lành tính nhưng lâu (build/test dài, MCP chậm) bị giết oan vì
  vượt ngưỡng act, dù bản thân nó khỏe.
- Ngược lại tool treo cứng vẫn sống đến khi act-timeout — và nếu act đang
  "sinh động" nhờ stream khác, watchdog không nổ.
- Supervisor LLM thêm một round-trip LLM không xác định mỗi lần nghi treo.

## 2. Nguyên tắc mới

- **Bỏ watchdog hoàn toàn**: xóa Thread 2, supervisor LLM, recap advisory,
  `MINI_WATCHDOG_*`, `MINI_ACT_TIMEOUT_S`.
- **Mọi tool call phải có timeout**: mỗi lần dispatch (`codeact`, native tool,
  MCP, subagent, trong đó có `mini.sh` / `mini.http` của CodeAct) đều chạy
  dưới một deadline tường (wall-clock) rõ ràng. Hết hạn → hủy có cấu trúc và
  trả lỗi `timed_out=true` cho model, không kết thúc cả turn.
- Timeout là **tỉ lệ theo loại công việc**, không phải một ngưỡng act duy nhất:
  bash lâu cần ngân khác file read; OCR/video/network cần ngân dài hơn.

## 3. Thiết kế

### 3.1 Module cốt lõi `src/core/tool_timeout.zig`

- `Deadline`: mốc `std.time.milliTimestamp` + `remainingMs()`, `expired()`.
- `CancelToken` (atomic bool): các vòng poll/read chờ kiểm tra token.
- `resolveTimeoutMs(tool, input_json, cfg)` — thứ tự ưu tiên:
  1. `timeout_ms` / `timeout_s` / `timeout_secs` trong input JSON của tool
     (clamp `[1000, MAX]`, `0`/âm = về mặc định theo loại).
  2. Per-tool config từ env `MINI_TOOL_TIMEOUT_<TOOL>_MS` và
     `MINI_TOOL_TIMEOUT_DEFAULT_MS`.
  3. Mặc định theo loại: inline nhanh, bash, http, mcp, subagent, codeact.
- `classifyTool(name)`: `bash | codeact | http_request | mcp | subagent |
  batch_subagent | inline`. Tên MCP động (ngoài danh sách built-in) → `mcp`.
- Registry gọi `withTimeout` bao quanh handler: khi deadline nổ mà handler
  vẫn chạy, gọi cancel hook theo loại (bash: TERM→grace→KILL process group;
  MCP stdio: TERM child + đóng vòng đọc; MCP HTTP/CodeAct http: rút ngân
  `timeout_s` của http_request; QuickJS: `requestInterrupt()`), rồi trả
  `ToolExecOutcome{ is_error=true }` với output chứa
  `Error: tool '<name>' timed out after <X>ms`.

### 3.2 Áp dụng theo đường chạy

| Đường | Cơ chế |
|---|---|
| Native tools (`executeToolDetailed`) | Registry bao deadline + cancel hook |
| `bash` | Vòng poll sẵn có nhận deadline; hết hạn: SIGTERM process group, chờ grace, SIGKILL |
| `http_request` (native + `mini.http`) | `timeout_s = remaining budget` (đã có ở http_request lib) |
| CodeAct (`codeact` → QuickJS) | Engine interrupt handler kiểm tra deadline + token; `mini.sh`/`mini.http` dùng cùng ngân còn lại |
| MCP stdio | `callTool` nhận deadline, vòng đọc poll theo lát; hết hạn TERM child (không giết server dùng chung vội — xem §4) |
| MCP HTTP | ngân HTTP như trên |
| `invoke_subagent` / batch | Ngân subagent; hết hạn abort process group con |

### 3.3 Xóa watchdog

- Xóa `src/core/watchdog.zig`, `src/core/prompts/watchdog.zig`, Thread 2
  trong `loop.zig` (`initWatchdog/deinitWatchdog`, các handler).
- `core/act_queue.zig`: giữ trạng thái act cần cho UI/journal; gỡ trường
  timeout/stream-timeout/recap và các hàm `setTimedOut/isTimedOut/...`.
- `turn.zig`: gỡ vòng "consult supervisor LLM khi timeout";
  `parsing.parseTimeoutDecision` bị xóa.
- Config: gỡ `watchdog_interval_ms`, `watchdog_enabled`,
  `act_timeout_secs` khỏi `types.zig/resolvers.zig/dotenv.zig`; thêm
  `tool_timeout_default_ms` đọc từ `MINI_TOOL_TIMEOUT_DEFAULT_MS`.
- `main.zig`: bỏ import/re-export watchdog + dòng help tương ứng.
- Giữ nguyên các guard độc lập: stream deadline của backend
  (`step.zig`), QuickJS `max_cpu_burst_ms` tự thân, SIGINT/SIGTERM của người
  dùng (`signals.zig`), policy hooks.

## 4. Đánh đổi & giới hạn (nói thẳng)

- **Handler không hợp tác** (loop thuần trong Zig không poll token, hoặc C
  blocking call): deadline chỉ phát tín hiệu; nếu handler không quay lại
  kiểm tra, timeout không cưỡng chế được trừ khi giết cả tiến trình.
  PR này không giết tiến trình mini — chỉ hủy tiến trình con do tool sinh ra
  (bash/MCP stdio/subagent). Các tool CPU nội bộ được khuyến khích poll
  `CancelToken`; QuickJS đã làm qua interrupt handler.
- **MCP stdio dùng chung**: hết hạn một call sẽ TERM server con để vòng đọc
  thoát ra; call sau có thể phải respawn. Đánh đổi này được ghi rõ trong
  output lỗi thay vì im lặng.
- **Không còn gia hạn thông minh**: tool lâu lành tính sẽ timeout nếu ngân
  quá nhỏ. Giảm thiểu bằng ngân mặc định theo loại + override per-call
  (`timeout_ms` trong JSON) + env per-tool. Model thấy lỗi rõ ràng và có thể
  gọi lại với `timeout_ms` lớn hơn.
- Bỏ supervisor LLM làm mất "hỏi LLM thứ hai trước khi giết" — đổi lại
  hành vi xác định, hết một round-trip LLM mỗi lần nghi treo.

## 5. Kiểm thử

- Unit: resolve thứ tự ưu tiên + clamp; classify; deadline expiry.
- Tích hợp (testcase riêng, không sửa test cũ liên quan watchdog):
  bash `sleep` vượt ngân ngắn → trả `timed_out` nhanh, không treo;
  bash trong ngân → kết quả bình thường; http tới server chậm → timeout.
- Chạy targeted: `zig build test-unit-only -Dunit-filter=...` theo AGENTS.md
  (tránh full suite treo ở benchmark).


## 6. Model-estimated timeout (luôn luôn)

Mọi tool schema quảng bá `timeout_ms` (tiêm tự động ở registry cho cả built-in
lẫn MCP động; bash/codeact khai báo sẵn). System prompt yêu cầu model **tự
ước lượng thời gian cần thiết và luôn luôn đặt `timeout_ms` cho mọi call**.
Thứ tự phân giải giữ nguyên: estimate của model (JSON) → env `MINI_TOOL_TIMEOUT_*`
→ mặc định theo loại — nhưng estimate giờ là đường chính, fallback chỉ còn
cho đường gọi nội bộ/không phải LLM (hooks, subagent nội bộ). Estimate được
clamp `[1000, 3600000]` ms. Trong CodeAct, `mini.sh` / `mini.http` /
`mini.callTool` nhận `timeout_ms` riêng từng thao tác trong ngân `codeact`
bao ngoài (đã clamp theo thời gian còn lại).
