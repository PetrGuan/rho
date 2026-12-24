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
    /// A notification, not a request. Return an empty JSON object on successful delivery.
    initialized,
    discover,
    operation: struct { method: Method, params: Bytes },
};
pub const Config = struct {
    versions: []const Bytes = &.{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" },
    tools: bool = true,
    resources: bool = true,
    prompts: bool = true,

    fn allows(self: Config, method: Method) bool {
        return switch (method) {
            .@"tools/list", .@"tools/call" => self.tools,
            .@"resources/list", .@"resources/templates/list", .@"resources/read" => self.resources,
            .@"prompts/list", .@"prompts/get" => self.prompts,
        };
    }

    fn negotiate(self: Config, a: Allocator, bytes: Bytes, stateful: bool) !Config {
        const doc = try wire.parse(a, bytes);
        if (doc != .object) return error.McpInvalidResponse;
        const version = try wire.str(doc, "protocolVersion");
        if (version) |selected| {
            for (self.versions) |supported| {
                if (std.mem.eql(u8, selected, supported)) break;
            } else return error.McpUnsupportedVersion;
        } else if (stateful) return error.McpUnsupportedVersion;
        const caps = wire.field(doc, "capabilities") orelse return error.McpInvalidResponse;
        if (caps != .object) return error.McpInvalidResponse;
        var allowed = self;
        inline for (.{ "tools", "resources", "prompts" }) |name| {
            const capability = wire.field(caps, name);
            if (capability) |value| if (value != .object) return error.McpInvalidResponse;
            @field(allowed, name) = @field(self, name) and capability != null;
        }
        return allowed;
    }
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
    allowed: Config,
    users: usize = 0,
};

pub const Client = struct {
    gpa: Allocator,
    transport: Transport,
    protocol: Protocol = .auto,
    config: Config = .{},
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

    fn handshake(self: *Client, a: Allocator, channel: Channel, message: Request, stop: Stop, auth_retry: *bool) !Config {
        const reply = try self.exchange(channel, a, message, stop, auth_retry);
        try stop.check();
        return switch (reply) {
            .result => |bytes| try self.config.negotiate(a, bytes, message == .initialize),
            .rejected => return error.McpInitializeRejected,
            .http => |h| return if (h.status == 401 or h.insufficient_scope) error.McpAuthorizationRequired else error.McpHttpFailure,
            .expired => return error.McpSessionExpired,
        };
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
                return .{ .channel = channel, .protocol = .stateless, .allowed = try self.handshake(a, channel, .discover, stop, auth_retry) };
            }
            const allowed = self.handshake(a, channel, .initialize, stop, auth_retry) catch |err| {
                if (mode != .auto or err != error.McpInitializeRejected) return err;
                const discovered = self.handshake(a, channel, .discover, stop, auth_retry) catch |failure| {
                    if (self.transport.kind != .stdio or (failure != error.McpInitializeRejected and failure != error.McpConnectionClosed)) return failure;
                    channel.close(channel.ctx);
                    mode = .stateless;
                    continue;
                };
                return .{ .channel = channel, .protocol = .stateless, .allowed = discovered };
            };
            const ack = try self.exchange(channel, a, .initialized, stop, auth_retry);
            switch (ack) {
                .result => |bytes| if (!std.mem.eql(u8, bytes, "{}")) return error.McpNotificationFailed,
                .expired => return error.McpSessionExpired,
                .rejected => return error.McpNotificationFailed,
                .http => |h| {
                    if (self.transport.kind != .http) return error.McpInvalidResponse;
                    if (h.status == 401 or h.insufficient_scope) return error.McpAuthorizationRequired;
                    if (h.status == 404 and h.session_sent) return error.McpSessionExpired;
                    if (h.status < 200 or h.status >= 300) return error.McpNotificationFailed;
                },
            }
            try stop.check();
            return .{ .channel = channel, .protocol = .handshake, .allowed = allowed };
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
        if (!self.config.allows(method)) return error.McpCapabilityDisabled;
        if (try wire.parse(a, params) != .object) return error.InvalidMcpParams;
        var auth_retry = true;
        for (0..2) |attempt| {
            const instance = self.acquire(stop, &auth_retry) catch |err| {
                if (err == error.McpSessionExpired and attempt == 0) continue;
                return err;
            };
            var retire = false;
            defer self.release(instance, retire);
            if (!instance.allowed.allows(method)) return error.McpCapabilityUnavailable;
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

    /// Return text only; resource URIs are opaque server identifiers, never local paths.
    pub fn readText(self: *Client, a: Allocator, uri: Bytes, cancel: *const Cancel) !tools.Result {
        if (uri.len == 0 or uri.len > 8192 or !std.unicode.utf8ValidateSlice(uri) or std.mem.findAny(u8, uri, "\x00\r\n") != null) return error.InvalidMcpParams;
        const params = try wire.encode(a, .{ .uri = uri });
        const doc = try wire.parse(a, try self.request(a, .@"resources/read", params, cancel));
        const contents = wire.field(doc, "contents") orelse return error.InvalidMcpContent;
        if (contents != .array) return error.InvalidMcpContent;
        try limits.check(0, contents.array.items.len, limits.max.blocks);
        const blocks = try a.alloc(tools.Block, contents.array.items.len);
        for (contents.array.items, blocks) |item, *block| {
            const id = try wire.str(item, "uri") orelse return error.InvalidMcpContent;
            if (!std.mem.eql(u8, id, uri) or wire.field(item, "blob") != null) return error.UnsupportedMcpContent;
            block.* = .{ .text = try wire.str(item, "text") orelse return error.InvalidMcpContent };
        }
        return tools.limit(a, blocks, null);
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
