//! Pi ai/src/api/{azure-openai-config,openai-responses-shared,openai-codex-responses}.ts
//! (MIT, Earendil Inc.). Only the host binds the selected authorization to an origin.
const std = @import("std");
const responses = @import("responses.zig");
const msg = @import("../protocol/message.zig");
const common = @import("replay_common.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const baseUrl = @import("https.zig").base;
const eq = common.eq;
const raw = common.raw;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Auth = enum { openai_key, chatgpt_account, codex_account, azure_key, azure_entra };
pub const Endpoint = union(enum) {
    openai: Bytes,
    codex: Bytes,
    azure: struct {
        base_url: Bytes,
        deployment: ?Bytes = null,
        mapping: []const struct { model: Bytes, deployment: Bytes } = &.{},
        version: Bytes = "v1",
    },
};
pub const Options = struct {
    endpoint: Endpoint,
    auth: Auth,
    model: Bytes,
    account_scope: ?Bytes = null,
    grammar: []const responses.Grammar = &.{},
    images: msg.ImageProjection = .enabled,
    resize: ?msg.ImageLimits = .{},
    max_output_tokens: ?u32 = null,
};
pub const Prepared = struct {
    url: Bytes,
    body: Bytes,
    auth: Auth,
    decoder: responses.Options,
};

fn segment(value: Bytes) !Bytes {
    if (value.len == 0 or value.len > 256 or eq(value, ".") or eq(value, "..")) return error.InvalidDeployment;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_.", c) == null) return error.InvalidDeployment;
    return value;
}
fn endpoint(a: Allocator, opts: Options, model: *Bytes, decoder: *responses.Options) !Bytes {
    switch (opts.endpoint) {
        .openai => |url| {
            if (opts.auth != .openai_key and opts.auth != .chatgpt_account) return error.WrongAccountRoute;
            if (opts.auth == .chatgpt_account) decoder.provider = "openai-chatgpt";
            const base = try baseUrl(url);
            return if (std.mem.endsWith(u8, base, "/responses")) base else a.print("{s}/responses", .{base});
        },
        .codex => |url| {
            if (opts.auth != .codex_account) return error.WrongAccountRoute;
            decoder.codex = true;
            decoder.api = "openai-codex-responses";
            decoder.provider = "openai-codex";
            const base = try baseUrl(url);
            if (std.mem.endsWith(u8, base, "/codex/responses")) return base;
            const tail: Bytes = if (std.mem.endsWith(u8, base, "/codex")) "/responses" else "/codex/responses";
            return a.print("{s}{s}", .{ base, tail });
        },
        .azure => |config| {
            if (opts.auth != .azure_key and opts.auth != .azure_entra) return error.WrongAccountRoute;
            decoder.api = "azure-openai-responses";
            decoder.provider = "azure-openai";
            var mapped = opts.model;
            for (config.mapping) |entry| if (eq(entry.model, opts.model)) {
                mapped = entry.deployment;
            };
            model.* = try segment(config.deployment orelse mapped);
            const base = try baseUrl(std.mem.trim(u8, config.base_url, " \t\r\n"));
            const uri = try std.Uri.parse(base);
            const host = switch (uri.host.?) {
                inline else => |s| s,
            };
            const azure = std.ascii.endsWithIgnoreCase(host, ".openai.azure.com") or
                std.ascii.endsWithIgnoreCase(host, ".cognitiveservices.azure.com") or std.ascii.endsWithIgnoreCase(host, ".ai.azure.com");
            const path = std.mem.findScalarPos(u8, base, "https://".len, '/') orelse base.len;
            const root = if (azure and (path == base.len or eq(base[path..], "/openai") or eq(base[path..], "/openai/v1/responses")))
                try a.print("{s}/openai/v1", .{base[0..path]})
            else
                std.mem.cutSuffix(u8, base, "/responses") orelse base;
            return a.print("{s}/responses?api-version={s}", .{ root, try segment(config.version) });
        },
    }
}

fn property(grammar: []const responses.Grammar, name: Bytes) ?Bytes {
    for (grammar) |mapping| if (eq(name, mapping.name)) return mapping.property;
    return null;
}

fn reasoning(a: Allocator, thought: msg.Thought) !?wire.Raw {
    const bytes = thought.thinkingSignature orelse return null;
    const item = try wire.parse(a, bytes);
    if (!eq(try wire.str(item, "type") orelse "", "reasoning")) return error.InvalidReasoningItem;
    const id = try wire.str(item, "id") orelse return error.InvalidReasoningItem;
    if (id.len == 0) return error.InvalidReasoningItem;
    return .{ .bytes = bytes };
}

pub fn prepare(a: Allocator, opts: Options, history: []const msg.Entry) !Prepared {
    if (!msg.validModel(opts.model)) return error.InvalidModel;
    var model = opts.model;
    var decoder = responses.Options{ .model = opts.model, .grammar = opts.grammar };
    const url = try endpoint(a, opts, &model, &decoder);
    if (opts.account_scope) |scope| {
        if (scope.len > 1024 or !try common.nonblank(scope)) return error.InvalidAccountScope;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try wire.encode(a, .{ .url = url, .model = model, .auth = opts.auth, .scope = scope }), &digest, .{});
        decoder.route_key = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    }
    var instructions: std.ArrayList(Bytes) = .empty;
    var input: common.Blocks = .empty;
    var tools: common.Blocks = .empty;
    var batch = common.Batch{};
    var custom: [limits.max.blocks]bool = undefined;
    var budget: usize = limits.max.record - limits.max.frame;
    for ((try msg.replay(a, history)).items) |tool| {
        if (property(opts.grammar, tool.name) != null) {
            try tools.append(a, try raw(a, .{ .type = "custom", .name = tool.name, .description = tool.description }));
        } else try tools.append(a, try raw(a, .{
            .type = "function",
            .name = tool.name,
            .description = tool.description,
            .parameters = try common.object(a, tool.parameters),
        }));
    }
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const m = entry.message;
        if (m.role == .system) {
            for (m.content) |block| try instructions.append(a, block.visibleText() orelse return error.InvalidSystemBlock);
            continue;
        }
        if (m.role != .toolResult) try batch.boundary();
        if (m.role == .assistant) {
            if (m.stopReason == .@"error" or m.stopReason == .aborted) continue;
            const same = eq(m.api orelse "", decoder.api) and eq(m.provider orelse "", decoder.provider) and eq(m.model orelse "", opts.model) and
                decoder.route_key != null and eq(m.reasoningPrefix orelse "", decoder.route_key.?) and m.responseModel == null;
            for (m.content) |block| switch (block) {
                .text, .signed_text => if (try common.nonblank(block.visibleText().?)) try input.append(a, try raw(a, .{ .role = "assistant", .content = block.visibleText().? })),
                .thinking => |value| if (same) {
                    if (try reasoning(a, value)) |item| try input.append(a, item);
                },
                .call => |call| {
                    if (m.stopReason == .length) {
                        try batch.skip(a, call.id);
                        continue;
                    }
                    if (m.stopReason != .toolUse) return error.InvalidToolCall;
                    _ = try batch.addMapped(a, call, std.mem.sliceTo(call.id, '|'));
                    custom[batch.calls.items.len - 1] = call.customInputProperty != null;
                    try input.append(a, .{ .bytes = try responses.replayCall(a, call, same, call.customInputProperty) });
                },
                .image => return error.InvalidAssistantBlock,
            };
            continue;
        }
        const call = if (m.role == .toolResult) try batch.answer(m) orelse continue else null;
        var parts: common.Blocks = .empty;
        if (m.summary) |summary| try parts.append(a, try raw(a, .{ .type = "input_text", .text = summary }));
        for (try common.projected(a, opts, m, &budget)) |block| switch (block) {
            .text => |s| try parts.append(a, try raw(a, .{ .type = "input_text", .text = s })),
            .image => |image| try parts.append(a, try raw(a, .{ .type = "input_image", .image_url = try a.print("data:{s};base64,{s}", .{ image.mimeType, image.data }) })),
            else => return error.InvalidResponseInput,
        };
        if (call) |c| {
            const kind: Bytes = if (custom[c.position]) "custom_tool_call_output" else "function_call_output";
            try input.append(a, try raw(a, .{ .type = kind, .call_id = c.id, .output = parts.items }));
        } else if (parts.items.len != 0) try input.append(a, try raw(a, .{ .role = "user", .content = parts.items }));
    }
    try batch.boundary();
    const body = try raw(a, .{
        .model = model,
        .store = false,
        .stream = true,
        .include = .{"reasoning.encrypted_content"},
        .instructions = try std.mem.join(a, "\n\n", instructions.items),
        .input = input.items,
        .tools = if (tools.items.len == 0) null else @as(?[]const wire.Raw, tools.items),
        .max_output_tokens = opts.max_output_tokens,
    });
    return .{ .url = url, .body = body.bytes, .auth = opts.auth, .decoder = decoder };
}
