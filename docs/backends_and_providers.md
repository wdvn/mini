# AI Backends, Provider Profiles & Wire Protocols

## 1. Provider Abstraction Architecture

`mini-agent` communicates with upstream language models through a modular backend abstraction (`src/backends/`). This architecture isolates wire protocol differences, streaming event quirks, reasoning formats, and authentication schemes behind a unified client interface.

```
                         ┌──────────────────────────────┐
                         │      Agent Core Loop         │
                         │   (`src/core/agent/`)        │
                         └──────────────┬───────────────┘
                                        │ proto.Message[]
                                        ▼
                         ┌──────────────────────────────┐
                         │  Backend Wrapper & Adaptive  │
                         │  (`core/agent/backend.zig`,  │
                         │   `backends/adaptive.zig`)   │
                         └──────────────┬───────────────┘
                                        │
        ┌───────────────────┬───────────┴───────────┬───────────────────┐
        ▼                   ▼                       ▼                   ▼
┌────────────────┐  ┌────────────────┐      ┌────────────────┐  ┌────────────────┐
│ chat_completions│  │   responses    │      │    messages    │  │   decisions    │
│ /chat/comp...  │  │  /responses    │      │   /messages    │  │ /alpha/decis.. │
├────────────────┤  ├────────────────┤      ├────────────────┤  ├────────────────┤
│ image_url UI   │  │ input_image    │      │ base64 image   │  │ text-only      │
│ profiles/JS    │  │ capability cap │      │ ext thinking   │  │ routing/state  │
└────────────────┘  └────────────────┘      └────────────────┘  └────────────────┘
```

The agent automatically selects the active backend configuration at startup based on environment variables / `config.json`:
1. **Unified / OpenAI-Compatible (`AdaptiveClient`)**: Selected when `MINI_LLM_URL` or `OPENAI_COMPAT_URL` is set.
2. **Anthropic Claude (`AdaptiveClient`)**: Selected when `ANTHROPIC_API_KEY` is set (wire protocol `messages`).
3. **Local Ollama (`AdaptiveClient`)**: Fallback connecting to `OLLAMA_HOST` (default `http://localhost:11434`).

---

## 2. OpenAI-Compatible Backend

The OpenAI backend supports any API that adheres to OpenAI wire formats, including OpenAI official endpoints, OpenRouter, LM Studio, vLLM, DeepSeek, and Groq.

### 2.1. Dual-Protocol Auto-Negotiation

Modern reasoning models (such as o-series, GPT-5.x, or custom reasoning proxies) often require the newer **Responses API** when combining function calling with reasoning output, whereas standard models utilize the **Chat Completions API**.

When `MINI_PROTOCOL=auto` (default; legacy alias `OPENAI_PROTOCOL`):
1. **Model ID Probing**: Checks model prefixes to select the most probable endpoint.
2. **Dynamic Fallback**: If an initial request to `/chat/completions` fails with an HTTP 400 error indicating schema or protocol incompatibility, the client automatically falls back to `/responses` (and vice-versa).
3. **Session Protocol Cache**: Once a successful exchange occurs, the negotiated protocol is stored in process memory, eliminating probing latency for all subsequent turns in that session.

### 2.2. Provider Profiles (`src/backends/providers/mod.zig`)

Different inference providers implement slight variations of the OpenAI specification. `mini-agent` normalizes these behaviors using **Provider Profiles** (`MINI_PROVIDER`, legacy alias `OPENAI_COMPAT_PROVIDER`).

All built-in profiles live in one table (`providers/mod.zig`): each provider is a
`Def` row holding its key, its `ProviderProfile`, and the URL substrings used for
auto-detection. `Entry(def)` derives the `key` / `profile` / `matchesUrl` surface,
and `providers.all` fixes the detection priority. Adding a provider is one table
row; there is no per-provider file to copy.

| Profile | Target Provider | Characteristics & Normalization |
|---|---|---|
| `deepseek` | DeepSeek official | `chat_completions` only (never Responses API); `reasoning_field = reasoning_content`; `echo_policy = echo_required` (must echo `reasoning_content` in assistant history); `thinking_tags = none`; `reasoning_param = unsupported`; normalizes `"medium"`/`"minimal"` effort to `"low"` for DeepSeek V4 models in `src/backends/capabilities.zig`. |
| `qwen` | Qwen / DashScope | `chat_completions`; `reasoning_field = both`; `echo_policy = drop`; English + Chinese thinking tags (`<思考>`, `<推理>`); top-level `reasoning_effort`. |
| `minimax` | MiniMax | `chat_completions`; `reasoning_field = reasoning_content`; `echo_policy = drop`; English + Chinese thinking tags; `reasoning_param = unsupported`; `supports_stream_options = false`. |
| `glm` | GLM / ZhipuAI | `chat_completions`; `reasoning_field = reasoning_content`; `echo_policy = drop`; English + Chinese thinking tags; `reasoning_param = unsupported`; `supports_stream_options = false`. |
| `kimi` | Kimi / Moonshot | `chat_completions`; `reasoning_field = reasoning_content`; `echo_policy = drop`; English thinking tags; top-level `reasoning_effort`. |
| `xai` | xAI Grok | `responses` API default; `reasoning_field = reasoning`; `echo_policy = drop`; `thinking_tags = none`; nested `reasoning` object; `use_completion_tokens = true`. |
| `openai` | OpenAI official | `auto` protocol; `reasoning_field = reasoning`; `echo_policy = drop`; `thinking_tags = none`; top-level `reasoning_effort`; `use_completion_tokens = true`. |
| `vllm` | Self-hosted vLLM | `chat_completions`; `reasoning_field = both`; `echo_policy = drop`; English thinking tags; top-level `reasoning_effort`. |
| `agnes` | Agnes AI | `chat_completions`; `reasoning_field = reasoning_content`; `echo_policy = drop`; English thinking tags; top-level `reasoning_effort`. |
| `openrouter` | OpenRouter (`openrouter.ai`) | `auto` protocol; `reasoning_field = both`; `echo_policy = drop`; English thinking tags; nested `reasoning` object. |
| `generic` | Generic OpenAI-compat / LM Studio | `auto` protocol; `reasoning_field = both`; `echo_policy = drop`; English thinking tags; top-level `reasoning_effort`. |

### 2.3. JavaScript Provider Adapters

For providers requiring custom transformations that cannot be captured in static profiles, `mini-agent` supports dynamic ES5 JavaScript provider adapters (`src/backends/js_provider.zig`):
- Set `MINI_PROVIDER_JS` or `OPENAI_COMPAT_PROVIDER_JS=/path/to/adapter.js` (or inspect `providers/<name>.js`).
- Supported hooks: `extractReasoning(chunk)`, `extractContent(chunk)`, `transformRequest(req)`, and `select(model, url, profile_json)`. (Built-in image/video generation hooks were removed in favor of MCP tools.)

### 2.4. Wire Protocols & Multimodal Image Input (`src/backends/protocols/`)

- **`chat_completions.zig` (`POST /chat/completions`)**: Standard OpenAI Chat Completions; serializes `ImageBlock` parts as `{"type":"image_url","image_url":{"url":"data:<mime>;base64,..."}}` and emits multimodal tool results as `role: "tool"` text followed by a `role: "user"` message containing `image_url` parts.
- **`responses.zig` (`POST /responses`)**: OpenAI Responses API; nests `input_image` parts inside `message` items for user prompts and directly inside `function_call_output.output` arrays (`[input_text, input_image]`) for multimodal tool results, and normalizes `reasoning.effort` against model capabilities (`capabilities.normalizeEffortForModel`).
- **`messages.zig` (`POST /messages`)**: Anthropic Messages API with `image` base64 source blocks (including inside `tool_result.content` arrays).
- **`decisions.zig` (`POST /api/alpha/decisions`)**: OpenRouter Decision Models protocol (text-only `state.query`).

---

## 3. Anthropic Claude & Messages Protocol

When `ANTHROPIC_API_KEY` is configured or `MINI_PROTOCOL=messages`, `AdaptiveClient` routes through `src/backends/protocols/messages.zig` over HTTP Server-Sent Events (SSE).

### 3.1. Extended Thinking Support

When `MINI_THINKING_BUDGET` (`thinking_budget_tokens` in `config.json`, minimum `1024`) is configured:
- The client injects the `thinking` object with the specified token budget into the request.
- Automatically locks the request `temperature` to `1.0` (mandated by Anthropic when thinking is active).
- Processes `thinking_delta` stream events, routing them directly to the `TurnRenderer` thinking display in the terminal.

### 3.2. Prompt Caching

The Claude backend automatically injects `cache_control: { "type": "ephemeral" }` breakpoints into the system prompt and long history turns to take advantage of Anthropic's prompt caching, substantially reducing cost and latency on long turns.

---

## 4. Local Ollama Support

`AdaptiveClient` also supports completely offline execution against a local Ollama server:
- Connects to `OLLAMA_HOST` (default: `http://localhost:11434`).
- Translates `mini-agent` tools into OpenAI-compatible function calling format (`OLLAMA_MODEL`), with CodeAct JavaScript fallback for models without native tool calling.

---

## 5. Streaming Event Pipeline & Thinking Filter

All backends feed raw tokens into the unified `StreamEventParser` (`src/ui/chat_stream.zig`).

### 5.1. Thinking Tag Filter (`src/backends/thinking_filter.zig`)

Certain providers (such as DeepSeek R1, Qwen reasoning variants, or GLM) output chain-of-thought tokens directly into the text stream enclosed in XML-like tags. The thinking filter automatically strips and redirects these tags:
- Enclosing patterns: `<think>...</think>`, `<思考>...</思考>`, `<推理>...</推理>`, `<thought>...</thought>`.
- The enclosed content is routed to the thinking display rather than polluting the final output.
- Incomplete tags at stream chunk boundaries are buffered until the closing tag arrives.

### 5.2. Capability Cache & Dynamic Thinking Governor

At startup or upon switching models:
1. The agent queries the `/models` endpoint to probe model metadata (such as supported efforts and mandatory reasoning flags).
2. Caches supported reasoning efforts and token limits in memory (`src/backends/capabilities.zig`), normalizing unsupported levels such as `"medium"`/`"minimal"` on DeepSeek V4 models to `"low"`.
3. The **Dynamic Thinking Governor** (`MINI_DYNAMIC_THINKING=1`) modulates reasoning effort per act using both turn complexity and the preceding act's phase (`LastActKind`: `.exploratory`, `.mutation`, `.verification_passed`, `.failed`):
   - Verification passes and exploratory steps modulate downward (`"low"`).
   - Multi-act mutation chains or failed/recovery acts elevate effort (`"medium"` / `"high"`), capped globally by `MINI_REASONING_MAX_EFFORT`.
   - The agent can also self-adjust thinking via `mini.setThinking("low" | "high")`.
