//! testcases/test_protocol_responses.zig
//! Tests for responses wire protocol adapter: request building and SSE event parsing.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const provider = mini.backends.provider_mod;
const protocols = mini.backends.protocols;

test "responses endpoint path is /responses" {
    try std.testing.expectEqualStrings("/responses", protocols.responses.endpoint_path);
}

test "responses buildRequestBody formats OpenAI Responses API input and tool schema" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("openai");

    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_search",
        .description = "Search codebase",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}}}",
    }};

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{.{ .text = "search for main" }},
    }};

    const body = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "gpt-5.6-terra",
        4096,
        false, // disable_reasoning_effort
        "high", // reasoning_effort
        null,  // reasoning_max_tokens
        "Instructions",
        &msgs,
        &tools,
    );
    defer alloc.free(body);

    // Verify Responses API JSON format
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-5.6-terra\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_output_tokens\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"effort\":\"high\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"instructions\":\"Instructions\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"type\":\"function\",\"name\":\"mini_search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input\":[{\"role\":\"user\",\"content\":\"search for main\"}]") != null);
}

test "responses processLine handles event and data lines" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "event: response.text.delta");
    try protocols.responses.processLine(&ctx, "data: {\"delta\":\"Hello responses!\"}");

    try std.testing.expectEqual(false, ctx.terminal_event_received);

    try protocols.responses.processLine(&ctx, "event: response.done");
    try protocols.responses.processLine(&ctx, "data: {\"response\":{\"status\":\"completed\"}}");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(protocols.TerminalEventKind.response_completion, ctx.terminal_event_kind);
}

test "responses processLine parses function_call with deltas and avoids duplicate tool calls" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    // 1. Output item added with output_index: 1 (reasoning was item 0)
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"id\":\"fc_tmp_123\",\"type\":\"function_call\",\"status\":\"in_progress\",\"call_id\":\"call-abc-456\",\"name\":\"bash\",\"arguments\":\"\"}}");

    // 2. Argument delta with item_id and output_index: 1
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":1,\"item_id\":\"fc_tmp_123\",\"delta\":\"{\\\"command\\\":\\\"ls -la\\\"}\"}");

    // 3. Arguments done
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":1,\"item_id\":\"fc_tmp_123\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls -la\\\"}\"}");

    // 4. Output item done
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"id\":\"fc_tmp_123\",\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call-abc-456\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls -la\\\"}\"}}");

    // 5. Response completed (triggers finalizeToolCalls first time)
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}");

    // 6. [DONE] marker (must NOT duplicate tool calls)
    try protocols.responses.processLine(&ctx, "data: [DONE]");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    // Exactly 1 tool call, not duplicated
    try std.testing.expectEqual(@as(usize, 1), ctx.response.content.items.len);
    const block = ctx.response.content.items[0];
    try std.testing.expect(block == .tool_use);
    try std.testing.expectEqualStrings("call-abc-456", block.tool_use.id);
    try std.testing.expectEqualStrings("bash", block.tool_use.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls -la\"}", block.tool_use.input_json);
}

test "responses buildRequestBody nests image blocks inside a message item" {
    // Regression: an `input_image` emitted as a top-level input item is rejected
    // by the Responses API with HTTP 400 invalid_union ("expected string,
    // received array"), because a bare input item must be a message, reasoning
    // or function_call/output union member. Images are only valid as content
    // parts of a message item.
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("openai");

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "call-1",
                .content = "Attached image: /tmp/a.png (image/png, 8 bytes)",
                .is_error = false,
            } },
            .{ .image = .{ .data = "iVBORw0KGgo=", .media_type = "image/png" } },
        },
    }};

    const body = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "gpt-5.6-terra",
        4096,
        false,
        "high",
        null,
        "",
        &msgs,
        &.{},
    );
    defer alloc.free(body);

    // The image must be wrapped in a message item with a content array.
    try std.testing.expect(std.mem.indexOf(
        u8,
        body,
        "\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"call-1\",\"output\":\"Attached image: /tmp/a.png (image/png, 8 bytes)\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"}]}]",
    ) != null);

    // No bare top-level input_image item may be emitted.
    try std.testing.expect(std.mem.indexOf(u8, body, "},{\"type\":\"input_image\"") == null);
}

test "responses buildRequestBody emits string function_call_output then user message input_image for tool_result images" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("openai");

    const imgs = [_]proto.ImageBlock{.{ .data = "iVBORw0KGgo=", .media_type = "image/png" }};
    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "call-img",
                .content = "Image file: /tmp/a.png (image/png, 1x1, 33 bytes)",
                .is_error = false,
                .images = &imgs,
            } },
        },
    }};

    const body = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "deepseek-flash",
        4096,
        false,
        "high",
        null,
        "",
        &msgs,
        &.{},
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(
        u8,
        body,
        "\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"call-img\",\"output\":\"Image file: /tmp/a.png (image/png, 1x1, 33 bytes)\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"}]}]",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"output\":[") == null);

    // Image-only tool result emits empty string output followed by user message input_image.
    const msgs_no_text = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "call-img-only",
                .content = "",
                .is_error = false,
                .images = &imgs,
            } },
        },
    }};
    const body2 = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "deepseek-flash",
        4096,
        false,
        "high",
        null,
        "",
        &msgs_no_text,
        &.{},
    );
    defer alloc.free(body2);
    try std.testing.expect(std.mem.indexOf(
        u8,
        body2,
        "\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"call-img-only\",\"output\":\"\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"}]}]",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, body2, "\"output\":[") == null);

    // Combined message: 2 tool_result blocks (one with image, one text-only) + 1 top-level image.
    const imgs_b = [_]proto.ImageBlock{.{ .data = "R0lGODlh", .media_type = "image/gif" }};
    const msgs_combined = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "call-1",
                .content = "first image",
                .is_error = false,
                .images = &imgs_b,
            } },
            .{ .tool_result = .{
                .tool_use_id = "call-2",
                .content = "text only",
                .is_error = false,
            } },
            .{ .image = .{ .data = "iVBORw0KGgo=", .media_type = "image/png" } },
        },
    }};
    const body3 = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "deepseek-flash",
        4096,
        false,
        "high",
        null,
        "",
        &msgs_combined,
        &.{},
    );
    defer alloc.free(body3);
    try std.testing.expect(std.mem.indexOf(
        u8,
        body3,
        "\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"call-1\",\"output\":\"first image\"}," ++
            "{\"type\":\"function_call_output\",\"call_id\":\"call-2\",\"output\":\"text only\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/gif;base64,R0lGODlh\"}," ++
            "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"}" ++
            "]}]",
    ) != null);
}

test "responses processLine parses usage on response.completed (G1)" {
    // Regression for RFC 002 G1: the terminal event carried a usage object that
    // was silently ignored, so every act served by the Responses protocol lost
    // its token telemetry (225/225 real dumps had usage = 0).
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}");
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":112801,\"output_tokens\":412,\"total_tokens\":113213,\"input_tokens_details\":{\"cached_tokens\":112384},\"output_tokens_details\":{\"reasoning_tokens\":128}}}}");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(@as(u64, 112801), ctx.response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 412), ctx.response.usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 113213), ctx.response.usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 112384), ctx.response.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 128), ctx.response.usage.reasoning_tokens);
}

test "responses processLine parses usage when not nested under response" {
    // Some OpenAI-compatible gateways put usage at the top level of the
    // terminal event instead of inside a "response" wrapper.
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.completed\",\"usage\":{\"input_tokens\":50,\"output_tokens\":7,\"total_tokens\":57}}");

    try std.testing.expectEqual(@as(u64, 50), ctx.response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 7), ctx.response.usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 0), ctx.response.usage.cached_tokens);
}

test "responses terminal event without usage leaves usage zeroed" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(@as(u64, 0), ctx.response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 0), ctx.response.usage.total_tokens);
}

test "responses processLine parses response.reasoning_summary_text.delta" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Thinking step 1.\"}");
    try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}");

    try std.testing.expectEqual(@as(usize, 1), ctx.response.content.items.len);
    const block = ctx.response.content.items[0];
    try std.testing.expect(block == .thinking);
    try std.testing.expectEqualStrings("Thinking step 1.", block.thinking.thinking);
}

test "responses processLine handles response.failed with error message" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    const line = "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"message\":\"upstream failure\"}}}";
    ctx.recordRawChunk(line);
    try protocols.responses.processLine(&ctx, line);

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(proto.StopReason.provider_error, ctx.response.stop_reason);
    try std.testing.expectEqual(proto.GenerationStop.provider_error, ctx.response.getGenerationStop());
    const snap = ctx.takeRawDebugSnippet() orelse return error.TestUnexpectedResult;
    defer alloc.free(snap);
    try std.testing.expect(std.mem.indexOf(u8, snap, "upstream failure") != null);
}

test "responses processLine handles response.incomplete max_output_tokens and content_filter" {
    const alloc = std.testing.allocator;

    {
        var ctx = protocols.StreamCtx.init(alloc);
        defer ctx.deinit();
        try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"input_tokens\":100,\"output_tokens\":200,\"total_tokens\":300}}}");
        try std.testing.expectEqual(true, ctx.terminal_event_received);
        try std.testing.expectEqual(proto.StopReason.max_tokens, ctx.response.stop_reason);
        try std.testing.expectEqual(proto.GenerationStop.max_tokens, ctx.response.getGenerationStop());
        try std.testing.expectEqual(@as(u64, 300), ctx.response.usage.total_tokens);
    }

    {
        var ctx = protocols.StreamCtx.init(alloc);
        defer ctx.deinit();
        try protocols.responses.processLine(&ctx, "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"}}}");
        try std.testing.expectEqual(true, ctx.terminal_event_received);
        try std.testing.expectEqual(proto.StopReason.content_filter, ctx.response.stop_reason);
        try std.testing.expectEqual(proto.GenerationStop.content_filter, ctx.response.getGenerationStop());
    }
}
