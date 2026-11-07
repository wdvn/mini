//! providers/deepseek.js — JavaScript Provider Adapter for DeepSeek Responses API.
//!
//! Supports DeepSeek models via the official Responses API (`POST /responses`).
//! Model names: `deepseek-flash`, `deepseek-v4-pro`.
//! Thinking control via `reasoning: { effort: "none" | "low" | "high" | "max" }`.
//!
//! Usage:
//!   OPENAI_COMPAT_PROVIDER=deepseek
//!   OPENAI_COMPAT_URL=https://api.deepseek.com
//!
//! NOTE: Uses ES5-compatible syntax (no optional chaining) for QuickJS compatibility.

export default {
    name: "DeepSeek",
    protocol: "responses",
    echo_policy: "drop",
    thinking_tags: "english_and_chinese",
    reasoning_param: "nested_reasoning_object",

    /**
     * Helper: safely get nested property without optional chaining (QuickJS compat).
     */
    _safeGet: function(obj, path) {
        var parts = path.split('.');
        var current = obj;
        for (var i = 0; i < parts.length; i++) {
            if (current == null || current === undefined) return undefined;
            current = current[parts[i]];
        }
        return current;
    },

    /**
     * Detect model family from request model string.
     * Returns "flash" for deepseek-flash, "pro" for deepseek-v4-pro, else null.
     */
    _detectModelFamily: function(model) {
        if (!model) return null;
        var m = model.toLowerCase();
        if (m.indexOf("deepseek-flash") !== -1) {
            return "flash";
        }
        if (m.indexOf("deepseek-v4-pro") !== -1) {
            return "pro";
        }
        return null;
    },

    /**
     * Normalize reasoning effort value per DeepSeek docs.
     * Accepts: none, low, high, max, minimal, medium, xhigh.
     * Maps minimal->low, medium/xhigh->high.
     */
    _normalizeEffort: function(effort) {
        if (!effort) return undefined;
        var e = String(effort).toLowerCase();
        if (e === "none") return "none";
        if (e === "low" || e === "minimal") return "low";
        if (e === "high" || e === "medium" || e === "xhigh") return "high";
        if (e === "max") return "max";
        return undefined;
    },

    /**
     * Extract reasoning content from Responses API streaming events.
     * DeepSeek returns reasoning as separate output items of type "reasoning"
     * with content parts of type "reasoning_text".
     */
    extractReasoning: function(chunk) {
        if (!chunk) return null;
        // Responses API streaming event: { type: "response.output_text.delta", ... }
        // or reasoning item events. We look for reasoning_text content.
        if (chunk.type && chunk.type.indexOf("reasoning") !== -1) {
            if (chunk.delta) return chunk.delta;
            if (chunk.content && chunk.content.text) return chunk.content.text;
        }
        // Non-streaming response object: output array with reasoning items
        if (chunk.output && Array.isArray(chunk.output)) {
            var i;
            for (i = 0; i < chunk.output.length; i++) {
                var item = chunk.output[i];
                if (item && item.type === "reasoning" && item.content) {
                    var j;
                    for (j = 0; j < item.content.length; j++) {
                        var part = item.content[j];
                        if (part && part.type === "reasoning_text" && part.text) {
                            return part.text;
                        }
                    }
                }
            }
        }
        return null;
    },

    /**
     * Extract text content from Responses API streaming events / response object.
     * Strips Chinese thinking tags (<思考>, </思考>, <推理>, </推理>).
     */
    extractContent: function(chunk) {
        var content = null;

        // Streaming event: response.output_text.delta / done
        if (chunk && chunk.delta && typeof chunk.delta === "string") {
            content = chunk.delta;
        } else if (chunk && chunk.content && chunk.content.text) {
            content = chunk.content.text;
        } else if (chunk && chunk.text) {
            content = chunk.text;
        }

        if (typeof content !== "string" || content.length === 0) {
            return null;
        }

        // Strip DeepSeek thinking tags
        content = content.replace(/<思考>[\s\S]*?<\/思考>/g, '');
        content = content.replace(/<推理>[\s\S]*?<\/推理>/g, '');
        content = content.replace(/<thinking>[\s\S]*?<\/thinking>/gi, '');
        content = content.replace(/<reasoning>[\s\S]*?<\/reasoning>/gi, '');

        if (content.length === 0) return null;
        return content;
    },

    /**
     * Transform outgoing request before dispatch.
     * Converts reasoning_effort into DeepSeek Responses API `reasoning.effort`.
     */
    transformRequest: function(req) {
        var effort = this._normalizeEffort(req.reasoning_effort);

        // Build reasoning object per DeepSeek Responses API spec
        if (effort) {
            req.reasoning = { effort: effort };
        } else if (req.reasoning_effort === undefined || req.reasoning_effort === null) {
            // Default: let model use its default thinking behavior (enabled by default)
            // Do not set reasoning -> model decides
        }

        // Remove legacy field if present
        if (req.reasoning_effort !== undefined) {
            delete req.reasoning_effort;
        }

        // Responses API uses max_output_tokens, not max_tokens
        if (req.max_tokens !== undefined && req.max_output_tokens === undefined) {
            req.max_output_tokens = req.max_tokens;
            delete req.max_tokens;
        }

        return req;
    },

    /**
     * Optional: select the best model for a given task.
     * Called by the provider selection logic when multiple models are available.
     */
    select: function(models, url, profile_json) {
        var selected = null;
        var i;
        // Prefer deepseek-v4-pro for complex reasoning, deepseek-flash for speed
        for (i = 0; i < models.length; i++) {
            var m = models[i].toLowerCase();
            if (m.indexOf("deepseek-v4-pro") !== -1) {
                selected = models[i];
                break;
            }
        }
        if (!selected) {
            for (i = 0; i < models.length; i++) {
                var m2 = models[i].toLowerCase();
                if (m2.indexOf("deepseek-flash") !== -1) {
                    selected = models[i];
                    break;
                }
            }
        }
        return selected || (models.length > 0 ? models[0] : null);
    }
};
