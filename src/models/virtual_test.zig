const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const request = @import("../providers/request.zig");
const chat = @import("../providers/chat.zig");
const routing = @import("virtual.zig");
const Session = @import("../session.zig").Session;
const prompt: msg.Message = .{ .role = .user, .content = &.{.{ .text = "question" }} };

const Fake = struct {
    checks: usize = 0,
    keys: usize = 0,
    sent: usize = 0,
    deny: bool = false,

    fn get(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn pick(_: *anyopaque, _: std.mem.Allocator, q: routing.Query) !routing.Decision {
        try t.expect(q.selected.virtual and q.reason == .user);
        return .{ .id = "child", .thinking = .max, .state = .{ .bytes = "{\"version\":1}" } };
    }
    fn physical(model: chat.Model) !void {
        try t.expect(!model.virtual and model.images == .blocked);
        try t.expectEqualStrings("child", model.id);
        try t.expectEqualStrings("low", model.thinking);
    }
    fn check(ctx: *anyopaque, model: chat.Model, _: *const os.Cancel) !void {
        try physical(model);
        const self = get(ctx);
        self.checks += 1;
        if (self.deny) return error.NotAvailable;
    }
    fn key(ctx: *anyopaque, model: chat.Model, _: *const os.Cancel) !?request.Grant {
        try physical(model);
        get(ctx).keys += 1;
        return null;
    }
    fn send(ctx: *anyopaque, r: request.Request, d: *chat.Decoder) !?msg.Message {
        try physical(d.model);
        const self = get(ctx);
        self.sent += 1;
        try t.expect(std.mem.find(u8, r.body, "\"model\":\"child\"") != null);
        try t.expect(std.mem.find(u8, r.body, "version") == null);
        return .{ .role = .assistant, .model = "service-alias", .stopReason = .stop };
    }
};

test "only the physical target reaches preflight, key resolution and direct provider replies" {
    var peer = Fake{};
    const router: routing.Router = .{ .ctx = &peer, .id = "auto", .targets = &.{.{ .id = "child", .contextWindow = 2000, .maxThinking = .low, .images = false }}, .route = Fake.pick };
    var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "instructions", .registry = &.{}, .router = &router, .model = .{ .id = "auto", .virtual = true, .thinking = "high" }, .provider = .{ .ctx = &peer, .check = Fake.check, .credential = Fake.key, .send = Fake.send } };
    defer s.deinit();
    const answer = try s.prompt(prompt);
    try t.expectEqualStrings("child", answer.model.?);
    try t.expectEqualStrings("service-alias", answer.responseModel.?);
    try t.expectEqualStrings("low", answer.thinkingLevel.?);
    try t.expectEqualStrings("high", s.model.thinking);
    peer.deny = true;
    const denied = try s.prompt(prompt);
    try t.expectEqualStrings("PhysicalModelUnavailable", denied.errorMessage.?);
    try t.expectEqualStrings(routing.api, denied.api.?);
    try t.expect(denied.usage == null and peer.checks == 2 and peer.keys == 1 and peer.sent == 1);
    s.model.virtual = false;
    try t.expectError(error.UnroutedVirtualModel, s.prompt(prompt));
    try t.expect(peer.checks == 2 and peer.sent == 1);
}
