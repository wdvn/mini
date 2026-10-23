//! agent_backend.zig — Backend initialization and protocol negotiation for AgentLoop.
//!
//! Unified Adaptive Provider client across all wire protocols:
//! - chat_completions
//! - responses
//! - messages
//! - decisions

const std = @import("std");
const proto = @import("../protocol.zig");
const adaptive_mod = @import("../../backends/adaptive.zig");
const history_mod = @import("../history.zig");
const provider = @import("../../backends/provider.zig");

/// Active AI backend (Adaptive Provider).
pub const Backend = struct {
    client: adaptive_mod.Client,

    /// Display name of backend.
    pub fn name(self: Backend) []const u8 {
        _ = self;
        return "adaptive";
    }

    /// Model name in use.
    pub fn model(self: Backend) []const u8 {
        return self.client.model;
    }

    /// Sanitizes history according to wire protocol formatting requirements:
    /// .messages -> ensureClaudeCompatible()
    /// other -> ensureOpenAICompatible()
    pub fn sanitizeHistory(self: *Backend, hist: *history_mod.History) bool {
        const active = self.client.resolveActiveProtocol();
        if (active == .messages) {
            return hist.ensureClaudeCompatible();
        }
        return hist.ensureOpenAICompatible();
    }

    /// Sends message to backend. Returns complete Response.
    pub fn send(
        self: *Backend,
        system_prompt: []const u8,
        msgs: []const proto.Message,
        tool_defs: []const proto.ToolDefinition,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
    ) !proto.Response {
        return self.client.sendMessage(system_prompt, msgs, tool_defs, text_cb, think_cb);
    }

    /// Sets dynamic reasoning effort ("low" | "medium" | "high" | "none" | null).
    pub fn setReasoningEffort(self: *Backend, effort: ?[]const u8) void {
        self.client.setReasoningEffort(effort);
    }

    /// Sets dynamic thinking budget tokens (or null).
    pub fn setThinkingBudget(self: *Backend, budget: ?u32) void {
        self.client.setThinkingBudget(budget);
    }

    /// Sets dynamic reasoning max tokens (or null).
    pub fn setReasoningMaxTokens(self: *Backend, max_tokens: ?u32) void {
        self.client.setReasoningMaxTokens(max_tokens);
    }
};
