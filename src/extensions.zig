//! Native extension event contract. Pi extensions/runner.ts (MIT, Earendil Inc.).
//! Callbacks run on the owner. Delayed work posts a value and a ticket, never a UI pointer.
const std = @import("std");
const msg = @import("protocol/message.zig");
const limits = @import("limits.zig");
const tools = @import("tools/runner.zig");
const wire = @import("protocol/wire.zig");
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
pub const Change = enum { new_session, switch_session, fork };
pub const Headers = std.StringHashMapUnmanaged(Bytes);
pub const Draft = struct {
    text: Bytes = "",
    again: bool = false,

    fn valid(self: Draft) bool {
        return self.text.len <= limits.max.frame and std.unicode.utf8ValidateSlice(self.text);
    }
};
pub const Handler = struct {
    ctx: ?*anyopaque = null,
    input: ?*const fn (?*anyopaque, Allocator, Input) anyerror!Action = null,
    user_bash: ?*const fn (?*anyopaque, Ticket, Bytes) anyerror!BashAction = null,
    before_session: ?*const fn (?*anyopaque, Ticket, Change) anyerror!bool = null,
    headers: ?*const fn (?*anyopaque, Ticket, Allocator, *Headers) anyerror!void = null,
    boundary: ?*const fn (?*anyopaque, Ticket, Allocator, Draft, bool) anyerror!Draft = null,
};

pub const Factory = struct {
    ctx: ?*anyopaque = null,
    init: *const fn (?*anyopaque, Allocator, Bytes) anyerror!Registration,
};
pub const Registration = struct {
    handlers: []const Handler = &.{},
    registry: []const tools.Tool = &.{},

    /// Build a complete generation privately. No live callbacks or tools change on failure.
    fn load(base: Registration, arena: Allocator, cwd: Bytes, factories: []const Factory) !Registration {
        try limits.check(0, factories.len, limits.max.events);
        var handlers: std.ArrayList(Handler) = .empty;
        var registry: std.ArrayList(tools.Tool) = .empty;
        var bytes: usize = 0;
        try handlers.appendSlice(arena, base.handlers);
        try registry.appendSlice(arena, base.registry);
        for (factories) |factory| {
            const part = factory.init(factory.ctx, arena, cwd) catch |err| switch (err) {
                error.OutOfMemory, error.Aborted => return err,
                else => return error.ExtensionLoadFailed,
            };
            try limits.check(handlers.items.len, part.handlers.len, limits.max.events);
            try limits.check(registry.items.len, part.registry.len, limits.max.blocks);
            try handlers.appendSlice(arena, part.handlers);
            for (part.registry) |tool| {
                const d = tool.declaration;
                if (d.name.len == 0 or d.name.len > 64 or std.meta.stringToEnum(@import("cli.zig").Tool, d.name) != null) return error.InvalidToolName;
                for (d.name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidToolName;
                for (registry.items) |prior| if (std.mem.eql(u8, prior.declaration.name, d.name)) return error.DuplicateTool;
                try limits.check(bytes, d.description.len, limits.max.frame);
                bytes += d.description.len;
                try limits.check(bytes, d.parameters.bytes.len, limits.max.frame);
                bytes += d.parameters.bytes.len;
                if (!std.unicode.utf8ValidateSlice(d.description)) return error.InvalidUtf8;
                const schema = try wire.parse(arena, d.parameters.bytes);
                try @import("tools/schema.zig").admit(schema);
                try registry.append(arena, tool);
            }
        }
        return .{ .handlers = handlers.items, .registry = registry.items };
    }
};

pub const Generation = struct {
    registration: Registration = .{},
    pool: ?*std.heap.ArenaAllocator = null,

    pub fn init(gpa: Allocator, base: Registration, cwd: Bytes, factories: []const Factory) !Generation {
        if (factories.len == 0) return .{ .registration = base };
        const pool = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(pool);
        pool.* = .init(gpa);
        errdefer pool.deinit();
        return .{ .pool = pool, .registration = try base.load(pool.allocator(), cwd, factories) };
    }
    pub fn checkSystem(self: Generation, gpa: Allocator, system: Bytes) !void {
        if (self.pool == null) return;
        const declarations = try gpa.alloc(msg.Declaration, self.registration.registry.len);
        defer gpa.free(declarations);
        for (self.registration.registry, declarations) |tool, *d| d.* = tool.declaration;
        _ = try wire.frameCost(gpa, @import("protocol/events.zig").Event{
            .type = .message_start,
            .message = .{ .role = .system, .content = &.{.{ .text = system }}, .timestamp = std.math.maxInt(i64), .toolsAdded = declarations },
        });
    }
    pub fn checkDelta(self: Generation, gpa: Allocator, history: []const msg.Entry, binding: tools.Binding) !void {
        if (self.pool == null or history.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var declarations: std.ArrayList(msg.Declaration) = .empty;
        for (self.registration.registry) |tool| {
            tool.checkAccess(binding) catch continue;
            try declarations.append(a, tool.declaration);
        }
        var pending: std.ArrayList(msg.Message) = .empty;
        try msg.declare(a, history, &pending, declarations.items);
        for (pending.items) |*message| {
            message.timestamp = std.math.maxInt(i64);
            _ = try wire.frameCost(gpa, @import("protocol/events.zig").Event{ .type = .message_start, .message = message.* });
        }
    }
    pub fn deinit(self: *Generation, gpa: Allocator) void {
        if (self.pool) |pool| {
            pool.deinit();
            gpa.destroy(pool);
        }
        self.* = .{};
    }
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
    pub fn allowChange(self: *const Runtime, change: Change) !bool {
        const ticket = self.ticket orelse return error.SessionChanged;
        for (self.handlers) |handler| {
            const run = handler.before_session orelse continue;
            const allowed = run(handler.ctx, ticket, change) catch |err| switch (err) {
                error.OutOfMemory, error.Aborted => return err,
                else => return error.ExtensionChangeFailed,
            };
            if (!self.current(ticket)) return error.SessionChanged;
            if (!allowed) return false;
        }
        return true;
    }

    /// Host-owned, request-local metadata. Discard the map on failure, before adding credentials.
    pub fn requestHeaders(self: *const Runtime, ticket: Ticket, arena: Allocator, headers: *Headers) !void {
        if (!self.current(ticket)) return error.SessionChanged;
        for (self.handlers) |handler| {
            const run = handler.headers orelse continue;
            try run(handler.ctx, ticket, arena, headers);
            if (!self.current(ticket)) return error.SessionChanged;
        }
    }

    pub fn boundary(self: *const Runtime, ticket: Ticket, arena: Allocator, initial: Draft) !Draft {
        if (!self.current(ticket)) return error.SessionChanged;
        var draft = initial;
        for (self.handlers) |handler| {
            const run = handler.boundary orelse continue;
            draft = try run(handler.ctx, ticket, arena, draft, draft.valid());
            if (!self.current(ticket)) return error.SessionChanged;
        }
        return if (draft.valid()) draft else .{};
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

test "a failed factory or duplicate tool cannot publish a partial generation" {
    const t = std.testing;
    const Host = struct {
        fn init(_: ?*anyopaque, a: Allocator, cwd: Bytes) !Registration {
            if (!std.mem.eql(u8, cwd, "/work")) return error.UnexpectedProject;
            const list = try a.dupe(tools.Tool, &.{tools.read});
            list[0].declaration.name = "inspect";
            return .{ .handlers = &.{.{ .before_session = cancel }}, .registry = list };
        }
        fn cancel(_: ?*anyopaque, _: Ticket, change: Change) !bool {
            return change != .fork;
        }
        fn fail(_: ?*anyopaque, _: Allocator, _: Bytes) !Registration {
            return error.WriteFailed;
        }
    };
    const base = Registration{ .registry = &.{tools.read} };
    const good = Factory{ .init = Host.init };
    try t.expectError(error.ExtensionLoadFailed, Generation.init(t.allocator, base, "/work", &.{ good, .{ .init = Host.fail } }));
    try t.expectError(error.DuplicateTool, Generation.init(t.allocator, base, "/work", &.{ good, good }));
    var next = try Generation.init(t.allocator, base, "/work", &.{good});
    defer next.deinit(t.allocator);
    try t.expectEqual(2, next.registration.registry.len);
    try next.checkSystem(t.allocator, "system");
    var runtime = Runtime{ .handlers = next.registration.handlers };
    runtime.bind();
    try t.expect(!try runtime.allowChange(.fork));
    try t.expect(try runtime.allowChange(.new_session));
    runtime.invalidate();
    try t.expectError(error.SessionChanged, runtime.allowChange(.new_session));
}

test "boundary previews can repair invalid text; request metadata is shared only within a request" {
    const t = std.testing;
    const Host = struct {
        fn edit(_: ?*anyopaque, _: Ticket, _: Allocator, _: Draft, valid: bool) !Draft {
            return .{ .text = if (valid) "\xff" else "fixed", .again = true };
        }
        fn headers(_: ?*anyopaque, _: Ticket, a: Allocator, values: *Headers) !void {
            try values.put(a, "x-order", if (values.contains("x-order")) "second" else "first");
        }
    };
    const h = Handler{ .boundary = Host.edit, .headers = Host.headers };
    var runtime = Runtime{ .handlers = &.{ h, h } };
    runtime.bind();
    const ticket = runtime.ticket.?;
    var metadata: Headers = .empty;
    defer metadata.deinit(t.allocator);
    try runtime.requestHeaders(ticket, t.allocator, &metadata);
    try t.expectEqualStrings("second", metadata.get("x-order").?);
    try t.expectEqualStrings("fixed", (try runtime.boundary(ticket, t.allocator, .{})).text);
    runtime.handlers = &.{h};
    const discarded = try runtime.boundary(ticket, t.allocator, .{});
    try t.expect(!discarded.again and discarded.text.len == 0);
    runtime.bind();
    try t.expectError(error.SessionChanged, runtime.requestHeaders(ticket, t.allocator, &metadata));
}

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
