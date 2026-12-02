#!/usr/bin/env node
/**
 * mock_llm_server.js — Mock LLM server (OpenAI /v1/chat/completions SSE + /v1/responses)
 * Used for mini-agent E2E tests. Select response via query param ?case=<name>
 * or via body.messages (auto-detect). Run: node scripts/mock_llm_server.js [port]
 */
const http = require('http');
const PORT = parseInt(process.argv[2] || '8399', 10);

// ---- Mock case definitions ----
let rfc023Act52Attempts = 0;

const CASES = {
  // Act 52 regression: provider failure, then repeated thinking-only responses.
  rfc023_act52: {
    match: (b) => Array.isArray(b.messages) && b.messages.some(m => typeof m.content === 'string' && m.content.includes('RFC023-ACT52-REGRESSION')),
    sse: (reqBody) => ({
      id: 'mock-rfc023', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { role: 'assistant', reasoning_content: 'Reasoning without an answer or tool call.' }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Default case: returns simple text
  simple: {
    match: () => true,
    sse: (reqBody) => ({
      id: 'mock-1', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { role: 'assistant', content: 'Hello from mock LLM!' }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: requests calling bash tool
  tool_call: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      if (b.messages.some(m => m.role === 'tool')) return false; // already has tool result → handled by after_tool
      const lastUser = [...b.messages].reverse().find(m => m.role === 'user');
      return !!lastUser && typeof lastUser.content === 'string' && lastUser.content.toLowerCase().includes('bash');
    },
    sse: (reqBody) => ({
      id: 'mock-2', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: {
        role: 'assistant',
        tool_calls: [{ index: 0, id: 'call_1', type: 'function',
          function: { name: 'bash', arguments: JSON.stringify({ command: 'echo mock-tool-ok' }) } }],
      }, finish_reason: null }],
    }),
    finish: 'tool_calls',
  },
  // Case: thinking-only response (issue #25: nudge + cap retry; issue #24: usage in journal)
  thinking_only: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      return b.messages.some((m) =>
        m.role === 'user' && typeof m.content === 'string' &&
        (m.content.toLowerCase().includes('think-only') ||
         m.content.toLowerCase().includes('thinking only'))
      );
    },
    sse: (reqBody) => ({
      id: 'mock-thinking', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: {
        role: 'assistant',
        reasoning_content: 'Reasoning deeply but emitting no tool call or final answer.',
      }, finish_reason: null }],
    }),
    finish: 'stop',
  },

  // Case: requests calling generate_video tool
  video_call: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      if (b.messages.some(m => m.role === 'tool')) return false;
      const lastUser = [...b.messages].reverse().find(m => m.role === 'user');
      return !!lastUser && typeof lastUser.content === 'string' && lastUser.content.toLowerCase().includes('generate video');
    },
    sse: (reqBody) => ({
      id: 'mock-video-call', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: {
        role: 'assistant',
        tool_calls: [{ index: 0, id: 'call_video_1', type: 'function',
          function: { name: 'generate_video', arguments: JSON.stringify({ prompt: 'cyberpunk drone flight', seconds: '4' }) } }],
      }, finish_reason: null }],
    }),
    finish: 'tool_calls',
  },
  // Case: vision inspection (detected by presence of image blocks)
  vision: {
    match: (b) => {
      if (Array.isArray(b.messages)) {
        for (const m of b.messages) {
          if (Array.isArray(m.content)) {
            if (m.content.some(c => c.type === 'image_url' || c.type === 'input_image' || c.type === 'image')) return true;
          }
        }
      }
      if (Array.isArray(b.input)) {
        if (b.input.some(item => item.type === 'input_image')) return true;
      }
      return false;
    },
    sse: (reqBody) => ({
      id: 'mock-vision', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { role: 'assistant', content: '[Vision Verified] Image received' }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: multiple content chunks (tests streaming chunk merging)
  long_text: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      const lastUser = [...b.messages].reverse().find(m => m.role === 'user');
      return !!lastUser && typeof lastUser.content === 'string' && lastUser.content.toLowerCase().includes('long');
    },
    sse: (reqBody) => ({
      id: 'mock-3', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { content: 'A'.repeat(500) }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: after tool result, returns text (detected by role === tool)
  after_tool: {
    match: (b) => Array.isArray(b.messages) && b.messages.some(m => m.role === 'tool'),
    sse: (reqBody) => ({
      id: 'mock-4', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { content: 'Tool executed: ' + (reqBody.messages.filter(m => m.role === 'tool').map(m => String(m.content)).join('|').slice(0, 50)) }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: slow turn latency generation (Issue #27)
  slow_generation: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      const lastUser = [...b.messages].reverse().find(m => m.role === 'user');
      return !!lastUser && typeof lastUser.content === 'string' && lastUser.content.toLowerCase().includes('slow generation test');
    },
    delayMs: 1200,
    sse: (reqBody) => ({
      id: 'mock-slow', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { role: 'assistant', content: 'Slow generation completed successfully' }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: emits a structured plan in the parser-accepted wire format (Phase 1),
  // then a tool call so the plan reaches the executing phase.
  structured_plan: {
    match: (b) => {
      if (!Array.isArray(b.messages)) return false;
      if (b.messages.some(m => m.role === 'tool')) return false;
      const lastUser = [...b.messages].reverse().find(m => m.role === 'user');
      return !!lastUser && typeof lastUser.content === 'string' && lastUser.content.includes('STRUCTURED-PLAN-E2E');
    },
    sse: (reqBody) => ({
      id: 'mock-plan', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
      model: reqBody.model || 'mock-model',
      choices: [{ index: 0, delta: { role: 'assistant', content:
        'Here is the plan.\n```json\n' +
        JSON.stringify({
          task: 'Verify structured plan round-trip',
          phase: 'proposed',
          steps: [
            { id: 1, description: 'Echo a marker to prove the first step ran', dependencies: [], tool_hint: 'bash' },
            { id: 2, description: 'Confirm the marker', dependencies: [1], tool_hint: 'bash' },
          ],
        }) +
        '\n```\nExecuting step 1 now.',
        // Same turn also performs the step's tool, so the plan advances and
        // `PlanStore.save()` runs on the step transition (D4 path).
        tool_calls: [{ index: 0, id: 'call_plan_1', type: 'function',
          function: { name: 'bash', arguments: JSON.stringify({ command: 'echo plan-step-1-ok' }) } }],
      }, finish_reason: null }],
    }),
    finish: 'stop',
  },
  // Case: o3-mini capability effort echo (Issue #27)
  o3_mini: {
    match: (b) => b.model === 'o3-mini',
    sse: (reqBody) => {
      const effort = reqBody.reasoning_effort || (reqBody.reasoning && reqBody.reasoning.effort) || 'missing';
      return {
        id: 'mock-o3', object: 'chat.completion.chunk', created: Date.now() / 1000 | 0,
        model: reqBody.model || 'o3-mini',
        choices: [{ index: 0, delta: { role: 'assistant', content: 'o3-mini effort clipped to: ' + effort }, finish_reason: null }],
      };
    },
    finish: 'stop',
  },
};


function sseChunk(obj) { return 'data: ' + JSON.stringify(obj) + '\n\n'; }

const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', c => body += c);
  req.on('end', () => {
    let parsed = {};
    try { parsed = JSON.parse(body || '{}'); } catch {}
    const url = new URL(req.url, 'http://x');
    if (url.pathname === '/health') {
      res.writeHead(200, { 'Content-Type': 'text/plain' });
      res.end('OK\n');
      return;
    }
    if (url.pathname === '/v1/models' || url.pathname === '/models') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        object: 'list',
        data: [
          {
            id: 'mock-model',
            object: 'model',
            max_tokens: 4096,
            supported_efforts: ['low', 'medium', 'high'],
            reasoning: {
              mandatory: false,
              supported_efforts: ['low', 'medium', 'high'],
              max_tokens: 2048,
            },
          },
          {
            id: 'o3-mini',
            object: 'model',
            max_tokens: 8192,
            reasoning: {
              mandatory: true,
              supported_efforts: ['low', 'medium', 'high'],
            },
          },
        ],
      }));
      return;
    }
    if (url.pathname === '/v1/images/generations' || url.pathname === '/images/generations') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        created: Math.floor(Date.now() / 1000),
        data: [{ b64_json: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=' }],
      }));
      return;
    }
    if ((url.pathname === '/v1/videos' || url.pathname === '/videos') && req.method === 'POST') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'mock-video-99', video_id: 'mock-video-99', status: 'queued' }));
      return;
    }
    // AgnesAI compat polling endpoint: /agnesapi or /v1/agnesapi?video_id={id}&model_name={model}
    if (url.pathname === '/agnesapi' || url.pathname === '/v1/agnesapi') {
      const videoId = url.searchParams.get('video_id');
      if (videoId === 'mock-video-99') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          id: 'mock-video-99',
          status: 'completed',
          metadata: { url: 'http://127.0.0.1:' + PORT + '/v1/videos/mock-video-99/content' }
        }));
        return;
      }
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'video_id not found' }));
      return;
    }
    if (url.pathname.match(/\/videos\/mock-video-99$/)) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'mock-video-99', status: 'completed' }));
      return;
    }
    if (url.pathname.match(/\/videos\/mock-video-99\/content$/)) {
      res.writeHead(200, { 'Content-Type': 'video/mp4' });
      res.end(Buffer.from([
        0x00, 0x00, 0x00, 0x10,
        0x66, 0x74, 0x79, 0x70,
        0x69, 0x73, 0x6f, 0x6d,
        0x00, 0x00, 0x02, 0x00,
      ]));
      return;
    }
    const caseName = url.searchParams.get('case');
    let chosen = (caseName && CASES[caseName]) || null;
    if (!chosen) {
      for (const k of Object.keys(CASES)) {
        if (k !== 'simple' && CASES[k].match(parsed)) { chosen = CASES[k]; break; }
      }
    }
    if (!chosen) chosen = CASES.simple;
    // Debug logging
    console.error('[mock] ' + req.method + ' ' + req.url + ' case=' + (chosen && Object.keys(CASES).find(k => CASES[k] === chosen) || 'simple'));
    if (process.env.MOCK_DEBUG) {
      // Keep the agent's main request, not the async MemAct extraction call.
      const isExtraction = Array.isArray(parsed.messages) && parsed.messages.some(
        m => typeof m.content === 'string' && m.content.includes('MemAct memory extractor'));
      if (!isExtraction) require('fs').writeFileSync(process.env.MOCK_DEBUG_PATH || '/tmp/mock_last_request.json', body);
    }

    if (chosen === CASES.rfc023_act52) {
      rfc023Act52Attempts += 1;
      if (rfc023Act52Attempts === 1) {
        res.writeHead(500, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { message: 'RFC023 deterministic provider failure' } }));
        return;
      }
    }
    // Responses API (POST /v1/responses): emit the terminal `response.completed`
    // event carrying a usage object. Without this branch the mock could never
    // exercise RFC 002 G1 (usage parsed from the Responses protocol), so that
    // regression had no E2E coverage at all.
    if (url.pathname === '/v1/responses' || url.pathname === '/responses') {
      res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
      const rb = chosen.sse(parsed);
      const model = parsed.model || rb.model || 'mock-model';
      const text = 'Hello from mock responses API!';
      res.write(`event: response.output_text.delta\ndata: ${JSON.stringify({ type: 'response.output_text.delta', delta: text })}\n\n`);
      res.write(`event: response.completed\ndata: ${JSON.stringify({
        type: 'response.completed',
        response: {
          id: rb.id,
          status: 'completed',
          model,
          usage: {
            input_tokens: 112801,
            output_tokens: 412,
            total_tokens: 113213,
            input_tokens_details: { cached_tokens: 112384 },
            output_tokens_details: { reasoning_tokens: 128 },
          },
        },
      })}\n\n`);
      res.end();
      return;
    }

    const sendResponse = () => {
      res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
      if (parsed.stream === false) {
        // Non-streaming response
        res.end(JSON.stringify({
          id: 'mock-ns', object: 'chat.completion', created: Date.now() / 1000 | 0,
          model: parsed.model || 'mock-model',
          choices: [{ index: 0, message: { role: 'assistant', content: 'NONSTREAM-OK' }, finish_reason: chosen.finish }],
          usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
        }));
        return;
      }
      // SSE streaming: role chunk → content chunk → finish chunk → [DONE]
      const rb = chosen.sse(parsed);
      res.write(sseChunk(rb));
      const finishChunk = { id: rb.id, object: 'chat.completion.chunk', created: rb.created, model: rb.model,
        choices: [{ index: 0, delta: {}, finish_reason: chosen.finish }] };
      res.write(sseChunk(finishChunk));
      res.write(sseChunk({ id: rb.id, object: 'chat.completion.chunk', created: rb.created, model: rb.model,
        choices: [], usage: { prompt_tokens: 12, completion_tokens: 8, total_tokens: 20 } }));
      res.end('data: [DONE]\n\n');
    };

    if (chosen.delayMs) {
      setTimeout(sendResponse, chosen.delayMs);
    } else {
      sendResponse();
    }
  });
});
server.listen(PORT, '127.0.0.1', () => console.log('[mock] listening on 127.0.0.1:' + PORT));
