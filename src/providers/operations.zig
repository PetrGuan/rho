//! Provider-scoped operation registry. Pi ai/src/api/{openai-decisions,openrouter-images,
//! openrouter-chat-images}.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const common = @import("replay_common.zig");
const images = @import("../attachments.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const eq = common.eq;
pub const Model = @import("account_catalog.zig").Model;
pub const Kind = @import("../models/compose.zig").Kind;
pub const Api = enum {
    @"openai-completions",
    @"openai-responses",
    @"openai-codex-responses",
    @"azure-openai-responses",
    @"anthropic-messages",
    @"mistral-conversations",
    @"bedrock-converse-stream",
    @"google-generative-ai",
    @"google-vertex",
    @"google-interactions",
    @"openai-decisions",
    @"openrouter-chat-images",
    @"openrouter-images",

    fn kind(self: Api) Kind {
        return switch (self) {
            .@"openai-decisions" => .classifier,
            .@"openrouter-chat-images", .@"openrouter-images" => .image,
            else => .chat,
        };
    }
};

pub const Transport = struct {
    ctx: *anyopaque,
    send: *const fn (*anyopaque, Allocator, Api, Bytes) anyerror!Bytes,
};
pub const Predicate = struct {
    state: Bytes,
    name: Bytes,
    instructions: Bytes,
    when_true: Bytes = "",
    when_false: Bytes = "",
    pictures: []const msg.Image = &.{},
};
pub const Decision = struct { probability: f64, usage: ?msg.Usage };
pub const Generated = struct { output: []const msg.Block, usage: ?msg.Usage };

fn adapter(model: Model) !Api {
    const api = std.meta.stringToEnum(Api, model.api) orelse return error.UnsupportedModelAdapter;
    if (api.kind() != model.type) return error.WrongApiType;
    if (model.image_with_text and api != .@"openrouter-chat-images") return error.InvalidModalities;
    return api;
}

/// One registry per provider. Replacement is atomic, including an explicitly empty list.
pub const Registry = struct {
    rows: []const Model = &.{},

    pub fn replace(self: *Registry, a: Allocator, models: []const Model) !void {
        try limits.check(0, models.len, 4096);
        var seen: [3]std.StringHashMapUnmanaged(void) = @splat(.empty);
        const copy = try a.dupe(Model, models);
        for (copy) |*m| {
            if (!msg.validModel(m.id)) return error.InvalidModelId;
            m.api = @tagName(try adapter(m.*));
            m.id = try a.dupe(u8, m.id);
            m.tiers = try a.dupe(@import("account_catalog.zig").Tier, m.tiers);
            if ((try seen[@backingInt(m.type)].getOrPut(a, m.id)).found_existing) return error.DuplicateModel;
        }
        self.rows = copy;
    }
    pub fn list(self: Registry, a: Allocator, kind: Kind) ![]const Model {
        var result: std.ArrayList(Model) = .empty;
        for (self.rows) |row| if (row.type == kind) try result.append(a, row);
        return result.items;
    }
    fn resolve(self: Registry, kind: Kind, model: Model) !Api {
        if (model.type != kind) return error.WrongModelType;
        const api = try adapter(model);
        for (self.rows) |row| {
            if (row.type != kind or !eq(row.id, model.id)) continue;
            if (!eq(row.api, model.api) or row.image_with_text != model.image_with_text) return error.ModelAdapterChanged;
            return api;
        }
        return error.ModelNotAvailable;
    }
    pub fn chat(self: Registry, a: Allocator, model: Model, body: Bytes, transport: Transport) !Bytes {
        const api = try self.resolve(.chat, model);
        const doc = try wire.parseLimited(a, body, limits.max.record);
        if (!eq(try wire.str(doc, "model") orelse return error.MissingModel, model.id)) return error.WrongModel;
        return transport.send(transport.ctx, a, api, body);
    }
    pub fn classify(self: Registry, a: Allocator, model: Model, question: Predicate, transport: Transport) !Decision {
        const api = try self.resolve(.classifier, model);
        _ = try wire.parse(a, question.state);
        if (!try common.nonblank(question.name)) return error.InvalidQuestion;
        try limits.check(0, question.pictures.len, 128);
        var input = try common.raw(a, question.state);
        if (question.pictures.len != 0) {
            var parts: common.Blocks = .empty;
            try parts.append(a, try common.raw(a, .{ .type = "input_text", .text = question.state }));
            var budget: usize = limits.max.record;
            for (question.pictures) |pic| {
                try limits.check(0, pic.data.len, budget);
                budget -= pic.data.len;
                _ = try images.checkedEncoded(a, pic.data, pic.mimeType);
                try parts.append(a, try common.raw(a, .{ .type = "input_image", .image_url = try a.print("data:{s};base64,{s}", .{ pic.mimeType, pic.data }) }));
            }
            input = try common.raw(a, .{.{ .role = "user", .content = parts.items }});
        }
        var instructions = question.instructions;
        if (question.when_true.len != 0) instructions = try a.print("{s}\n\nTrue means: {s}", .{ instructions, question.when_true });
        if (question.when_false.len != 0) instructions = try a.print("{s}\nFalse means: {s}", .{ instructions, question.when_false });
        const body = try common.raw(a, .{ .model = model.id, .input = input, .questions = .{.{ .type = "predicate", .name = question.name, .instructions = instructions }} });
        const doc = try response(a, try transport.send(transport.ctx, a, api, body.bytes));
        const answers = try array(doc, "answers");
        if (answers.len != 1 or !eq(try wire.str(answers[0], "name") orelse "", question.name) or !eq(try wire.str(answers[0], "type") orelse "", "predicate")) return error.InvalidAnswer;
        const p: f64 = switch (wire.field(answers[0], "probability") orelse return error.InvalidProbability) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => return error.InvalidProbability,
        };
        if (!std.math.isFinite(p) or p < 0 or p > 1) return error.InvalidProbability;
        return .{ .probability = p, .usage = try usage(doc, api) };
    }
    pub fn generateImages(self: Registry, a: Allocator, model: Model, prompt: Bytes, transport: Transport) !Generated {
        const api = try self.resolve(.image, model);
        if (!try common.nonblank(prompt)) return error.EmptyPrompt;
        const direct = api == .@"openrouter-images";
        const modalities: []const Bytes = if (model.image_with_text) &.{ "image", "text" } else &.{"image"};
        const body = if (direct)
            try common.raw(a, .{ .model = model.id, .prompt = prompt, .response_format = "b64_json" })
        else
            try common.raw(a, .{ .model = model.id, .stream = false, .modalities = modalities, .messages = .{.{ .role = "user", .content = .{.{ .type = "text", .text = prompt }} }} });
        const doc = try response(a, try transport.send(transport.ctx, a, api, body.bytes));
        var message = doc;
        if (!direct) {
            const choices = try array(doc, "choices");
            if (choices.len != 1 or (wire.field(choices[0], "error") orelse Value.null) != .null) return error.InvalidImageResponse;
            const reason = try wire.str(choices[0], "finish_reason") orelse "stop";
            if (!eq(reason, "stop") and !eq(reason, "end")) return error.InvalidImageResponse;
            message = wire.field(choices[0], "message") orelse return error.InvalidImageResponse;
        }
        const items = try array(message, if (direct) "data" else "images");
        if (items.len == 0 or items.len > limits.max.blocks) return error.InvalidImageResponse;
        var out: std.ArrayList(msg.Block) = .empty;
        if (!direct) if (try wire.str(message, "content")) |s| if (s.len != 0) try out.append(a, .{ .text = try a.dupe(u8, s) });
        try limits.check(out.items.len, items.len, limits.max.blocks);
        for (items) |item| {
            const url = wire.field(item, "image_url") orelse Value.null;
            const value = (if (direct) try wire.str(item, "b64_json") else if (url == .string) url.string else try wire.str(url, "url")) orelse return error.InvalidImageResponse;
            var mime = try wire.str(item, "media_type");
            var data = value;
            if (std.mem.cutPrefix(u8, value, "data:")) |rest| {
                const sep = std.mem.find(u8, rest, ";base64,") orelse return error.InvalidImageResponse;
                if (mime) |declared| if (!eq(declared, rest[0..sep])) return error.InvalidImageResponse;
                mime = rest[0..sep];
                data = rest[sep + 8 ..];
            } else if (!direct) return error.InvalidImageResponse;
            const picture = try images.checkedEncoded(a, try a.dupe(u8, data), mime orelse return error.InvalidImageResponse);
            try out.append(a, .{ .image = picture });
        }
        return .{ .output = out.items, .usage = try usage(doc, api) };
    }
};

fn response(a: Allocator, body: Bytes) !Value {
    const doc = try wire.parseLimited(a, body, limits.max.record);
    if ((wire.field(doc, "error") orelse Value.null) != .null) return error.ProviderError;
    return doc;
}
fn array(doc: Value, key: Bytes) ![]const Value {
    const v = wire.field(doc, key) orelse return error.InvalidResponse;
    return if (v == .array) v.array.items else error.InvalidResponse;
}
fn usage(doc: Value, api: Api) !?msg.Usage {
    const u = wire.field(doc, "usage") orelse return null;
    if (u != .object) return error.InvalidUsage;
    const input = try wire.number(u, "input_tokens") orelse try wire.number(u, "prompt_tokens") orelse 0;
    const output = try wire.number(u, "output_tokens") orelse try wire.number(u, "completion_tokens") orelse 0;
    const details = wire.field(u, "input_tokens_details") orelse wire.field(u, "prompt_tokens_details") orelse Value.null;
    const cached = try wire.number(details, "cached_tokens") orelse 0;
    const write = try wire.number(details, "cache_write_tokens") orelse 0;
    const read = if (api.kind() == .image) cached -| write else cached;
    if (read > input or write > input - read) return error.InvalidUsage;
    const completion = wire.field(u, "completion_tokens_details") orelse Value.null;
    var result = msg.Usage{
        .input = input - read - write,
        .output = output,
        .cacheRead = read,
        .cacheWrite = write,
        .totalTokens = @max(try wire.number(u, "total_tokens") orelse 0, try std.math.add(u64, input, output)),
        .imageOutput = try wire.number(completion, "image_tokens"),
        .reasoning = try wire.number(completion, "reasoning_tokens"),
    };
    if (api.kind() == .image) result.cost = msg.Cost.reported(u);
    if (api == .@"openrouter-images" and wire.field(u, "is_byok") == null) {
        const amount: f64 = switch (wire.field(u, "cost") orelse return result) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => return result,
        };
        result.cost = (msg.Cost{ .total = amount, .totalFromProvider = true }).checked();
    }
    return result;
}

test "same ID routes by kind, replacement drops undeclared entries and invalid routes never send" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Fake = struct {
        calls: usize = 0,
        reply: Bytes = "",
        last: Api = .@"openai-completions",
        body: Bytes = "",
        fn send(ctx: *anyopaque, _: Allocator, api: Api, body: Bytes) !Bytes {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.calls += 1;
            f.last = api;
            f.body = body;
            return f.reply;
        }
    };
    var f = Fake{};
    const tr = Transport{ .ctx = &f, .send = Fake.send };
    var r = Registry{};
    var models = [_]Model{
        .{ .id = "m", .api = "openai-responses" },
        .{ .id = "m", .type = .classifier, .api = "openai-decisions" },
        .{ .id = "m", .type = .image, .api = "openrouter-images" },
    };
    try r.replace(a, &models);
    for (std.enums.values(Kind)) |k| {
        const rows = try r.list(a, k);
        try t.expect(rows.len == 1 and rows[0].type == k);
    }
    for (models[1..]) |m| try t.expectError(error.WrongModelType, r.chat(a, m, "{}", tr));
    try t.expectError(error.WrongApiType, r.replace(a, &.{.{ .id = "m", .api = "openai-decisions" }}));
    try t.expectError(error.InvalidModalities, r.replace(a, &.{.{ .id = "m", .type = .image, .api = "openrouter-images", .image_with_text = true }}));
    try t.expectEqual(0, f.calls);
    _ = try r.chat(a, models[0], "{\"model\":\"m\"}", tr);
    try t.expectEqual(Api.@"openai-responses", f.last);
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC";
    const q = Predicate{ .name = "ok", .instructions = "check", .state = "{}", .when_true = "ok", .pictures = &.{.{ .mimeType = "image/png", .data = png }} };
    const answer = "{\"answers\":[{\"type\":\"predicate\",\"name\":\"ok\",\"probability\":";
    f.reply = answer ++ "0.75}]}";
    try t.expectEqual(0.75, (try r.classify(a, models[1], q, tr)).probability);
    try t.expect(f.last == .@"openai-decisions" and std.mem.find(u8, f.body, "input_image") != null and std.mem.find(u8, f.body, "True means: ok") != null);
    f.reply = answer ++ "1.1}]}";
    try t.expectError(error.InvalidProbability, r.classify(a, models[1], q, tr));
    f.reply = answer ++ "1}],\"usage\":{\"input_tokens\":-1}}";
    try t.expectError(error.ExpectedUnsigned, r.classify(a, models[1], q, tr));
    f.reply = "{\"data\":[{\"b64_json\":\"" ++ png ++ "\"}]}";
    try t.expectError(error.InvalidImageResponse, r.generateImages(a, models[2], "draw", tr));
    f.reply = "{\"data\":[{\"media_type\":\"image/png\",\"b64_json\":\"" ++ png ++ "\"}],\"usage\":{\"cost\":2,\"prompt_tokens\":100,\"prompt_tokens_details\":{\"cached_tokens\":100,\"cache_write_tokens\":20}}}";
    const bill = (try r.generateImages(a, models[2], "draw", tr)).usage.?;
    try t.expect(bill.cacheRead == 80 and bill.cacheWrite == 20 and bill.input == 0 and bill.cost.?.total == 2);
    try t.expectEqual(Api.@"openrouter-images", f.last);
    models[2].api = "openrouter-chat-images";
    models[2].image_with_text = true;
    try r.replace(a, models[2..]);
    f.reply = "{\"choices\":[{\"message\":{\"images\":[{\"image_url\":{\"url\":\"data:image/png;base64," ++ png ++ "\"}}]}}]}";
    _ = try r.generateImages(a, models[2], "draw", tr);
    try t.expectEqual(Api.@"openrouter-chat-images", f.last);
    try t.expect(std.mem.find(u8, f.body, "\"modalities\":[\"image\",\"text\"]") != null);
    const count = f.calls;
    try t.expectError(error.ModelNotAvailable, r.classify(a, models[1], q, tr));
    try t.expectEqual(count, f.calls);
}
