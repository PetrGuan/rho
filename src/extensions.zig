//! Native extension event contract. Pi extensions/runner.ts (MIT, Earendil Inc.).
//! Callbacks run on the owner. Delayed work posts a value and a ticket, never a UI pointer.
const std = @import("std");
const msg = @import("protocol/message.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Ticket = [32]u8;
pub const Source = enum { interactive, rpc, print };
pub const Behavior = enum { steer, followUp };
pub const Input = struct {
    text: Bytes,
    images: []const msg.Block,
    source: Source,
    behavior: ?Behavior = null,
    ticket: Ticket,
};
pub const Action = union(enum) {
    pass,
    handled,
    transform: struct { text: Bytes, images: ?[]const msg.Block = null },
};
pub const Event = enum { input, user_bash };
pub const BashAction = enum { pass, handled, deny };
pub const Handler = struct {
    ctx: ?*anyopaque = null,
    input: ?*const fn (?*anyopaque, Allocator, Input) anyerror!Action = null,
    user_bash: ?*const fn (?*anyopaque, Ticket, Bytes) anyerror!BashAction = null,
};
pub const Notice = union(enum) { failure: Event, status: Bytes };
pub const Runtime = struct {
    handlers: []const Handler = &.{},
    ticket: ?Ticket = null,
    ctx: ?*anyopaque = null,
    notify: ?*const fn (?*anyopaque, Notice) void = null,

    pub fn bind(self: *Runtime) void {
        var bytes: Ticket = undefined;
        std.c.arc4random_buf(&bytes, bytes.len);
        self.ticket = bytes;
    }
    pub fn invalidate(self: *Runtime) void {
        self.ticket = null;
    }
    pub fn current(self: *const Runtime, ticket: Ticket) bool {
        return std.mem.eql(u8, &(self.ticket orelse return false), &ticket);
    }
    pub fn publish(self: *const Runtime, ticket: Ticket, notice: Notice) void {
        if (self.current(ticket)) if (self.notify) |send| send(self.ctx, notice);
    }
    pub fn apply(self: *const Runtime, a: Allocator, original: Input) !?Input {
        if (!self.current(original.ticket)) return error.SessionChanged;
        var value = original;
        for (self.handlers) |handler| {
            const run = handler.input orelse continue;
            const action = run(handler.ctx, a, value) catch |err| switch (err) {
                error.OutOfMemory, error.Aborted => return err,
                else => blk: {
                    self.publish(original.ticket, .{ .failure = .input });
                    break :blk Action.pass;
                },
            };
            if (!self.current(original.ticket)) return error.SessionChanged;
            switch (action) {
                .pass => {},
                .handled => return null,
                .transform => |next| {
                    try limits.check(0, next.text.len, limits.max.frame);
                    if (!std.unicode.utf8ValidateSlice(next.text)) return error.InvalidUtf8;
                    value.text = next.text;
                    if (next.images) |images| {
                        try limits.check(1, images.len, limits.max.blocks);
                        var bytes: usize = 0;
                        for (images) |image| {
                            if (image != .image) return error.InvalidImages;
                            try limits.check(bytes, image.image.data.len, limits.max.frame);
                            bytes += image.image.data.len;
                            _ = try @import("attachments.zig").fromEncoded(a, image.image.data, image.image.mimeType);
                        }
                        value.images = images;
                    }
                },
            }
        }
        return value;
    }

    /// Only an explicit pass returns control to the caller's normal permission checks.
    pub fn userBash(self: *const Runtime, ticket: Ticket, command: Bytes) !bool {
        if (!self.current(ticket)) return error.SessionChanged;
        for (self.handlers) |handler| {
            const run = handler.user_bash orelse continue;
            const action = run(handler.ctx, ticket, command) catch |err| {
                self.publish(ticket, .{ .failure = .user_bash });
                return err;
            };
            if (!self.current(ticket)) return error.SessionChanged;
            switch (action) {
                .pass => {},
                .handled => return true,
                .deny => return error.ShellNotAuthorized,
            }
        }
        return false;
    }
};

test "transforms preserve omitted images, isolate input failures and stop at handled" {
    const t = std.testing;
    const Fake = struct {
        calls: usize = 0,
        notices: usize = 0,
        fn notify(ctx: ?*anyopaque, _: Notice) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.notices += 1;
        }
        fn input(ctx: ?*anyopaque, _: Allocator, event: Input) !Action {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            switch (self.calls) {
                1 => return .{ .transform = .{ .text = "changed" } },
                2 => return error.Example,
                3 => {
                    if (event.images.len != 1 or !std.mem.eql(u8, event.text, "changed") or event.behavior != .followUp) return error.InvalidInput;
                    return .{ .transform = .{ .text = "done", .images = &.{} } };
                },
                4 => return if (event.images.len == 0) .handled else .pass,
                else => return error.UnexpectedCall,
            }
        }
        fn shell(_: ?*anyopaque, _: Ticket, _: Bytes) !BashAction {
            return error.RoutingFailed;
        }
    };
    var fake: Fake = .{};
    const ticket: Ticket = @splat('a');
    const handler = Handler{ .input = Fake.input, .ctx = &fake, .user_bash = Fake.shell };
    var runner: Runtime = .{ .handlers = &.{ handler, handler, handler, handler, handler }, .ticket = ticket, .ctx = &fake, .notify = Fake.notify };
    const event = Input{ .text = "original", .ticket = ticket, .source = .rpc, .behavior = .followUp, .images = &.{.{ .image = .{ .data = "AA==", .mimeType = "image/png" } }} };
    try t.expect(try runner.apply(t.allocator, event) == null);
    try t.expectEqual(4, fake.calls);
    try t.expectError(error.RoutingFailed, runner.userBash(ticket, "pwd"));
    runner.invalidate();
    runner.bind();
    runner.publish(ticket, .{ .status = "late" });
    try t.expectEqual(2, fake.notices);
    try t.expectError(error.SessionChanged, runner.apply(t.allocator, event));
}
