# Agent Client Protocol (ACP) Server Specification

## 1. Overview

The **Agent Client Protocol (ACP)** is an open, JSON-RPC 2.0 standard over standard input and output (stdio) that allows integrated development environments (IDEs)—such as Zed AI and JetBrains—to control and interact with autonomous agents.

When invoked with `--acp`, `mini` (built as `zig-out/bin/mini`, commonly installed as `mini` or `mini-agent`) runs in ACP Server mode (`src/acp/server.zig`), transforming the binary into an external agent daemon driven by the IDE.

```bash
mini-agent --acp
```

---

## 2. Protocol Transport & Handshake

ACP uses newline-delimited JSON-RPC 2.0 messages over `stdin` and `stdout` (`readLineAlloc` reads one JSON object per line).

### 2.1. Initialization (`initialize`)

The IDE initiates communication by sending the `initialize` method:

#### Request
```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "initialize",
  "params": {
    "protocolVersion": 1,
    "clientInfo": {
      "name": "Zed",
      "version": "0.155.0"
    }
  }
}
```

#### Response
```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "protocolVersion": 1,
    "agentCapabilities": {
      "loadSession": true,
      "mcp": true
    },
    "agentInfo": {
      "name": "mini-agent",
      "version": "1.0.0"
    }
  }
}
```

The server also accepts `notifications/initialized` (or `initialized`) notifications as the client acknowledgement and `ping` requests (returning `{}`) for connection liveness checks.

---

## 3. Session Lifecycle Methods

### 3.1. `session/new`
Creates an isolated session (restoring from `~/.mini/sessions/<sessionId>.json` if that file already exists). Accepts optional `cwd` and client-provided `sessionId`.

#### Request
```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "session/new",
  "params": {
    "cwd": "/home/user/projects/web-app",
    "mcpServers": []
  }
}
```

#### Response
```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": {
    "sessionId": "sess_1729281234_1"
  }
}
```

### 3.2. `session/load`
Switches to and restores a previously saved session by `sessionId`.

#### Request
```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "method": "session/load",
  "params": {
    "sessionId": "sess_1729281234_1"
  }
}
```

#### Response
```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {}
}
```

### 3.3. `session/prompt`
Submits a user prompt to the agent (expanding any `@artifact:<name>` references) and initiates the multi-turn agentic loop.

#### Request
```json
{
  "jsonrpc": "2.0",
  "id": 4,
  "method": "session/prompt",
  "params": {
    "sessionId": "sess_1729281234_1",
    "prompt": "Fix the failing unit tests in test/auth_test.zig"
  }
}
```

While processing the prompt, the agent emits real-time asynchronous notifications back to the IDE:

#### Streaming Notifications (`session/update`)

1. **Thinking Stream** (`agent_thought_chunk`):
   ```json
   {
     "jsonrpc": "2.0",
     "method": "session/update",
     "params": {
       "sessionId": "sess_1729281234_1",
       "update": {
         "sessionUpdate": "agent_thought_chunk",
         "content": { "type": "text", "text": "Analyzing auth_test.zig failures..." }
       }
     }
   }
   ```

2. **Message Stream** (`agent_message_chunk`):
   ```json
   {
     "jsonrpc": "2.0",
     "method": "session/update",
     "params": {
       "sessionId": "sess_1729281234_1",
       "update": {
         "sessionUpdate": "agent_message_chunk",
         "content": { "type": "text", "text": "I identified the root cause in token validation." }
       }
     }
   }
   ```

3. **Tool Call Started** (`tool_call`):
   ```json
   {
     "jsonrpc": "2.0",
     "method": "session/update",
     "params": {
       "sessionId": "sess_1729281234_1",
       "update": {
         "sessionUpdate": "tool_call",
         "toolCallId": "call_1",
         "title": "bash",
         "status": "in_progress",
         "rawInput": { "command": "zig build test" }
       }
     }
   }
   ```

4. **Tool Call Finished** (`tool_call_update`):
   ```json
   {
     "jsonrpc": "2.0",
     "method": "session/update",
     "params": {
       "sessionId": "sess_1729281234_1",
       "update": {
         "sessionUpdate": "tool_call_update",
         "toolCallId": "call_1",
         "status": "completed",
         "output": "All tests passed."
       }
     }
   }
   ```

Once the turn completes, the final response returns `stopReason` (`end_turn`, `cancelled`, `rate_limited`, `provider_unavailable`, or `error`):
```json
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "stopReason": "end_turn"
  }
}
```

### 3.4. `session/cancel`
Sets the cancellation flag for the active prompt turn.

#### Request
```json
{
  "jsonrpc": "2.0",
  "id": 5,
  "method": "session/cancel",
  "params": {
    "sessionId": "sess_1729281234_1"
  }
}
```

### 3.5. `session/close`
Finalizes the session, saves context to disk, and clears in-memory history.

---

## 4. IDE Integration Guides

### 4.1. Zed AI Integration

Add `mini` as an external agent in your Zed configuration (`~/.config/zed/settings.json`):

```json
{
  "agent": {
    "external_agents": {
      "mini": {
        "command": "mini-agent",
        "args": ["--acp"],
        "env": {
          "MINI_LLM_URL": "https://api.openai.com/v1",
          "MINI_LLM_API_KEY": "$MINI_LLM_API_KEY",
          "MINI_MODEL": "gpt-4o"
        }
      }
    }
  }
}
```
(Legacy `OPENAI_COMPAT_URL` / `OPENAI_COMPAT_API_KEY` / `OPENAI_COMPAT_MODEL` aliases are also accepted.)

In Zed, open the Agent Panel and select `mini` from the agent dropdown.

### 4.2. JetBrains IDE Integration

Configure `mini-agent` in the JetBrains AI Assistant / ACP plugin settings:
1. Navigate to **Settings** $\to$ **Tools** $\to$ **Agent Client Protocol**.
2. Add a new agent with:
   - **Executable**: `/usr/local/bin/mini-agent`
   - **Arguments**: `--acp`
   - **Environment Variables**: Configure your backend API keys.
