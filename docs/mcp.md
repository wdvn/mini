# Model Context Protocol (MCP) Manual

## 1. Overview

`mini-agent` integrates as a **Model Context Protocol (MCP) Client**, connecting to external tool providers via JSON-RPC 2.0. Two transports are supported, both natively in-process:

- **stdio** — spawns the server as a child process and exchanges newline-delimited JSON-RPC over its stdin/stdout.
- **Streamable HTTP** — POSTs JSON-RPC to a remote endpoint, handling `text/event-stream` (SSE) responses and `Mcp-Session-Id` session tracking. No ambient bridge process is involved: the wire logic lives in `src/tooling/mcp_http.js`, compiled to QuickJS bytecode by `qjsc` at build time, and performs HTTP through the TLS-capable client in `src/lib/http_request.zig`.

This integration allows the agent to consume rich ecosystems of specialized external servers (such as database query engines, browser automation, image/video generation, cloud APIs, and filesystem servers) without coupling them into `mini-agent`'s core protocol or binary.

```
┌────────────────────────────────────────────────────────┐
│ mini-agent (Core)                                      │
│  - Tool Registry & Dispatcher (src/tooling/registry.zig│
│  - Policy Allowlist & Blocklist Guard                  │
└───────────────────────────┬────────────────────────────┘
                            │
        ┌───────────────────┴───────────────────┐
        │ stdio (child process)                 │ Streamable HTTP (POST /mcp)
        ▼                                       ▼
┌───────────────────────┐           ┌───────────────────────────┐
│ MCP Server: filesystem│           │ Remote MCP server         │
│ (@modelcontextprotocol│           │ (mem0 / Ocypode / cloud)  │
│  /server-filesystem)  │           │                           │
└───────────────────────┘           └───────────────────────────┘
```

---

## 2. Configuration (`mcp.json`)

MCP servers are configured via a JSON file. By default, `mini-agent` reads:
```
~/.mini/mcp.json
```
You can point to an alternate configuration file using the `MINI_MCP_CONFIG` environment variable or the `--mcp-config <path>` CLI flag.

### 2.1. `mcp.json` Schema

```json
{
  "servers": {
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "/home/user/projects"],
      "env": {
        "DEBUG": "false"
      }
    },
    "database": {
      "command": "python3",
      "args": ["-m", "mcp_server_sqlite", "--db-path", "/home/user/app.db"],
      "env": {
        "SQLITE_TIMEOUT": "5000"
      }
    },
    "github": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-github"],
      "env": {
        "GITHUB_PERSONAL_ACCESS_TOKEN": "$GITHUB_TOKEN"
      }
    },
    "ocypode": {
      "type": "http",
      "url": "https://me.thewdvn.cc/mcp",
      "headers": {
        "Authorization": "Bearer $MCP_LIVE_TOKEN",
        "X-MCP-API-Key": "$MCP_LIVE_TOKEN"
      },
      "timeout_ms": 120000
    }
  }
}
```

### 2.2. Configuration Fields
- **`command`** (`string`, required for stdio): Executable to launch (e.g. `npx`, `python3`, `docker`).
- **`args`** (`array of strings`, optional): Command-line arguments passed to the server process.
- **`env`** (`object`, optional, stdio only): Environment variables injected into the server process. For HTTP servers `env` is a legacy alias for `headers`.
- **`type`** (`string`, optional): `"stdio"` (default when `command` is present) or `"http"`.
- **`url`** (`string`, required for HTTP): Endpoint receiving JSON-RPC `POST`s (e.g. `https://me.thewdvn.cc/mcp`).
- **`headers`** (`object`, optional, HTTP only): Extra request headers, typically `Authorization: Bearer <token>`. Keys and values are passed through verbatim.
- **`timeout_ms`** (`number`, optional, HTTP only, default `30000`): Per-request timeout. Raise it for servers that answer slowly (memory extraction, long-running agents).

A server entry is treated as HTTP when `"type"` is `"http"` or when `url` is set without `command`; otherwise it is spawned over stdio. Both `"servers"` and standard `"mcpServers"` top-level JSON keys are accepted.

---

## 3. Tool Discovery & Namespace Prefixing

- **Streamable HTTP servers** connect on startup, perform the `initialize` handshake, and query `tools/list`.
- **Lazy stdio servers** (default when `MINI_DEFERRED_TOOLS=1`): stdio servers are registered lazily without spawning processes at startup and connect on demand via `tool_search` (`ensureServersForSearch`) or direct `<server>__<tool>` invocation. Set `MINI_MCP_EAGER=1` (or `MINI_DEFERRED_TOOLS=0`) to spawn stdio servers eagerly on startup.

Discovered tools are dynamically registered in the tool registry with a namespaced prefix:
```
<server_name>__<tool_name>
```
*Examples*:
- Server `filesystem` providing `read_file` $\to$ `filesystem__read_file`
- Server `database` providing `query` $\to$ `database__query`
- Server `github` providing `create_issue` $\to$ `github__create_issue`

---

## 4. Security & Policy Enforcement

External MCP tools are first-class participants in `mini-agent`'s security model:

- **Policy Filtering**: All MCP tools respect `MINI_TOOL_ALLOWLIST` and `MINI_TOOL_BLOCKLIST`.
  ```bash
  # Allow only specific MCP tools alongside native shell
  MINI_TOOL_ALLOWLIST=bash,filesystem__read_file,database__query mini-agent
  ```
- **Disabling MCP**: To run `mini-agent` in completely isolated mode without spawning external server processes, pass the `--no-mcp` CLI flag:
  ```bash
  mini-agent --no-mcp -e "Audit the local files"
  ```

---

## 5. Transport Behaviour Notes

- **Session tracking**: Streamable HTTP servers may return an `Mcp-Session-Id` header on `initialize`. It is stored per-URL and echoed on subsequent requests automatically.
- **SSE responses**: Both `application/json` and `text/event-stream` reply bodies are accepted; the last `data:` frame carrying a JSON-RPC object wins.
- **Status handling**: `200`, `202`, and `204` are treated as success. `202`/`204` (and any body without an RPC payload) mean "accepted, no result" — used for notifications and deferred responses. `401`/`403` surface as an explicit auth error; other statuses raise `MCP HTTP error (HTTP <code>)` with the body prefix.
- **Timeouts**: Standard `std.http` polling; `timeout_ms` bounds the whole request/response cycle.
- **Multimodal image results**: MCP `tools/call` responses containing `type: "image"` content blocks (`image/png`, `image/jpeg`, `image/webp`, `image/gif`) are passed through natively as multimodal content, governed by `MINI_IMAGE_INPUT_ENABLED`, `MINI_IMAGE_INPUT_MAX_PER_TURN`, and `MINI_IMAGE_INPUT_MAX_BYTES`.
- **No bridge processes**: Because HTTP is handled in-process, no `python3 bridge.py` shim (or equivalent proxy script) is needed between `mini-agent` and a Streamable HTTP server — point `url` at the endpoint directly.

---

## 6. Lifecycle Hooks & Observability

MCP communication dispatches events to configured lifecycle hooks (`MINI_HOOK_COMMAND`):

- **`OnRequest`**: Emitted before a `tools/call` JSON-RPC request is sent to an MCP server.
- **`OnNotification`**: Emitted when an MCP server sends an asynchronous notification.
- **`OnError`**: Emitted if an MCP server crashes, times out, or returns a protocol error.

Hook scripts receive:
- Environment variables: `MINI_MCP_SERVER`, `MINI_MCP_METHOD`, `MINI_ERROR_MESSAGE`.
- Complete event payload via `stdin` in JSON format.
