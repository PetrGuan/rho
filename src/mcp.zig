//! Native MCP connection policy. Transports own framing, request IDs, and bounded I/O.
//! Pi extensions/mcp/runtime.ts and mcp/src/client.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("platform.zig");
const Gate = @import("runtime.zig").Gate;
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const auth = @import("mcp/authorization.zig");
pub const tools = @import("mcp/tools.zig");
pub const Stop = auth.Stop;
pub const Cancel = os.Cancel;
pub const Protocol = enum { auto, handshake, stateless };
pub const Method = enum {
    @"tools/list",
    @"resources/list",
    @"resources/templates/list",
    @"resources/read",
    @"prompts/list",
    @"prompts/get",
    @"tools/call",

    fn readOnly(self: Method) bool {
        return self != .@"tools/call";
    }
};
pub const Request = union(enum) {
    initialize,
    discover,
    operation: struct { method: Method, params: Bytes },
};
pub const Reply = union(enum) {
    result: Bytes,
    rejected,
    expired,
    http: struct { status: u16, session_sent: bool = false, insufficient_scope: bool = false },
};

/// Each exchange must return bytes owned by a, never by the channel. A transport
/// may report .expired only for a definitive pre-execution session rejection.
pub const Channel = struct {
    ctx: *anyopaque,
    send: *const fn (*anyopaque, Allocator, Request, ?Bytes, Stop) anyerror!Reply,
    close: *const fn (*anyopaque) void,
};
pub const Transport = struct {
    kind: enum { http, stdio },
    ctx: *anyopaque,
    open: *const fn (*anyopaque, Protocol, Stop) anyerror!Channel,
};

const Instance = struct {
    channel: Channel,
    protocol: Protocol,
    users: usize = 0,
};

pub const Client = struct {
    gpa: Allocator,
    transport: Transport,
    protocol: Protocol = .auto,
    authorization: ?auth.Provider = null,
    gate: Gate = .{},
    shutdown: os.Cancel = .{},
    closing: bool = false,
    closed: bool = false,
    opening: bool = false,
    active: usize = 0,
    current: ?*Instance = null,

    fn exchange(self: *Client, channel: Channel, a: Allocator, message: Request, stop: Stop, auth_retry: *bool) !Reply {
        try stop.check();
        const provider = self.authorization orelse return channel.send(channel.ctx, a, message, null, stop);
        if (self.transport.kind != .http) return error.InvalidMcpAuthorization;
        var pool = std.heap.ArenaAllocator.init(@import("auth/key.zig").private);
        defer pool.deinit();
        const secret = pool.allocator();
        const grant = try provider.store.get(secret, stop);
        try stop.check();
        const response = try channel.send(channel.ctx, a, message, grant.access, stop);
        if (response != .http) return response;
        if (response.http.insufficient_scope) return error.McpAuthorizationRequired;
        if (response.http.status != 401) return response;
        if (!auth_retry.*) return error.McpAuthorizationRequired;
        auth_retry.* = false;
        const updated = try provider.refresh(secret, grant, stop);
        try stop.check();
        return channel.send(channel.ctx, a, message, updated.access, stop);
    }

    fn handshake(self: *Client, a: Allocator, channel: Channel, message: Request, stop: Stop, auth_retry: *bool) !void {
        const reply = try self.exchange(channel, a, message, stop, auth_retry);
        switch (reply) {
            .result => |bytes| try wire.validate(a, bytes, limits.max.frame),
            .rejected => return error.McpInitializeRejected,
            .http => |h| return if (h.status == 401 or h.insufficient_scope) error.McpAuthorizationRequired else error.McpHttpFailure,
            .expired => return error.McpSessionExpired,
        }
    }
    fn connect(self: *Client, stop: Stop, auth_retry: *bool) !Instance {
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        var mode = self.protocol;
        while (true) {
            try stop.check();
            const channel = try self.transport.open(self.transport.ctx, mode, stop);
            errdefer channel.close(channel.ctx);
            if (mode == .stateless) {
                try self.handshake(a, channel, .discover, stop, auth_retry);
                return .{ .channel = channel, .protocol = .stateless };
            }
            self.handshake(a, channel, .initialize, stop, auth_retry) catch |err| {
                if (mode != .auto or err != error.McpInitializeRejected) return err;
                self.handshake(a, channel, .discover, stop, auth_retry) catch |failure| {
                    if (self.transport.kind != .stdio or (failure != error.McpInitializeRejected and failure != error.McpConnectionClosed)) return failure;
                    channel.close(channel.ctx);
                    mode = .stateless;
                    continue;
                };
                return .{ .channel = channel, .protocol = .stateless };
            };
            return .{ .channel = channel, .protocol = .handshake };
        }
    }
    fn acquire(self: *Client, stop: Stop, auth_retry: *bool) !*Instance {
        self.gate.lock();
        defer self.gate.unlock();
        while (self.opening and !self.closing) try self.gate.waitCancellable(stop.caller);
        try stop.check();
        if (self.current) |instance| {
            instance.users += 1;
            return instance;
        }
        const instance = try self.gpa.create(Instance);
        errdefer self.gpa.destroy(instance);
        self.opening = true;
        self.gate.unlock();
        const opened = self.connect(stop, auth_retry);
        self.gate.lock();
        self.opening = false;
        self.gate.wake();
        instance.* = try opened;
        instance.users = 1;
        self.current = instance;
        return instance;
    }
    fn destroy(self: *Client, instance: *Instance) void {
        instance.channel.close(instance.channel.ctx);
        self.gpa.destroy(instance);
    }
    fn release(self: *Client, instance: *Instance, retire: bool) void {
        self.gate.lock();
        if (retire and self.current == instance) self.current = null;
        instance.users -= 1;
        const unused = instance.users == 0 and self.current != instance;
        self.gate.unlock();
        if (unused) self.destroy(instance);
    }

    /// Only the first attempt can replay. A timeout is not evidence of non-execution.
    pub fn request(self: *Client, a: Allocator, method: Method, params: Bytes, cancel: *const os.Cancel) !Bytes {
        self.gate.lock();
        if (self.closing or self.active >= limits.max.events) {
            const closed = self.closing;
            self.gate.unlock();
            return if (closed) error.McpClosed else error.McpBusy;
        }
        self.active += 1;
        self.gate.unlock();
        defer {
            self.gate.lock();
            self.active -= 1;
            self.gate.wake();
            self.gate.unlock();
        }
        const stop = Stop{ .caller = cancel, .shutdown = &self.shutdown };
        try stop.check();
        if (try wire.parse(a, params) != .object) return error.InvalidMcpParams;
        var auth_retry = true;
        for (0..2) |attempt| {
            const instance = try self.acquire(stop, &auth_retry);
            var retire = false;
            defer self.release(instance, retire);
            const reply = self.exchange(instance.channel, a, .{ .operation = .{ .method = method, .params = params } }, stop, &auth_retry) catch |err| switch (err) {
                error.McpSessionExpired => Reply.expired,
                error.McpConnectionClosed => {
                    retire = true;
                    return err;
                },
                else => return err,
            };
            switch (reply) {
                .result => |result| {
                    try wire.validate(a, result, limits.max.frame);
                    return result;
                },
                .rejected => return error.McpRejected,
                .expired => retire = true,
                .http => |h| {
                    if (self.transport.kind != .http) return error.McpInvalidResponse;
                    if (h.status == 401 or h.insufficient_scope) return error.McpAuthorizationRequired;
                    if (h.status == 404 and h.session_sent and instance.protocol == .handshake) {
                        retire = true;
                    } else {
                        const transient = h.status == 408 or h.status == 429 or (h.status >= 500 and h.status <= 599 and h.status != 501);
                        if (attempt != 0 or !method.readOnly() or !transient) return error.McpHttpFailure;
                        continue;
                    }
                },
            }
            if (attempt != 0) return error.McpSessionExpired;
        }
        unreachable;
    }

    pub fn callTool(self: *Client, a: Allocator, names: *const tools.Names, server: Bytes, id: Bytes, arguments: Bytes, saver: ?tools.Saver, cancel: *const Cancel) !tools.Result {
        const tool = names.tools.get(id) orelse return error.UnknownTool;
        if (!std.mem.eql(u8, server, tool.server)) return error.WrongMcpServer;
        if (try wire.parse(a, arguments) != .object) return error.InvalidMcpParams;
        const params = try wire.encode(a, .{ .name = tool.name, .arguments = wire.Raw{ .bytes = arguments } });
        return tools.parseResult(a, try self.request(a, .@"tools/call", params, cancel), saver);
    }

    /// Stop new work, then drain every lease, including any already answered rotation.
    pub fn close(self: *Client) void {
        self.gate.lock();
        if (self.closing) {
            while (!self.closed) self.gate.wait();
            self.gate.unlock();
            return;
        }
        self.closing = true;
        self.shutdown.stop();
        self.gate.wake();
        while (self.active != 0) self.gate.wait();
        const last = self.current;
        self.current = null;
        self.gate.unlock();
        if (last) |client| self.destroy(client);
        self.gate.lock();
        self.closed = true;
        self.gate.wake();
        self.gate.unlock();
    }
    pub fn deinit(self: *Client) void {
        self.close();
        self.gate.deinit();
    }
};

test {
    _ = tools;
    _ = auth;
    _ = @import("mcp/client_test.zig");
}
