//! Desktop HTTPS dispatch, not a Workers binding.
//! Pi ai/src/providers/cloudflare-stream.ts (MIT, Earendil Inc.).
const std = @import("std");
const https = @import("https.zig");
const limits = @import("../limits.zig");
const Cancel = @import("../platform.zig").Cancel;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eq = @import("replay_common.zig").eq;

pub const Environment = struct {
    account_id: ?Bytes = null,
    gateway_id: ?Bytes = null,
};
pub const Model = struct {
    base_url: Bytes,
    api: enum { chat, classifier },
};
pub const Request = struct {
    method: @FieldType(https.Request, "method"),
    /// Already escaped origin-relative suffix, including any query.
    target: Bytes,
    body: Bytes = "",
    content_type: ?Bytes = null,
};

fn identifier(value: ?Bytes) !Bytes {
    const id = value orelse return error.MissingCloudflareVariable;
    if (id.len == 0) return error.MissingCloudflareVariable;
    if (id.len > 256) return error.InvalidCloudflareVariable;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidCloudflareVariable;
    return id;
}

pub fn resolve(a: Allocator, model: Model, env: Environment) !Model {
    const template = std.mem.trimEnd(u8, model.base_url, "/");
    try limits.check(0, model.base_url.len, 8192);
    const rest = std.mem.cutPrefix(u8, template, "https://") orelse return error.InvalidCloudflareEndpoint;
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    const host = rest[0..slash];
    if (!std.ascii.eqlIgnoreCase(host, "gateway.ai.cloudflare.com") and !std.ascii.eqlIgnoreCase(host, "api.cloudflare.com")) return error.InvalidCloudflareEndpoint;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, template[0 .. "https://".len + slash]);
    var segments = std.mem.splitScalar(u8, rest[slash..], '/');
    _ = segments.next();
    while (segments.next()) |segment| {
        const value = if (eq(segment, "{CLOUDFLARE_ACCOUNT_ID}"))
            try identifier(env.account_id)
        else if (eq(segment, "{CLOUDFLARE_GATEWAY_ID}"))
            try identifier(env.gateway_id)
        else if (std.mem.findAny(u8, segment, "{}") != null)
            return error.UnknownCloudflareVariable
        else
            segment;
        try limits.append(a, &out, "/", 8192);
        try limits.append(a, &out, value, 8192);
    }
    return .{ .base_url = try https.base(out.items), .api = model.api };
}

/// The caller owns the returned reader and must close it even on cancellation.
pub fn dispatch(a: Allocator, model: Model, env: Environment, request: Request, transport: https.Transport, cancel: *const Cancel) !https.Reader {
    try cancel.check();
    const route = try resolve(a, model, env);
    try limits.check(0, request.target.len, 8192);
    try limits.check(0, request.body.len, limits.max.record);
    if (!std.mem.startsWith(u8, request.target, "/") or std.mem.startsWith(u8, request.target, "//") or
        std.mem.findAny(u8, request.target, "\\#{}") != null) return error.InvalidCloudflareTarget;
    for (request.target) |ch| if (ch <= 32 or ch == 127) return error.InvalidCloudflareTarget;
    if (request.content_type) |mime| for (mime) |ch| if (ch < 32 or ch == 127) return error.InvalidContentType;
    const url = try std.mem.concat(a, u8, &.{ route.base_url, request.target });
    try cancel.check();
    return transport.open(transport.ctx, .{
        .url = url,
        .method = request.method,
        .body = request.body,
        .content_type = request.content_type,
    }, cancel);
}

test "resolve before dispatch, never re-encode target, payload or returned chunks" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Fake = struct {
        calls: usize = 0,
        reads: usize = 0,
        closed: bool = false,
        fn open(ctx: *anyopaque, request: https.Request, _: *const Cancel) !https.Reader {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.calls += 1;
            try t.expectEqualStrings("https://gateway.ai.cloudflare.com/v1/acct/gw/openai/chat?x=a%2Fb&x=+", request.url);
            try t.expect(request.method == .POST and eq(request.body, "\x00\xff{}"));
            return .{ .ctx = ctx, .next = next, .close = close };
        }
        fn next(ctx: *anyopaque, _: *const Cancel) !?Bytes {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            defer f.reads += 1;
            return switch (f.reads) {
                0 => "\xe4",
                1 => "\xb8\xad",
                else => null,
            };
        }
        fn close(ctx: *anyopaque) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.closed = true;
        }
    };
    var f = Fake{};
    const transport = https.Transport{ .ctx = &f, .open = Fake.open };
    const url = "https://gateway.ai.cloudflare.com/v1/{CLOUDFLARE_ACCOUNT_ID}/{CLOUDFLARE_GATEWAY_ID}/openai/";
    const model = Model{ .base_url = url, .api = .chat };
    const request = Request{ .method = .POST, .target = "/chat?x=a%2Fb&x=+", .body = "\x00\xff{}" };
    try t.expectError(error.MissingCloudflareVariable, dispatch(a, model, .{ .account_id = "acct" }, request, transport, &.{}));
    try t.expectError(error.InvalidCloudflareVariable, dispatch(a, model, .{ .account_id = "../", .gateway_id = "gw" }, request, transport, &.{}));
    try t.expectError(error.InvalidCloudflareEndpoint, dispatch(a, .{ .base_url = "http://api.cloudflare.com", .api = .classifier }, .{}, request, transport, &.{}));
    try t.expectEqual(0, f.calls);
    {
        const reader = try dispatch(a, model, .{ .account_id = "acct", .gateway_id = "gw" }, request, transport, &.{});
        defer reader.close(reader.ctx);
        try t.expectEqualStrings("\xe4", (try reader.next(reader.ctx, &.{})).?);
        try t.expectEqualStrings("\xb8\xad", (try reader.next(reader.ctx, &.{})).?);
    }
    try t.expect(f.closed and f.calls == 1 and eq(url, model.base_url));
}
