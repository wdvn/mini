//! mod.zig — Table-driven built-in provider registry.
//!
//! Every built-in provider is one `Def` row (key + profile + URL needles).
//! `Entry()` derives the `key` / `profile` / `matchesUrl` surface that
//! provider.zig consumes, so adding a provider is one table row instead of a
//! new file. `all` keeps the auto-detection priority order.

const std = @import("std");
const base = @import("../provider.zig");
const ProviderProfile = base.ProviderProfile;

/// One provider row: identity, wire quirks, and URL substrings that select it.
pub const Def = struct {
    key: []const u8,
    profile: ProviderProfile,
    needles: []const []const u8 = &.{},
};

/// Derive a provider namespace (`key`, `profile`, `matchesUrl`) from a row.
pub fn Entry(comptime def: Def) type {
    return struct {
        pub const key = def.key;
        pub const profile: ProviderProfile = def.profile;

        pub fn matchesUrl(url: []const u8) bool {
            for (def.needles) |needle| {
                if (std.mem.indexOf(u8, url, needle) != null) return true;
            }
            return false;
        }
    };
}

const deepseek_def: Def = .{
    .key = "deepseek",
    .profile = .{
        .name = "DeepSeek",
        .protocol = .chat_completions, // Never use Responses API
        .reasoning_field = .reasoning_content,
        .echo_policy = .echo_required, // MUST echo reasoning_content
        .thinking_tags = .none,
        .reasoning_param = .unsupported, // DeepSeek ignores/rejects reasoning_effort
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{"deepseek"},
};

const qwen_def: Def = .{
    .key = "qwen",
    .profile = .{
        .name = "Qwen / DashScope",
        .protocol = .chat_completions,
        .reasoning_field = .both,
        .echo_policy = .drop,
        .thinking_tags = .english_and_chinese,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{ "dashscope", "qwen", "aliyun" },
};

const minimax_def: Def = .{
    .key = "minimax",
    .profile = .{
        .name = "MiniMax",
        .protocol = .chat_completions,
        .reasoning_field = .reasoning_content,
        .echo_policy = .drop,
        .thinking_tags = .english_and_chinese,
        .reasoning_param = .unsupported,
        .supports_stream_options = false,
        .use_completion_tokens = false,
    },
    .needles = &.{"minimax"},
};

const glm_def: Def = .{
    .key = "glm",
    .profile = .{
        .name = "GLM / ZhipuAI",
        .protocol = .chat_completions,
        .reasoning_field = .reasoning_content,
        .echo_policy = .drop,
        .thinking_tags = .english_and_chinese,
        .reasoning_param = .unsupported,
        .supports_stream_options = false,
        .use_completion_tokens = false,
    },
    .needles = &.{ "zhipuai", "bigmodel", "glm" },
};

const kimi_def: Def = .{
    .key = "kimi",
    .profile = .{
        .name = "Kimi / Moonshot",
        .protocol = .chat_completions,
        .reasoning_field = .reasoning_content,
        .echo_policy = .drop,
        .thinking_tags = .english_only,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{ "moonshot", "kimi" },
};

const xai_def: Def = .{
    .key = "xai",
    .profile = .{
        .name = "xAI Grok",
        .protocol = .responses,
        .reasoning_field = .reasoning,
        .echo_policy = .drop,
        .thinking_tags = .none,
        .reasoning_param = .nested_reasoning_object,
        .supports_stream_options = true,
        .use_completion_tokens = true,
    },
    .needles = &.{ "x.ai", "grok" },
};

const openai_def: Def = .{
    .key = "openai",
    .profile = .{
        .name = "OpenAI",
        .protocol = .auto,
        .reasoning_field = .reasoning,
        .echo_policy = .drop,
        .thinking_tags = .none,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = true,
    },
    .needles = &.{"openai.com"},
};

const vllm_def: Def = .{
    .key = "vllm",
    .profile = .{
        .name = "vLLM",
        .protocol = .chat_completions,
        .reasoning_field = .both,
        .echo_policy = .drop,
        .thinking_tags = .english_only,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{"vllm"},
};

const agnes_def: Def = .{
    .key = "agnes",
    .profile = .{
        .name = "Agnes AI",
        .protocol = .chat_completions,
        .reasoning_field = .reasoning_content,
        .echo_policy = .drop,
        .thinking_tags = .english_only,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{"agnes"},
};

const openrouter_def: Def = .{
    .key = "openrouter",
    .profile = .{
        .name = "OpenRouter",
        .protocol = .auto,
        .reasoning_field = .both,
        .echo_policy = .drop,
        .thinking_tags = .english_only,
        .reasoning_param = .nested_reasoning_object,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
    .needles = &.{"openrouter.ai"},
};

const generic_def: Def = .{
    .key = "generic",
    .profile = .{
        .name = "Generic OpenAI-compat",
        .protocol = .auto,
        .reasoning_field = .both,
        .echo_policy = .drop,
        .thinking_tags = .english_only,
        .reasoning_param = .top_level_effort,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    },
};

/// All providers in URL auto-detection priority order (most specific first).
pub const all = [_]Def{
    deepseek_def,
    qwen_def,
    minimax_def,
    glm_def,
    kimi_def,
    xai_def,
    openai_def,
    vllm_def,
    agnes_def,
    openrouter_def,
    generic_def,
};

pub const openai = Entry(openai_def);
pub const deepseek = Entry(deepseek_def);
pub const qwen = Entry(qwen_def);
pub const minimax = Entry(minimax_def);
pub const glm = Entry(glm_def);
pub const kimi = Entry(kimi_def);
pub const xai = Entry(xai_def);
pub const vllm = Entry(vllm_def);
pub const generic = Entry(generic_def);
pub const agnes = Entry(agnes_def);
pub const openrouter = Entry(openrouter_def);
