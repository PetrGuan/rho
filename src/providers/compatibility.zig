//! Protocol inventory for the provider modules in #50, not a list of enabled endpoints.
//! Pi ai/src/providers at fae621042 (MIT, Earendil Inc.).
const std = @import("std");
const catalog = @import("account_catalog.zig");
const msg = @import("../protocol/message.zig");
const Bytes = []const u8;

pub const Provider = enum {
    @"amazon-bedrock",
    @"ant-ling",
    baseten,
    cerebras,
    @"cloudflare-ai-gateway",
    @"cloudflare-workers-ai",
    deepseek,
    fireworks,
    groq,
    huggingface,
    @"kimi-coding",
    meta,
    minimax,
    @"minimax-cn",
    mistral,
    moonshotai,
    @"moonshotai-cn",
    nvidia,
    opencode,
    @"opencode-go",
    openrouter,
    @"qwen-token-plan",
    @"qwen-token-plan-cn",
    @"qwen-token-plan-individual",
    @"qwen-token-plan-individual-cn",
    together,
    typesafe,
    @"vercel-ai-gateway",
    xai,
    xiaomi,
    @"xiaomi-token-plan-ams",
    @"xiaomi-token-plan-cn",
    @"xiaomi-token-plan-sgp",
    zai,
    @"zai-coding-cn",
};
pub const Auth = enum { provider_key, aws, cloudflare_account, cloudflare_gateway, key_or_device, key_or_permanent };
pub const Protocol = enum {
    @"openai-completions",
    @"openai-responses",
    @"anthropic-messages",
    @"google-generative-ai",
    @"bedrock-converse-stream",
    @"mistral-conversations",
    @"openrouter-chat-images",
    @"openrouter-images",
    @"typesafe-system-one",
    @"cloudflare-workers-ai-system-one",

    pub fn kind(self: Protocol) @import("../models/compose.zig").Kind {
        return switch (self) {
            .@"openrouter-chat-images", .@"openrouter-images" => .image,
            .@"typesafe-system-one", .@"cloudflare-workers-ai-system-one" => .classifier,
            else => .chat,
        };
    }
};
const chat = Protocol.@"openai-completions";
const responses = Protocol.@"openai-responses";
const messages = Protocol.@"anthropic-messages";
const system_one = Protocol.@"typesafe-system-one";

pub const Profile = struct {
    auth: Auth = .provider_key,
    protocols: []const Protocol,
};
pub fn profile(provider: Provider) Profile {
    return switch (provider) {
        .@"amazon-bedrock" => .{ .auth = .aws, .protocols = &.{.@"bedrock-converse-stream"} },
        .@"cloudflare-ai-gateway" => .{ .auth = .cloudflare_gateway, .protocols = &.{ chat, messages, responses } },
        .@"cloudflare-workers-ai" => .{ .auth = .cloudflare_account, .protocols = &.{ chat, .@"cloudflare-workers-ai-system-one" } },
        .@"kimi-coding" => .{ .auth = .key_or_device, .protocols = &.{chat} },
        .meta, .xai => .{ .auth = .key_or_device, .protocols = &.{responses} },
        .openrouter => .{ .auth = .key_or_permanent, .protocols = &.{ chat, messages, .@"openrouter-chat-images", .@"openrouter-images", system_one } },
        .baseten => .{ .protocols = &.{ chat, system_one } },
        .fireworks => .{ .protocols = &.{ chat, messages } },
        .minimax, .@"minimax-cn" => .{ .protocols = &.{messages} },
        .mistral => .{ .protocols = &.{.@"mistral-conversations"} },
        .opencode, .@"opencode-go" => .{ .protocols = &.{ chat, messages, responses, .@"google-generative-ai", system_one } },
        .typesafe => .{ .protocols = &.{system_one} },
        .@"vercel-ai-gateway" => .{ .protocols = &.{ messages, system_one } },
        .@"ant-ling", .cerebras, .deepseek, .groq, .huggingface, .moonshotai, .@"moonshotai-cn", .nvidia, .@"qwen-token-plan", .@"qwen-token-plan-cn", .@"qwen-token-plan-individual", .@"qwen-token-plan-individual-cn", .together, .xiaomi, .@"xiaomi-token-plan-ams", .@"xiaomi-token-plan-cn", .@"xiaomi-token-plan-sgp", .zai, .@"zai-coding-cn" => .{ .protocols = &.{chat} },
    };
}

/// Validate an already selected provider catalog row. Never infer an API from the model's spelling.
pub fn codec(provider: Provider, model: catalog.Model) !Protocol {
    if (!msg.validModel(model.id) or !std.unicode.utf8ValidateSlice(model.id)) return error.InvalidModelId;
    const protocol = std.meta.stringToEnum(Protocol, model.api) orelse return error.UnsupportedModelAdapter;
    if (model.type != protocol.kind()) return error.WrongApiType;
    if (std.mem.findScalar(Protocol, profile(provider).protocols, protocol) == null) return error.ProtocolNotDeclared;
    if (protocol.kind() == .classifier) return error.UnsupportedModelAdapter;
    if (model.image_with_text and protocol != .@"openrouter-chat-images") return error.InvalidModalities;
    return protocol;
}
