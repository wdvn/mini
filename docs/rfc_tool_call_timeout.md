# RFC: Remove Watchdog — Per-Tool-Call Timeouts (`mini`)

> **Status**: Implemented (merged into `main`; see `src/core/tool_timeout.zig`).
> **Scope**: `wdvn/mini` repository.

## 1. Problem

The legacy watchdog (Thread 2) supervised the entire act: polling every 200 ms, enforcing an act-wide timeout (`MINI_ACT_TIMEOUT_S`, default 0 = disabled), sending `SIGTERM` followed by `SIGKILL` on expiry, and optionally consulting a supervisor LLM to extend or kill the act. Consequences:

- Healthy long-running tools (builds, tests, slow MCP calls) were killed because they exceeded the act budget even while making progress.
- Conversely, a hung tool stayed alive until the act timeout — and if another stream kept the act looking "alive", the watchdog never fired.
- The supervisor LLM added a non-deterministic round trip whenever a stall was suspected.

## 2. New Principles

- **Remove the watchdog completely**: delete Thread 2, the supervisor LLM, recap advisories, `MINI_WATCHDOG_*`, and `MINI_ACT_TIMEOUT_S`.
- **Every tool call has a timeout**: every dispatch (`codeact`, native tools, MCP, subagents, including `mini.sh` and `mini.http` inside CodeAct) runs under an explicit wall-clock deadline. On expiry, cancel structurally and return a `killed_by_budget` / `timed_out` tool error to the model without aborting the entire turn.
- **Per-kind default budgets**: fast inline tools need a much shorter budget than `bash` builds, HTTP requests, MCP calls, or subagents.

## 3. Design

### 3.1. Core Module `src/core/tool_timeout.zig`

- `Deadline`: tracks `end_ms` + `budget_ms`, exposing `remainingMs()`, `remainingSecs()`, and `expired()`.
- `CancelToken` (atomic `bool`): poll/read loops check the token cooperatively.
- `resolveTimeoutMs(tool_name, input_json)` — priority order (matching implementation):
  1. Operator env override by kind: `MINI_TOOL_TIMEOUT_<KIND>_MS` (bypasses the model-estimate floor).
  2. Operator env override by tool: `MINI_TOOL_TIMEOUT_<TOOL>_MS` (uppercased, `-` → `_`).
  3. Global operator env override: `MINI_TOOL_TIMEOUT_DEFAULT_MS`.
  4. Model-supplied per-call estimate from JSON (`timeout_ms`, else `timeout_s`/`timeout_secs`), clamped to `[1000, 3600000]` ms and raised to `minAcceptMs(kind) = max(1000, defaultMs(kind) / 2)`.
  5. Per-kind default (`inline_fast`: 30 s, `bash`: 600 s, `http`: 120 s, `mcp`: 300 s, `subagent`: 1,800 s, `codeact`: 600 s).
- `classifyTool(name)`: `inline_fast | bash | http | mcp | subagent | codeact`. Dynamic MCP tool names default to `.mcp`.
- The registry wraps dispatch with deadline tracking and cancel hooks:
  - `bash`: `SIGTERM` process group → grace → `SIGKILL`.
  - MCP stdio: `SIGTERM` child and unwind the read loop.
  - HTTP / CodeAct `mini.http`: clamp `timeout_s` to remaining deadline.
  - QuickJS: interrupt handler checks `tool_timeout.isCancelled()`.

### 3.2. Execution Paths

| Path | Mechanism |
|---|---|
| Native tools (`executeToolDetailed`) | Registry installs deadline + cancel hook |
| `bash` | Poll loop observes deadline; on expiry, `SIGTERM` process group, grace wait, `SIGKILL` |
| `http_request` (native + `mini.http`) | `timeout_s` clamped to remaining deadline |
| CodeAct (`codeact` → QuickJS) | Interrupt handler checks deadline + token; `mini.sh`/`mini.http` share remaining budget |
| MCP stdio | `callTool` observes deadline via polled reads; on expiry, terminates child server |
| MCP HTTP | HTTP deadline as above |
| `invoke_subagent` / `batch_invoke_subagents` | Subagent budget; aborts child process group on expiry |

### 3.3. Watchdog Removal

- Deleted `src/core/watchdog.zig`, `src/core/prompts/watchdog.zig`, and Thread 2 setup in `src/core/agent/loop.zig`.
- `src/core/act_queue.zig`: retained act state needed for UI/journal; removed timeout/recap supervisor fields.
- `src/core/agent/turn.zig`: removed supervisor LLM consultation loop and `parsing.parseTimeoutDecision`.
- Config: removed `watchdog_*` and `act_timeout_secs`; added `tool_timeout_default_ms` (`MINI_TOOL_TIMEOUT_DEFAULT_MS`).
- Independent guards retained: backend stream idle deadlines, QuickJS `max_cpu_burst_ms` (5 s), user `SIGINT`/`SIGTERM` handlers (`src/core/signals.zig`), and policy hooks.

## 4. Tradeoffs & Limitations

- **Non-cooperative handlers** (pure CPU loops without polling `CancelToken`, or blocking C calls): the deadline signals cancellation, but cannot forcibly terminate an in-process handler without killing `mini`. Child processes spawned by tools (`bash`, MCP stdio, subagents) are terminated via process groups.
- **Shared MCP stdio servers**: timing out one call terminates the child server to break out of the read loop; subsequent calls may respawn it.
- **No LLM-based grace extension**: a benign tool that exceeds its budget fails with a clear `killed_by_budget` error (preserving partial output) so the model can retry with a larger `timeout_ms`.

## 5. Verification

- Unit tests: resolution priority, clamping, `minAcceptMs` floor, `classifyTool`, and deadline expiry.
- Integration tests (`zig build test-tool-timeout`): `bash` exceeding a short budget returns timeout promptly without hanging; `bash` within budget succeeds; slow HTTP times out cleanly.
- Fast targeted check: `zig build test-unit-only -Dunit-filter=...`.

## 6. Model-Estimated `timeout_ms`

Every tool schema advertises `timeout_ms` (injected at compile time in `src/tooling/registry.zig` for built-in tools and advertised on dynamic MCP tools; `bash` and `codeact` declare it explicitly). The system prompt instructs the model to estimate and supply `timeout_ms` on tool calls. Values are clamped to `[1000, 3600000]` ms and floored at `defaultMs(kind) / 2` unless overridden by an explicit `MINI_TOOL_TIMEOUT_*` environment variable. Inside CodeAct, `mini.sh` and `mini.http` accept per-operation timeouts clamped to the enclosing `codeact` budget.
