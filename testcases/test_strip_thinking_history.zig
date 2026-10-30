//! testcases/test_strip_thinking_history.zig
//! Verification of reasoning/thinking tokens stripping from multi-turn context history (Issue #5).

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const history_mod = mini.history_mod;
const config_mod = mini.config_mod;
const protocols = mini.backends.protocols;
const provider = mini.backends.provider_mod;

// PSEUDOCODE:
// 1. Test: drop_thinking default is true in History.init
// 2. Test: addAssistantResponse drops .thinking blocks and strips inline tags
// 3. Test: addAssistantResponse strips Chinese thinking tags
// 4. Test: addAssistantResponse preserves thinking when drop_thinking = false
// 5. Test: multi-turn request wire body does not echo reasoning_content when thinking is dropped
// 6. Test: config resolution parses MINI_DROP_THINKING_IN_HISTORY properly

test "history drop_thinking defaults to true" {
    const alloc = std.testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    try std.testing.expect(h.drop_thinking == true);
}

test "history addAssistantResponse strips thinking block and inline thought tags" {
    const alloc = std.testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    try h.addUser("Write a greeting");

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    // 1. Thinking content block
    try resp.content.append(alloc, .{
        .thinking = .{
            .thinking = try alloc.dupe(u8, "Internal hidden reasoning chain..."),
            .signature = try alloc.dupe(u8, "sig_valid_123"),
        },
    });

    // 2. Text block with both <think> and <thought> tags
    try resp.content.append(alloc, .{
        .text = try alloc.dupe(u8, "<think>Let me see how to greet.</think><thought>Polite tone.</thought>```js\nmini.echo('Hello World');\n```"),
    });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);
    try std.testing.expectEqual(@as(usize, 2), h.len());

    const msgs = h.messages();
    const assistant_msg = msgs[1];
    try std.testing.expectEqual(proto.Role.assistant, assistant_msg.role);

    // Verify thinking block was stripped
    for (assistant_msg.content) |block| {
        try std.testing.expect(block != .thinking);
    }

    // Verify text block was cleaned
    try std.testing.expectEqual(@as(usize, 1), assistant_msg.content.len);
    try std.testing.expectEqualStrings("```js\nmini.echo('Hello World');\n```", assistant_msg.content[0].text);
}

test "history addAssistantResponse strips Chinese thinking tags" {
    const alloc = std.testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    try resp.content.append(alloc, .{
        .text = try alloc.dupe(u8, "<思考>这里需要调用bash命令</思考><推理>分析依赖</推理>echo done"),
    });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);

    const msgs = h.messages();
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqualStrings("echo done", msgs[0].content[0].text);
}

test "history addAssistantResponse preserves thinking when drop_thinking is false" {
    const alloc = std.testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();
    h.drop_thinking = false;

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    try resp.content.append(alloc, .{
        .thinking = .{
            .thinking = try alloc.dupe(u8, "Raw thinking block"),
            .signature = try alloc.dupe(u8, "sig456"),
        },
    });
    try resp.content.append(alloc, .{
        .text = try alloc.dupe(u8, "<think>raw tag</think>actual text"),
    });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);

    const msgs = h.messages();
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqual(@as(usize, 2), msgs[0].content.len);
    try std.testing.expect(msgs[0].content[0] == .thinking);
    try std.testing.expect(msgs[0].content[1] == .text);
    try std.testing.expectEqualStrings("Raw thinking block", msgs[0].content[0].thinking.thinking);
    try std.testing.expectEqualStrings("<think>raw tag</think>actual text", msgs[0].content[1].text);
}

test "multi-turn wire request omits reasoning_content when history drops thinking" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("generic");

    var h = history_mod.History.init(alloc);
    defer h.deinit();

    // Turn 1: User prompt
    try h.addUser("Run test command");

    // Turn 1: Assistant emits thinking + tool_use
    var resp1 = proto.Response.init(alloc);
    defer resp1.deinit();
    try resp1.content.append(alloc, .{
        .thinking = .{
            .thinking = try alloc.dupe(u8, "Secret strategy for shell execution"),
            .signature = try alloc.dupe(u8, "sig789"),
        },
    });
    try resp1.content.append(alloc, .{
        .text = try alloc.dupe(u8, "<thought>Deciding tool</thought>"),
    });
    try resp1.content.append(alloc, .{
        .tool_use = .{
            .id = try alloc.dupe(u8, "call_abc123"),
            .name = try alloc.dupe(u8, "mini_bash"),
            .input_json = try alloc.dupe(u8, "{\"command\":\"ls\"}"),
        },
    });
    _ = try h.addAssistantResponse(&resp1);

    // Turn 2: User / Tool result
    try h.addUser("Command completed with exit code 0");

    // Build Chat Completions request body for Turn 2
    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_bash",
        .description = "Execute shell command",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
    }};

    const body = try protocols.chat_completions.buildRequestBody(
        alloc,
        prof,
        "gpt-4o-mini",
        4096,
        false,
        false,
        null,
        null,
        false,
        "You are mini",
        h.messages(),
        &tools,
    );
    defer alloc.free(body);

    // Verify reasoning content is NOT present on the wire
    try std.testing.expect(std.mem.indexOf(u8, body, "Secret strategy") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Deciding tool") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "reasoning_content") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "<thought>") == null);

    // Verify legitimate tool call and user prompt ARE on the wire
    try std.testing.expect(std.mem.indexOf(u8, body, "call_abc123") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "mini_bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Run test command") != null);
}

test "config MINI_DROP_THINKING_IN_HISTORY env resolution" {
    // 1. Default (no env var)
    {
        var env_map = std.process.Environ.Map.init(std.testing.allocator);
        defer env_map.deinit();

        const settings = config_mod.resolvers.resolveReasoningAndMediaSettings(&env_map, "generic");
        try std.testing.expect(settings.drop_thinking_in_history == true);
    }

    // 2. Disabled via MINI_DROP_THINKING_IN_HISTORY=0
    {
        var env_map = std.process.Environ.Map.init(std.testing.allocator);
        defer env_map.deinit();
        try env_map.put("MINI_DROP_THINKING_IN_HISTORY", "0");

        const settings = config_mod.resolvers.resolveReasoningAndMediaSettings(&env_map, "generic");
        try std.testing.expect(settings.drop_thinking_in_history == false);
    }

    // 3. Disabled via MINI_DROP_THINKING_IN_HISTORY=false
    {
        var env_map = std.process.Environ.Map.init(std.testing.allocator);
        defer env_map.deinit();
        try env_map.put("MINI_DROP_THINKING_IN_HISTORY", "false");

        const settings = config_mod.resolvers.resolveReasoningAndMediaSettings(&env_map, "generic");
        try std.testing.expect(settings.drop_thinking_in_history == false);
    }

    // 4. Enabled via MINI_DROP_THINKING_IN_HISTORY=1
    {
        var env_map = std.process.Environ.Map.init(std.testing.allocator);
        defer env_map.deinit();
        try env_map.put("MINI_DROP_THINKING_IN_HISTORY", "1");

        const settings = config_mod.resolvers.resolveReasoningAndMediaSettings(&env_map, "generic");
        try std.testing.expect(settings.drop_thinking_in_history == true);
    }
}

test "multi-turn wire request preserves and echoes reasoning_content for DeepSeek (echo_required mode)" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("deepseek");

    var h = history_mod.History.init(alloc);
    defer h.deinit();
    // Simulate AgentLoop initialization with DeepSeek provider
    h.echo_reasoning = (prof.echo_policy == .echo_required);

    // Turn 1: User prompt
    try h.addUser("Solve math puzzle");

    // Turn 1: Assistant emits thinking block + thought tags in text + tool_use
    var resp1 = proto.Response.init(alloc);
    defer resp1.deinit();
    try resp1.content.append(alloc, .{
        .thinking = .{
            .thinking = try alloc.dupe(u8, "Step 1: prime factorization. Step 2: verify modulo."),
            .signature = try alloc.dupe(u8, "ds_sig_123"),
        },
    });
    try resp1.content.append(alloc, .{
        .text = try alloc.dupe(u8, "<think>Let me calculate</think>Here is the tool invocation:"),
    });
    try resp1.content.append(alloc, .{
        .tool_use = .{
            .id = try alloc.dupe(u8, "call_calc_999"),
            .name = try alloc.dupe(u8, "mini_bash"),
            .input_json = try alloc.dupe(u8, "{\"command\":\"python3 -c 'print(42)'\"}"),
        },
    });
    _ = try h.addAssistantResponse(&resp1);

    // Verify assistant message in history:
    // 1. Inline <think> tag was stripped from text block
    const msgs = h.messages();
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    for (msgs[1].content) |b| {
        if (b == .text) {
            try std.testing.expect(std.mem.indexOf(u8, b.text, "<think>") == null);
            try std.testing.expectEqualStrings("Here is the tool invocation:", b.text);
        }
    }

    // 2. Thinking block WAS retained because echo_reasoning is true
    var has_thinking = false;
    for (msgs[1].content) |b| {
        if (b == .thinking) has_thinking = true;
    }
    try std.testing.expect(has_thinking);

    // Turn 2: User / Tool result
    try h.addUser("Output: 42");

    // Build Chat Completions request body for Turn 2
    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_bash",
        .description = "Execute shell command",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
    }};

    const body = try protocols.chat_completions.buildRequestBody(
        alloc,
        prof,
        "deepseek-reasoner",
        4096,
        false,
        false,
        null,
        null,
        false,
        "You are DeepSeek",
        h.messages(),
        &tools,
    );
    defer alloc.free(body);

    // Verify DeepSeek wire payload MUST echo reasoning_content:
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_content\":\"Step 1: prime factorization. Step 2: verify modulo.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"Here is the tool invocation:\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "call_calc_999") != null);
    // Verify inline <think> tags were NOT leaked into content
    try std.testing.expect(std.mem.indexOf(u8, body, "<think>") == null);
}

