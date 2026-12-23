//! Pi ai/src/{providers/github-copilot,api/github-copilot-headers}.ts (MIT, Earendil Inc.).
const std = @import("std");
const catalog = @import("account_catalog.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const eq = @import("replay_common.zig").eq;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const Set = std.StringHashMapUnmanaged(void);
pub const Model = catalog.Model;
pub const Api = enum { @"openai-completions", @"openai-responses", @"anthropic-messages", @"openai-decisions", @"typesafe-system-one" };

fn ids(a: Allocator, doc: Value, key: Bytes) !?Set {
    const values = wire.field(doc, key) orelse return null;
    if (values != .array or values.array.items.len > 4096) return error.InvalidAccountCatalog;
    var result: Set = .empty;
    for (values.array.items) |v| {
        if (v != .string or !msg.validModel(v.string)) return error.InvalidAccountCatalog;
        try result.put(a, try a.dupe(u8, v.string), {});
    }
    return result;
}
pub const Account = struct {
    chat: ?Set = null,
    classifiers: ?Set = null,

    /// Metadata only. Missing means no filter; an empty set authorizes no entries.
    pub fn fromMetadata(a: Allocator, data: Bytes) !Account {
        const doc = try wire.parse(a, data);
        if (doc != .object) return error.InvalidAccountCatalog;
        return .{ .chat = try ids(a, doc, "availableModelIds"), .classifiers = try ids(a, doc, "availableClassifierModelIds") };
    }
    pub fn fromCatalog(a: Allocator, data: Bytes, individual: bool) !Account {
        var chat: Set = .empty;
        var classifiers: Set = .empty;
        var fallback: Set = .empty;
        for (try catalog.rows(a, data)) |row| {
            const key = catalog.id(row) orelse continue;
            const capabilities = wire.field(row, "capabilities") orelse Value.null;
            const state = try wire.str(wire.field(row, "policy") orelse Value.null, "state") orelse "";
            if (eq(state, "disabled")) continue;
            const id = try a.dupe(u8, key);
            if (eq(try wire.str(capabilities, "type") orelse "", "decisions")) {
                try classifiers.put(a, id, {});
                continue;
            }
            const support = wire.field(capabilities, "supports") orelse Value.null;
            if (wire.field(support, "tool_calls")) |v| if (v == .bool and !v.bool) continue;
            const enabled = wire.field(row, "model_picker_enabled") orelse Value.null;
            if (enabled == .bool and enabled.bool) try chat.put(a, id, {});
            if (individual and eq(state, "enabled")) try fallback.put(a, id, {});
        }
        return .{ .chat = if (chat.count() == 0 and individual) fallback else chat, .classifiers = classifiers };
    }
    pub fn allows(self: *const Account, model: Model) bool {
        const set = switch (model.type) {
            .chat => self.chat,
            .classifier => self.classifiers,
            .image => return false,
        };
        return if (set) |known| known.contains(model.id) else true;
    }
    pub fn filter(self: *const Account, a: Allocator, models: []const Model, chat_only: bool) ![]const Model {
        try limits.check(0, models.len, 4096);
        var kept: std.ArrayList(Model) = .empty;
        for (models) |model| {
            if (chat_only and model.type != .chat) continue;
            if (self.allows(model)) try kept.append(a, model);
        }
        return kept.items;
    }
};

pub const Headers = struct {
    @"X-Initiator": enum { user, agent } = .user,
    @"Openai-Intent": Bytes = "conversation-edits",
    @"Copilot-Vision-Request": ?Bytes = null,
};
pub fn headers(history: []const msg.Entry, images: msg.ImageProjection) Headers {
    var result: Headers = .{};
    for (history) |entry| {
        if (entry.hidden or entry.detached_result) continue;
        const m = entry.message;
        result.@"X-Initiator" = switch (m.role) {
            .system => continue,
            .assistant, .toolResult => .agent,
            .user, .custom, .compactionSummary, .branchSummary => .user,
        };
        if (images == .enabled and (m.role == .user or m.role == .toolResult) and m.hasImages()) result.@"Copilot-Vision-Request" = "true";
    }
    return result;
}

pub const Route = struct { api: Api, base_url: Bytes };
pub fn route(a: Allocator, account: *const Account, base_url: Bytes, model: Model) !Route {
    const api = std.meta.stringToEnum(Api, model.api) orelse return error.UnsupportedModelAdapter;
    const classifier = api == .@"openai-decisions" or api == .@"typesafe-system-one";
    if (model.type != (if (classifier) @as(@TypeOf(model.type), .classifier) else .chat)) return error.WrongApiType;
    if (!account.allows(model)) return error.ModelNotAvailable;
    const base = try catalog.baseUrl(base_url);
    return .{ .api = api, .base_url = if (classifier and !std.mem.endsWith(u8, base, "/v1")) try a.print("{s}/v1", .{base}) else base };
}

pub const Conversation = struct {
    history: []const msg.Entry = &.{},
    images: msg.ImageProjection = .enabled,
    output_limit: ?u32 = null,
};
pub const Plan = struct {
    base_url: Bytes,
    api: ?Api = null,
    dynamic_headers: ?Headers = null,
    body: ?Bytes = null,

    pub fn attachBody(self: *Plan, a: Allocator, model: Bytes, body: Bytes, limit: ?u32) !void {
        const protocol = self.api orelse return error.WrongApiType;
        const h = if (self.dynamic_headers) |*dynamic| dynamic else return error.WrongApiType;
        const doc = try wire.parseLimited(a, body, limits.max.record);
        if (!eq(try wire.str(doc, "model") orelse "", model)) return error.WrongModel;
        if (limit) |maximum| {
            const field: Bytes = switch (protocol) {
                .@"openai-completions" => "max_completion_tokens",
                .@"openai-responses" => "max_output_tokens",
                .@"anthropic-messages" => "max_tokens",
                else => return error.WrongApiType,
            };
            const supplied = try wire.number(doc, field) orelse return error.MissingOutputLimit;
            if (supplied == 0 or supplied > maximum) return error.InvalidOutputLimit;
        }
        const input = wire.field(doc, if (protocol == .@"openai-responses") "input" else "messages") orelse return error.InvalidCopilotBody;
        if (input != .array and !(protocol == .@"openai-responses" and input == .string)) return error.InvalidCopilotBody;
        const vision = input == .array and try hasImages(protocol, input);
        if (vision and h.@"Copilot-Vision-Request" == null) return error.UnexpectedImageInput;
        if (!vision) h.@"Copilot-Vision-Request" = null;
        self.body = body;
    }

    fn hasImages(protocol: Api, input: Value) !bool {
        for (input.array.items) |item| {
            const role = try wire.str(item, "role") orelse "";
            const kind = try wire.str(item, "type") orelse "";
            const tool = protocol == .@"openai-responses" and (eq(kind, "function_call_output") or eq(kind, "custom_tool_call_output"));
            if (!tool and !eq(role, "user") and !eq(role, "tool")) continue;
            const content = wire.field(item, if (tool) "output" else "content") orelse continue;
            if (content != .array) continue;
            for (content.array.items) |part| {
                const tag = try wire.str(part, "type") orelse "";
                if (eq(tag, "input_image") or eq(tag, "image_url") or eq(tag, "image")) return true;
                if (eq(tag, "tool_result")) {
                    const results = wire.field(part, "content") orelse continue;
                    if (results != .array) continue;
                    for (results.array.items) |result| if (eq(try wire.str(result, "type") orelse "", "image")) return true;
                }
            }
        }
        return false;
    }
};

/// Resolved by the host for one live authorization, never from the conversation.
pub const Snapshot = struct {
    subject: Bytes,
    domain: Bytes,
    client_id: Bytes,
    base_url: Bytes,
    models: []const Model = &.{},
    metadata: Bytes = "{}",

    pub fn prepare(self: Snapshot, a: Allocator, id: Bytes, purpose: enum { catalog, chat, classifier }, input: Conversation) !Plan {
        const base = try @import("https.zig").base(self.base_url);
        if (purpose == .catalog) return .{ .base_url = base };
        try limits.check(0, self.models.len, 4096);
        const account = try Account.fromMetadata(a, self.metadata);
        var selected: ?Model = null;
        for (self.models) |model| {
            if (!eq(model.id, id)) continue;
            if (purpose == .classifier and model.type != .classifier) continue;
            if (purpose == .chat and model.type != .chat) continue;
            if (selected != null) return error.AmbiguousCopilotModel;
            selected = model;
        }
        const target = try route(a, &account, base, selected orelse return error.ModelNotAvailable);
        return .{
            .base_url = target.base_url,
            .api = target.api,
            .dynamic_headers = if (purpose == .chat) headers(input.history, input.images) else null,
        };
    }
};

test "absent lists, empty lists and picker policy never merge chat and decisions" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const models = [_]Model{
        .{ .id = "shared", .api = "anthropic-messages" },
        .{ .id = "shared", .type = .classifier, .api = "openai-decisions" },
        .{ .id = "disabled", .api = "openai-responses" },
    };
    const missing = try Account.fromMetadata(a, "{}");
    const empty = try Account.fromMetadata(a, "{\"availableModelIds\":[]}");
    const no_classifiers = try Account.fromMetadata(a, "{\"availableClassifierModelIds\":[]}");
    try t.expectEqual(3, (try missing.filter(a, &models, false)).len);
    try t.expectEqual(0, (try empty.filter(a, &models, true)).len);
    try t.expectEqual(1, (try empty.filter(a, &models, false)).len);
    try t.expectEqual(2, (try no_classifiers.filter(a, &models, false)).len);
    try t.expect(!no_classifiers.allows(models[1]));
    const account = try Account.fromCatalog(a,
        \\{"data":[{"id":"shared","model_picker_enabled":true},{"id":"shared","capabilities":{"type":"decisions","supports":{"tool_calls":false}}},{"id":"disabled","model_picker_enabled":true,"policy":{"state":"disabled"}}]}
    , false);
    const url = "https://fixture.invalid";
    try t.expectEqual(2, (try account.filter(a, &models, false)).len);
    try t.expectEqualStrings(url, (try route(a, &account, url ++ "/", models[0])).base_url);
    try t.expectEqualStrings(url ++ "/v1", (try route(a, &account, url ++ "//", models[1])).base_url);
    try t.expectError(error.ModelNotAvailable, route(a, &account, url, models[2]));
    try t.expectError(error.WrongApiType, route(a, &account, url, .{ .id = "shared", .api = "openai-decisions" }));
}

test "initiator follows the final visible turn while vision includes earlier user and tool images" {
    const t = std.testing;
    for ([_]msg.Role{ .user, .toolResult }) |role| {
        var h: msg.History = .{};
        defer h.deinit(t.allocator);
        try t.expect(headers(&.{}, .enabled).@"X-Initiator" == .user);
        _ = try h.append(t.allocator, .{ .role = role, .content = &.{.{ .image = .{ .mimeType = "image/png", .data = "AA==" } }} });
        _ = try h.append(t.allocator, .{ .role = .user });
        _ = try h.append(t.allocator, .{ .role = .system });
        try t.expect(headers(h.entries.items, .enabled).@"X-Initiator" == .user);
        _ = try h.append(t.allocator, .{ .role = .toolResult });
        const dynamic = headers(h.entries.items, .enabled);
        try t.expect(dynamic.@"X-Initiator" == .agent and dynamic.@"Copilot-Vision-Request" != null);
        try t.expect(headers(h.entries.items, .blocked).@"Copilot-Vision-Request" == null);
        h.hide(0);
        try t.expect(headers(h.entries.items, .enabled).@"Copilot-Vision-Request" == null);
    }
}
