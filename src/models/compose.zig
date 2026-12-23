//! Typed, inert model metadata. A catalog row is not a transport, credential or permission.
//! Pi core/{provider-composer,remote-catalog-provider}.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const chat = @import("../providers/chat_context.zig");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
pub const Provider = msg.ProviderId;
pub const Kind = enum { chat, image, classifier };
const Modality = enum { text, image };
const Rates = struct { input: ?f64 = null, output: ?f64 = null, cacheRead: ?f64 = null, cacheWrite: ?f64 = null };
const TokensField = enum { max_tokens, max_completion_tokens };
const Compat = struct {
    supportsStore: ?bool = null,
    supportsDeveloperRole: ?bool = null,
    supportsReasoningEffort: ?bool = null,
    supportsStrictMode: ?bool = null,
    supportsExplicitPromptCacheMode: ?bool = null,
    supportsToolSearch: ?bool = null,
    supportsMidConvoSystemMessages: ?bool = null,
    supportsMidConvoEffort: ?bool = null,
    supportsAdditionalTools: ?bool = null,
    supportsOpenAIGrammarTools: ?bool = null,
    maxTokensField: ?TokensField = null,
};

pub const Model = struct {
    provider: Provider,
    type: Kind,
    id: Bytes,
    name: Bytes,
    api: Bytes,
    input: []const Modality = &.{.text},
    inputLimits: ?struct { images: struct { resize: msg.ImageLimits } } = null,
    output: ?[]const Modality = null,
    contextWindow: ?u64 = null,
    maxTokens: ?u64 = null,
    reasoning: ?bool = null,
    cost: Rates = .{},
    compat: Compat = .{},
    origin: enum { builtin, cache, user } = .builtin,
    overridden: bool = false,
    adapter: bool = false,

    fn less(_: void, left: Model, right: Model) bool {
        const order = std.mem.order(u8, left.id, right.id);
        return if (order == .eq) @backingInt(left.type) < @backingInt(right.type) else order == .lt;
    }
};

// Group the shared wire fields rather than embedding 43 fully expanded runtime rows.
const Seed = struct {
    id: Bytes,
    name: Bytes,
    contextWindow: u32,
    maxTokens: ?u32 = null,
    reasoning: ?bool = null,
    compat: *const Compat = &.{},
    cost: *const struct { input: f64, output: f64, cacheRead: f64, cacheWrite: f64 },
};
const Group = struct { type: Kind, api: Bytes, input: []const Modality, models: []const Seed };
pub const builtin: struct { generatedAt: u64, groups: []const Group } = @import("openai.generated.zon");
pub const Cache = enum { missing, other_source, superseded, stale, fresh, invalid };
pub const Status = struct {
    provider: Provider,
    cache: Cache = .missing,
    cachedModels: ?usize = null,
    problem: ?enum { InvalidModelCache, InvalidModelConfig } = null,
};
pub const View = struct { status: Status, models: []const Model };

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}
fn text(value: Value) !Bytes {
    if (value != .string or !msg.validModel(value.string)) return error.InvalidModelText;
    var it = (try std.unicode.Utf8View.init(value.string)).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0x80...0x9f, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => return error.InvalidModelText,
        else => {},
    };
    return value.string;
}
fn field(value: Value, key: Bytes) !?Bytes {
    return try text(wire.field(value, key) orelse return null);
}
fn positive(value: Value) !u64 {
    if (value != .integer or value.integer <= 0 or value.integer > std.math.maxInt(u53)) return error.InvalidModelLimit;
    return @intCast(value.integer);
}
fn modalities(v: Value, output: bool) ![]const Modality {
    if (v != .array or v.array.items.len == 0 or v.array.items.len > 2) return error.InvalidModalities;
    const list = v.array.items;
    const first = std.meta.stringToEnum(Modality, try text(list[0])) orelse return error.InvalidModalities;
    if (list.len == 1) {
        if (output and first != .image) return error.InvalidModalities;
        return if (first == .image) &.{.image} else &.{.text};
    }
    const second = std.meta.stringToEnum(Modality, try text(list[1])) orelse return error.InvalidModalities;
    if (first == second) return error.InvalidModalities;
    return if (first == .image) &.{ .image, .text } else &.{ .text, .image };
}
fn rates(target: *Rates, value: Value, strict: bool) !void {
    if (value != .object) return error.InvalidModelCost;
    for (value.object.keys(), value.object.values()) |key, v| {
        const which = std.meta.stringToEnum(std.meta.FieldEnum(Rates), key) orelse {
            if (strict) return error.UnknownCostField;
            continue;
        };
        const price: f64 = switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => return error.InvalidModelCost,
        };
        if (!std.math.isFinite(price) or price < 0) return error.InvalidModelCost;
        switch (which) {
            inline else => |tag| @field(target, @tagName(tag)) = price,
        }
    }
}
fn compat(target: *Compat, value: Value, strict: bool) !void {
    if (value != .object) return error.InvalidCompat;
    for (value.object.keys(), value.object.values()) |key, v| {
        const which = std.meta.stringToEnum(std.meta.FieldEnum(Compat), key) orelse {
            if (strict) return error.UnknownCompatField;
            continue;
        };
        switch (which) {
            .maxTokensField => target.maxTokensField = std.meta.stringToEnum(TokensField, try text(v)) orelse return error.InvalidCompat,
            inline else => |tag| @field(target, @tagName(tag)) = if (v == .bool) v.bool else return error.InvalidCompat,
        }
    }
}

// Public network input must not smuggle arbitrary nested fields into the cache.
pub fn checkPublicMetadata(row: Value) !void {
    var costs: Rates = .{};
    try rates(&costs, wire.field(row, "cost") orelse return error.InvalidModelCost, true);
    if (wire.field(row, "compat")) |value| {
        if (!eq(try field(row, "type") orelse return error.InvalidModelType, "chat")) return error.InvalidCompat;
        var options: Compat = .{};
        try compat(&options, value, true);
    }
}

const Layer = enum { cache, user, override };
fn patch(model: *Model, info: Value, layer: Layer) !void {
    if (info != .object) return error.InvalidModel;
    for (info.object.keys(), info.object.values()) |key, v| {
        const prop = std.meta.stringToEnum(enum { type, id, api, name, input, inputLimits, output, reasoning, contextWindow, maxTokens, cost, compat }, key) orelse {
            if (layer != .cache) return error.UnknownModelField;
            continue;
        };
        switch (prop) {
            .id, .type, .api => if (layer == .override) return error.IdentityOverride,
            .name => model.name = try text(v),
            .input => model.input = try modalities(v, false),
            .inputLimits => {
                if (layer == .cache) continue;
                if (model.type != .chat or v != .object or v.object.count() != 1) return error.InvalidModelLimit;
                const images = wire.field(v, "images") orelse return error.InvalidModelLimit;
                const resize = wire.field(images, "resize") orelse return error.InvalidModelLimit;
                if (images.object.count() != 1 or resize != .object) return error.InvalidModelLimit;
                var profile: msg.ImageLimits = .{};
                for (resize.object.keys(), resize.object.values()) |k, n| {
                    const field_name = std.meta.stringToEnum(std.meta.FieldEnum(msg.ImageLimits), k) orelse return error.InvalidModelLimit;
                    const limit = try positive(n);
                    if (limit > @import("../limits.zig").max.frame) return error.InvalidModelLimit;
                    switch (field_name) {
                        inline else => |key_name| @field(profile, @tagName(key_name)) = @intCast(limit),
                    }
                }
                model.inputLimits = .{ .images = .{ .resize = profile } };
            },
            .output => model.output = if (model.type == .image) try modalities(v, true) else return error.InvalidModalities,
            .contextWindow => model.contextWindow = if (model.type != .image) try positive(v) else return error.InvalidModelLimit,
            .maxTokens => model.maxTokens = if (model.type == .chat) try positive(v) else return error.InvalidModelLimit,
            .reasoning => model.reasoning = if (model.type == .chat and v == .bool) v.bool else return error.InvalidReasoning,
            .cost => try rates(&model.cost, v, layer != .cache),
            .compat => if (model.type == .chat) try compat(&model.compat, v, layer != .cache) else if (layer != .cache) return error.InvalidCompat,
        }
    }
}

fn checkApi(kind: Kind, api: Bytes) !void {
    if (!catalog.slug(api) or std.mem.startsWith(u8, api, "pi-")) return error.InvalidApi;
    for ([_]Bytes{ chat.api, "openai-responses", "azure-openai-responses", "openai-codex-responses", "anthropic-messages", "mistral-conversations", "bedrock-converse-stream", "google-generative-ai", "google-vertex", "google-interactions" }) |name| if (eq(api, name) and kind != .chat) return error.WrongApiType;
    for ([_]Bytes{ "openrouter-chat-images", "openrouter-images" }) |name| if (eq(api, name) and kind != .image) return error.WrongApiType;
    for ([_]Bytes{ "openai-decisions", "llama-cpp-classify", "typesafe-system-one", "cloudflare-workers-ai-system-one" }) |name| if (eq(api, name) and kind != .classifier) return error.WrongApiType;
}
const Builder = struct {
    a: Allocator,
    provider: Provider,
    rows: std.ArrayList(Model) = .empty,
    ids: [std.enums.values(Kind).len]std.StringHashMapUnmanaged(usize) = @splat(.empty),

    fn get(self: *Builder, kind: Kind, id: Bytes) ?*Model {
        const i = self.ids[@backingInt(kind)].get(id) orelse return null;
        return &self.rows.items[i];
    }
    fn insert(self: *Builder, m: Model) !void {
        if (self.rows.items.len >= 1024) return error.ModelCountLimit;
        try self.ids[@backingInt(m.type)].putNoClobber(self.a, m.id, self.rows.items.len);
        try self.rows.append(self.a, m);
    }

    fn baseline(self: *Builder) !void {
        if (self.provider != .openai) return;
        for (builtin.groups) |g| for (g.models) |m| {
            try self.insert(.{
                .provider = .openai,
                .type = g.type,
                .api = g.api,
                .input = g.input,
                .id = m.id,
                .name = m.name,
                .contextWindow = m.contextWindow,
                .maxTokens = if (m.maxTokens) |n| n else null,
                .reasoning = m.reasoning,
                .compat = m.compat.*,
                .cost = .{ .input = m.cost.input, .output = m.cost.output, .cacheRead = m.cost.cacheRead, .cacheWrite = m.cost.cacheWrite },
            });
        };
    }
    fn add(self: *Builder, v: Value, layer: Layer, provider_api: ?Bytes, defaults: Compat) !void {
        const kind = std.meta.stringToEnum(Kind, (try field(v, "type")) orelse "chat") orelse return error.InvalidModelType;
        const id = try field(v, "id") orelse return error.InvalidModelId;
        const prev = self.get(kind, id);
        if (prev) |old| if (old.origin == .user) return error.DuplicateModel;
        const fallback = if (kind == .chat) provider_api else null;
        const api = try field(v, "api") orelse fallback orelse if (prev) |old| old.api else if (kind == .chat) chat.api else return error.MissingApi;
        try checkApi(kind, api);
        var m = Model{ .provider = self.provider, .type = kind, .id = id, .name = id, .api = api, .origin = if (layer == .cache) .cache else .user };
        if (kind == .image) m.output = &.{.image} else m.contextWindow = 128000;
        if (kind == .chat) {
            m.maxTokens = 16384;
            m.reasoning = false;
            m.compat = defaults;
        }
        try patch(&m, v, layer);
        if (prev) |old| old.* = m else try self.insert(m);
    }
    fn overlay(self: *Builder, entry: Value, status: *Status, source: ?Bytes, now: u64) !void {
        status.* = try cacheStatus(self.provider, entry, source, now);
        if (status.cache == .stale or status.cache == .fresh) for (entry.object.get("models").?.array.items) |m| try self.add(m, .cache, null, .{});
    }
    fn configure(self: *Builder, config: Value) !void {
        if (config != .object) return error.InvalidModelConfig;
        for (config.object.keys()) |key| _ = std.meta.stringToEnum(enum { api, compat, models, modelOverrides, imageModelOverrides, classifierModelOverrides }, key) orelse return error.UnknownProviderField;
        const api = try field(config, "api");
        if (api) |name| try checkApi(.chat, name);
        var defaults: Compat = .{};
        if (wire.field(config, "compat")) |v| {
            try compat(&defaults, v, true);
            for (self.rows.items) |*m| if (m.type == .chat) {
                try compat(&m.compat, v, true);
                m.overridden = true;
            };
        }
        if (wire.field(config, "models")) |models| {
            if (models != .array) return error.InvalidModelList;
            for (models.array.items) |v| try self.add(v, .user, api, defaults);
        }
        for ([_]Bytes{ "modelOverrides", "imageModelOverrides", "classifierModelOverrides" }, std.enums.values(Kind)) |name, kind| {
            const set = wire.field(config, name) orelse continue;
            if (set != .object) return error.InvalidModelOverride;
            for (set.object.keys(), set.object.values()) |id, v| {
                if (!msg.validModel(id) or v != .object) return error.InvalidModelOverride;
                // A stale override cannot create a model, but must still be structurally valid.
                var unused = Model{ .type = kind, .id = id, .name = id, .api = "", .provider = self.provider };
                const m = self.get(kind, id) orelse &unused;
                try patch(m, v, .override);
                m.overridden = true;
            }
        }
    }
};

pub fn cacheStatus(provider: Provider, entry: Value, source: ?Bytes, now: u64) !Status {
    var status = Status{ .provider = provider };
    if (try wire.str(entry, "source")) |origin| {
        if (source == null or !eq(origin, source.?)) return .{ .provider = provider, .cache = .other_source };
    }
    status.cachedModels = entry.object.get("models").?.array.items.len;
    const modified = try wire.number(entry, "lastModified");
    const checked = try wire.number(entry, "checkedAt");
    status.cache = if (provider == .openai and (modified orelse 0) <= builtin.generatedAt) .superseded else if (modified != null and checked != null and checked.? <= now and now - checked.? < 4 * std.time.ms_per_hour) .fresh else .stale;
    return status;
}

/// Only validated public entries from Store.read reach this boundary. No account filtering here.
pub fn compose(a: Allocator, provider: Provider, entry: ?Value, config: ?Value, source: ?Bytes, now: u64) !View {
    var status = Status{ .provider = provider };
    var b = Builder{ .a = a, .provider = provider };
    try b.baseline();
    if (entry) |cached| b.overlay(cached, &status, source, now) catch |err| {
        if (err == error.OutOfMemory) return err;
        status.cache = .invalid;
        status.problem = .InvalidModelCache;
        b.rows.clearRetainingCapacity();
        for (&b.ids) |*ids| ids.clearRetainingCapacity();
        try b.baseline();
    };
    if (config) |user| b.configure(user) catch |err| {
        if (err == error.OutOfMemory) return err;
        status.problem = .InvalidModelConfig;
        return .{ .status = status, .models = &.{} };
    };
    const models = b.rows.items;
    for (models) |*row| row.adapter = row.type == .chat and eq(row.api, chat.api);
    std.mem.sortUnstable(Model, models, {}, Model.less);
    return .{ .status = status, .models = models };
}

test "a stale check still restores newer data; a new check does not promote an older body" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const now = builtin.generatedAt + 8 * std.time.ms_per_hour;
    const boundary = now - 4 * std.time.ms_per_hour;
    const v = try wire.parse(a, try wire.encode(a, .{ .lastModified = builtin.generatedAt + 1, .checkedAt = boundary, .models = @as([]const Value, &.{}) }));
    for ([_]u64{ boundary - 1, boundary, boundary + 1, now, now + 1 }, [_]Cache{ .stale, .stale, .fresh, .fresh, .stale }) |checked, want| {
        v.object.getPtr("checkedAt").?.* = .{ .integer = @intCast(checked) };
        try t.expectEqual(want, (try compose(a, .openai, v, null, null, now)).status.cache);
    }
    v.object.getPtr("lastModified").?.* = .{ .integer = @intCast(builtin.generatedAt) };
    v.object.getPtr("checkedAt").?.* = .{ .integer = @intCast(now) };
    try t.expectEqual(.superseded, (try compose(a, .openai, v, null, null, now)).status.cache);
}
