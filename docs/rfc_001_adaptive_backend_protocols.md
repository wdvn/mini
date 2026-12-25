# RFC 001: Adaptive Backend Protocols Architecture

- **Status**: Implemented (see `docs/backends_and_providers.md` for current reference)
- **Author**: Antigravity & Pair Developer
- **Date**: 2026-10-22
- **Topic**: Unification of AI Backends into a Modular Protocol-Driven Adaptive Architecture

---

## 1. Executive Summary & Motivation

Historically, `mini-agent` categorized AI communication by vendor brand:
- `src/backends/openai.zig` — OpenAI and OpenAI-compatible gateways
- `src/backends/claude.zig` — Anthropic Claude Messages API
- `src/backends/ollama.zig` — Ollama legacy `/api/chat`

With the evolution of upstream providers, modern LLM endpoints now conform to distinct **Wire Protocols** rather than vendor names:
- Ollama, DeepSeek, Qwen, vLLM, Groq, and OpenRouter all speak the OpenAI **Chat Completions** format.
- OpenAI o-series, GPT-5, and reasoning models introduce the **Responses API**.
- Anthropic Claude speaks the **Messages API** (`/v1/messages`).
- OpenRouter introduces dedicated **Decision Models API** (`/api/alpha/decisions`).

This RFC proposes:
1. Expanding `WireProtocol` in `src/backends/provider.zig` to include `messages`.
2. Adopting **Canonical Wire Names** with short aliases:
   - `chat_completions` (alias `complete`)
   - `responses` (alias `response`)
   - `messages` (alias `message`)
   - `decisions` (alias `decision`)
   - `auto` (auto-negotiation & cross-protocol fallback)
3. Decomposing the monolithic 2400-line `openai.zig` into independent, dedicated protocol adapters under `src/backends/protocols/`.
4. Establishing a unified **Adaptive Provider** client that drives all network dispatch, authentication header injection, protocol auto-negotiation, and idle watchdog monitoring.

---

## 2. Architecture & Directory Layout

```
src/backends/
├── provider.zig                  — WireProtocol, ProviderProfile, detectFromUrl, getProfile
├── adaptive.zig                  — Unified Adaptive Client (dispatch, auth, auto-negotiation, fallback)
├── protocols/
│   ├── mod.zig                   — Re-exports, shared StreamCtx and protocol interfaces
│   ├── chat_completions.zig      — Chat Completions API (POST /chat/completions)
│   ├── responses.zig             — Responses API (POST /responses)
│   ├── messages.zig              — Messages API (POST /messages)
│   └── decisions.zig             — Decisions API (POST /api/alpha/decisions)
├── providers/                    — Static provider profiles (openai, deepseek, qwen, minimax, etc.)
├── js_provider.zig               — JavaScript Provider Adapter shims
├── thinking_filter.zig           — Chinese thinking tag filters (<思考>, <推理>)
└── capabilities.zig              — Model context windows and token constraints
```

---

## 3. Wire Protocol Specifications

### 3.1. WireProtocol Enum & Parsing

In `src/backends/provider.zig`:

```zig
pub const WireProtocol = enum {
    chat_completions,
    responses,
    messages,
    decisions,
    auto,

    pub fn fromString(s: []const u8) WireProtocol {
        if (std.mem.eql(u8, s, "chat_completions") or std.mem.eql(u8, s, "chat") or
            std.mem.eql(u8, s, "completions") or std.mem.eql(u8, s, "complete")) return .chat_completions;
        if (std.mem.eql(u8, s, "responses") or std.mem.eql(u8, s, "response")) return .responses;
        if (std.mem.eql(u8, s, "messages") or std.mem.eql(u8, s, "message") or
            std.mem.eql(u8, s, "claude")) return .messages;
        if (std.mem.eql(u8, s, "decisions") or std.mem.eql(u8, s, "decision")) return .decisions;
        return .auto;
    }

    pub fn toCanonicalName(self: WireProtocol) []const u8 {
        return switch (self) {
            .chat_completions => "chat_completions",
            .responses => "responses",
            .messages => "messages",
            .decisions => "decisions",
            .auto => "auto",
        };
    }
};
```

### 3.2. Protocol Modules Breakdown

Each protocol module implements two core responsibilities:
1. **Request Serialization**: Serializing `proto.Request` (messages, system prompt, tools, thinking/reasoning parameters) into the wire JSON payload.
2. **Stream Event Parsing**: Parsing incoming chunks (SSE `data: ...` or raw lines) and incrementally updating normalized `proto.Response` content blocks (`.text`, `.thinking`, `.tool_use`).

| Protocol Module | Wire Path | Input Schema Format | Streaming Event Structure |
|---|---|---|---|
| `chat_completions.zig` | `/chat/completions` | `{"type":"function","function":{"name":...,"parameters":...}}` | `data: {"choices":[{"delta":{"content":...,"reasoning_content":...,"tool_calls":...}}]}` |
| `responses.zig` | `/responses` | `{"type":"function","name":...,"parameters":...}` | `event: response.text.delta`<br>`event: response.function_call_arguments.delta`<br>`event: response.done` |
| `messages.zig` | `/messages` | `{"name":...,"description":...,"input_schema":...}` | `event: content_block_delta` (`text_delta`, `thinking_delta`)<br>`event: message_delta`<br>`event: message_stop` |
| `decisions.zig` | `/api/alpha/decisions` | OpenRouter decisions schema | Decision model SSE streaming events |

---

## 4. Adaptive Client & Auto-Negotiation Lifecycle

The `AdaptiveClient` (`src/backends/adaptive.zig`) manages the overall execution lifecycle:

1. **Endpoint Normalization**:
   - Normalizes `base_url` using `getRootApiUrl(url)` (stripping `/chat/completions`, `/responses`, `/messages`, or `/decisions` if accidentally provided).
   - Dynamically appends the active protocol's endpoint path.

2. **Header & Authentication Handling**:
   - `chat_completions`, `responses`, `decisions`:
     `Authorization: Bearer <api_key>` (or custom `MINI_API_HEADER`).
   - `messages` (Anthropic):
     `x-api-key: <api_key>`, `anthropic-version: 2023-06-01`, `anthropic-beta: max-tokens-3-5-sonnet-20240715`.

3. **Auto-Negotiation & Adaptive Fallback Matrix**:
   - **Tier 1 (Probing)**: If `protocol == .auto`, inspect model name:
     - Model starts with `claude-` -> Try `messages`
     - Model contains `decision` or url contains `/decisions` -> Try `decisions`
     - Model starts with `o1`, `o3`, `gpt-5` -> Try `responses`
     - Default -> Try `chat_completions`
   - **Tier 2 (HTTP Error Fallback)**:
     - If `chat_completions` returns 400 with "responses required" -> Fallback to `responses`.
     - If `responses` returns 404 or 400 (not supported) -> Fallback to `chat_completions`.
     - If `messages` returns 404 on OpenAI-compatible proxy -> Fallback to `chat_completions`.
   - **Tier 3 (Session Protocol Cache)**:
     - Once a protocol attempt succeeds with HTTP 200, cache it for the remainder of the session.

---

## 5. Backward Compatibility & Migration Strategy

- **Environment Variables**:
  - `MINI_LLM_URL` takes precedence; falls back to `OPENAI_COMPAT_URL`, then `OLLAMA_HOST`.
  - `MINI_LLM_API_KEY` takes precedence; falls back to `OPENAI_COMPAT_API_KEY`, `ANTHROPIC_API_KEY`.
  - `MINI_MODEL` takes precedence; falls back to `OPENAI_COMPAT_MODEL`, `CLAUDE_MODEL`, `OLLAMA_MODEL`.
  - `MINI_PROTOCOL` accepts `chat_completions`, `responses`, `messages`, `decisions`, or short aliases `complete`, `response`, `message`, `decision`.
- **Existing Tests**:
  - All existing unit tests and mock LLM E2E tests remain functional through `openai.zig` delegating to or aliasing `adaptive.zig`.

---

## 6. Implementation Stages & Verification Gates

1. **Stage 1**: WireProtocol & Config Expansion:
   - Add `messages` to `WireProtocol` with `fromString` support for `chat_completions`, `responses`, `messages`, `decisions`, `complete`, `response`, `message`, `decision`.
   - Unit tests verifying bidirectional enum string parsing.
2. **Stage 2**: Extraction of Protocol Adapters:
   - Extract `src/backends/protocols/chat_completions.zig`.
   - Extract `src/backends/protocols/responses.zig`.
   - Extract `src/backends/protocols/decisions.zig`.
   - Implement `src/backends/protocols/messages.zig`.
3. **Stage 3**: Adaptive Client Integration:
   - Wire `AdaptiveClient` to dynamically dispatch across protocol adapters.
   - Implement auto-negotiation and header resolution.
4. **Stage 4**: Full Test Suite Verification:
   - Run `zig build test-unit` and `zig build test --summary all`.
