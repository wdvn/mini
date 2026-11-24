// mcp_http.js — MCP Streamable-HTTP wire transport for mini-agent.
//
// Compiled to QuickJS bytecode by qjsc at build time and linked into the
// binary as a C array (qjsc_mcp_http). Loaded into a dedicated JSRuntime
// used only for MCP HTTP transports (kept separate from the CodeAct engine).
//
// Contract with the Zig host (mcp.zig):
//   Host exposes a global `mcpNative` object:
//     mcpNative.fetch(url, headersJson, body, timeoutMs) -> {status, body}
//        - headersJson: JSON object string {"Name":"Value",...}
//        - body: string (may be null for GET)
//        - returns JSON string '{"status":200,"body":"..."}'
//        - throws on transport errors (DNS/TLS/timeout)
//     mcpNative.log(msg) -> undefined (stderrPrint on host)
//
// Host entry points (invoked via JS_Eval from Zig, see mcp.zig):
//   __mcp.call(url, headersJson, id, method, paramsJson, timeoutMs) -> responseJson
//   __mcp.notify(url, headersJson, method, paramsJson, timeoutMs)   -> "ok"
//
// Session handling: Streamable HTTP servers may return an "Mcp-Session-Id"
// header on initialize. The host passes back all response headers as part of
// the body? No — keep it simple: the host embeds response headers into the
// returned body JSON as {"status":200,"body":"...","headers":{"Mcp-Session-Id":"..."}}.
// We track it per-URL and echo it on subsequent requests.

var _sessions = {}; // url -> Mcp-Session-Id

function _mergeHeaders(extra) {
  var h = {};
  if (extra) {
    var parts = JSON.parse(extra);
    for (var k in parts) h[k] = parts[k];
  }
  return h;
}

function _post(url, headersJson, body, timeoutMs) {
  var h = _mergeHeaders(headersJson);
  h["Content-Type"] = "application/json";
  h["Accept"] = "application/json, text/event-stream";
  var sid = _sessions[url];
  if (sid) h["Mcp-Session-Id"] = sid;

  var headersOut = {};
  for (var k in h) headersOut[k] = h[k];
  var headersJsonStr = JSON.stringify(headersOut);

  var raw = mcpNative.fetch(url, headersJsonStr, body, timeoutMs);
  var resp = JSON.parse(raw);

  // Track session id if present
  if (resp.headers && resp.headers["Mcp-Session-Id"]) {
    _sessions[url] = resp.headers["Mcp-Session-Id"];
  }
  return resp;
}

// Extract the JSON-RPC payload from an HTTP response body.
// Handles both plain application/json and SSE (text/event-stream) frames.
function _extractRpc(respBody) {
  if (!respBody) return null;
  var trimmed = respBody.replace(/^\uFEFF/, "").trim();
  if (trimmed.length === 0) return null;

  if (trimmed[0] === "{") {
    // Plain JSON — but may still be SSE-style multi-line; take first object.
    return trimmed;
  }
  // SSE: lines like "data: {...}". Take the last data line containing a JSON-RPC response.
  var lines = trimmed.split("\n");
  for (var i = lines.length - 1; i >= 0; i--) {
    var line = lines[i].trim();
    if (line.indexOf("data:") === 0) {
      var payload = line.slice(5).trim();
      if (payload.length > 0 && (payload[0] === "{" || payload[0] === "[")) {
        return payload;
      }
    }
  }
  return null;
}

function _doRpc(url, headersJson, id, method, paramsJson, timeoutMs) {
  var req;
  if (id === null || id === undefined) {
    req = { jsonrpc: "2.0", method: method };
  } else {
    req = { jsonrpc: "2.0", id: id, method: method };
  }
  if (paramsJson !== null && paramsJson !== undefined && paramsJson !== "") {
    req.params = JSON.parse(paramsJson);
  }
  var body = JSON.stringify(req);

  var resp = _post(url, headersJson, body, timeoutMs);

  if (resp.status === 401 || resp.status === 403) {
    throw new Error("MCP HTTP auth failed (HTTP " + resp.status + ")");
  }
  // 200/202/204 all carry no error semantics: 204 (No Content) is a common
  // notification/response ack from Streamable-HTTP servers (e.g. Cloudflare
  // Workers). Treat all three as success with empty payload.
  if (resp.status !== 200 && resp.status !== 202 && resp.status !== 204) {
    throw new Error("MCP HTTP error (HTTP " + resp.status + "): " + String(resp.body || "").slice(0, 200));
  }

  // 202 with empty body = notification accepted (or server defers response)
  if (resp.status === 202) return id === null || id === undefined ? "ok" : "";

  var rpc = _extractRpc(resp.body);
  if (rpc === null) {
    // Server accepted but returned no payload (deferred/streaming-only).
    return id === null || id === undefined ? "ok" : "";
  }
  return rpc;
}

// --- Host entry points ------------------------------------------------------

globalThis.__mcp = {
  // JSON-RPC call (request with id). Returns JSON-RPC response string (or "").
  call: function (url, headersJson, id, method, paramsJson, timeoutMs) {
    return _doRpc(url, headersJson, id, method, paramsJson, timeoutMs);
  },
  // JSON-RPC notification (no id, no response). Returns "ok".
  notify: function (url, headersJson, method, paramsJson, timeoutMs) {
    return _doRpc(url, headersJson, null, method, paramsJson, timeoutMs);
  },
  // Test helper / diagnostics.
  sessionId: function (url) {
    return _sessions[url] || null;
  },
};
