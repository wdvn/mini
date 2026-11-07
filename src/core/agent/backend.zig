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

    /// Returns the display name of the backend.
    /// Always returns "adaptive" since this backend uses the Adaptive Provider
    /// which dynamically negotiates the wire protocol.
    pub fn name(self: Backend) []const u8 {
        _ = self;
        return "adaptive";
    }

    /// Returns the model name currently configured for this backend.
    /// The model name is normalized via `capabilities.normalizeModelAlias`
    /// during client initialization.
    pub fn model(self: Backend) []const u8 {
        return self.client.model;
    }

    /// Sanitizes conversation history according to the active wire protocol.
    /// - For Anthropic Messages API (`.messages`): calls `ensureClaudeCompatible()`
    ///   which ensures assistant messages don't contain tool results without preceding tool calls.
    /// - For all other protocols (OpenAI-compatible): calls `ensureOpenAICompatible()`
    ///   which ensures tool results have valid `tool_call_id` references.
    /// Returns true if any modifications were made to the history.
    pub fn sanitizeHistory(self: *Backend, hist: *history_mod.History) bool {
        const active = self.client.resolveActiveProtocol();
        if (active == .messages) {
            return hist.ensureClaudeCompatible();
        }
        return hist.ensureOpenAICompatible();
    }

    /// Sends a message to the backend and returns the complete response.
    /// This is the main entry point for LLM communication from the agent loop.
    /// Handles protocol auto-negotiation, retries, streaming, and error recovery
    /// via the underlying `adaptive_mod.Client.sendMessage`.
    ///
    /// Parameters:
    /// - `system_prompt`: The system prompt to prepend to the conversation.
    /// - `msgs`: The conversation history (user/assistant/tool messages).
    /// - `tool_defs`: Available tool definitions for native tool calling.
    /// - `text_cb`: Optional callback for streaming text deltas (for UI rendering).
    /// - `think_cb`: Optional callback for streaming thinking/reasoning deltas.
    ///
    /// Returns a fully populated `proto.Response` with content, usage, and diagnostics.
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

    /// Sets the dynamic reasoning effort for the next request.
    /// Effort levels: "low" | "medium" | "high" | "xhigh" | "max" | "none" | null.
    /// When null, the model default is used. The value is clamped to the model's
    /// supported range via `capabilities.ModelCapability.clipEffort`.
    pub fn setReasoningEffort(self: *Backend, effort: ?[]const u8) void {
        self.client.setReasoningEffort(effort);
    }

    /// Sets the dynamic thinking budget (token budget for reasoning) for the next request.
    /// When null, the model default is used. The value is clamped to 85% of `max_tokens`
    /// to ensure headroom for the final answer via `capThinkingBudget`.
    pub fn setThinkingBudget(self: *Backend, budget: ?u32) void {
        self.client.setThinkingBudget(budget);
    }

    /// Sets the dynamic reasoning max tokens for the next request.
    /// This is an absolute cap on reasoning tokens, separate from the effort-based budget.
    /// When null, no explicit cap is sent. The value is guarded against `max_tokens`
    /// via `capabilities.ModelCapability.guardReasoningMaxTokens`.
    pub fn setReasoningMaxTokens(self: *Backend, max_tokens: ?u32) void {
        self.client.setReasoningMaxTokens(max_tokens);
    }
};
