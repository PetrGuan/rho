//! Codex Responses transport boundary. Pi ai/src/api/openai-codex-responses.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const responses = @import("responses.zig");
const Clock = @import("../runtime.zig").Clock;
const Cancel = @import("../platform.zig").Cancel;
const Bytes = []const u8;

pub const Mode = enum { auto, websocket, sse };
pub const Attempt = struct { websocket: bool, continuation: bool };
pub const Wait = struct {
    clock: Clock,
    cancel: *const Cancel,
    deadline: i64,

    pub fn check(self: Wait) !void {
        try self.cancel.check();
        if (self.clock.now() >= self.deadline) return error.TransportTimeout;
    }
};
pub const Reader = struct {
    ctx: *anyopaque,
    /// One complete WebSocket message or an arbitrary SSE chunk, borrowed until the next read.
    next: *const fn (*anyopaque, Wait) anyerror!?Bytes,
    close: *const fn (*anyopaque) void,
};
pub const Transport = struct {
    ctx: *anyopaque,
    /// An unsuccessful open must release any partially opened connection itself.
    open: *const fn (*anyopaque, Attempt, Wait) anyerror!Reader,
};
pub const Listener = struct {
    ctx: *anyopaque,
    start: ?*const fn (*anyopaque) anyerror!void = null,
    event: ?*const fn (*anyopaque, Bytes) anyerror!void = null,
};
pub const Options = struct {
    model: Bytes,
    route_key: ?Bytes = null,
    mode: Mode = .auto,
    continuation: bool = false,
    grammar: []const responses.Grammar = &.{},
    connect_ms: u32 = 10000,
    idle_ms: u32 = 60000,
    clock: Clock = .{},
    cancel: *const Cancel = &.{},
    listener: ?Listener = null,

    fn wait(self: Options, ms: u32) Wait {
        return .{ .clock = self.clock, .cancel = self.cancel, .deadline = self.clock.now() +| ms };
    }
};
pub const Result = struct { message: msg.Message, end_turn: ?bool, requests: u32 };

fn transportFailure(err: anyerror) bool {
    return switch (err) {
        error.TransportTimeout, error.TransportDisconnected, error.WebSocketUnavailable => true,
        else => false,
    };
}
const Rejection = enum { limit, lost };
fn rejection(raw: Bytes) !?Rejection {
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch.deinit();
    const value = try wire.parse(scratch.allocator(), raw);
    const tag = try wire.str(value, "type") orelse return error.InvalidResponseEvent;
    const body = if (std.mem.eql(u8, tag, "response.failed"))
        wire.field(value, "response") orelse return null
    else if (std.mem.eql(u8, tag, "error")) value else return null;
    const code = try wire.str(wire.field(body, "error") orelse body, "code") orelse return null;
    if (std.mem.eql(u8, code, "websocket_connection_limit_reached")) return .limit;
    if (std.mem.eql(u8, code, "previous_response_not_found")) return .lost;
    return null;
}

const Stream = struct {
    options: Options,
    decoder: responses.Decoder,
    attempt: Attempt,
    started: bool = false,
    retry: ?anyerror = null,

    fn deliver(self: *Stream, raw: Bytes) !void {
        try self.options.cancel.check();
        if (!self.started and self.attempt.websocket) {
            if (try rejection(raw)) |kind| {
                const err: anyerror = if (kind == .limit) error.ConnectionLimit else error.PreviousResponseNotFound;
                self.retry = err;
                return err;
            }
        }
        // Seal the transport before calling user code, even if a callback throws
        // an error with exactly the same name as a retryable transport failure.
        const first = !self.started;
        self.started = true;
        if (self.options.listener) |listener| {
            if (first) if (listener.start) |start| try start(listener.ctx);
            try self.options.cancel.check();
            if (listener.event) |event| try event(listener.ctx, raw);
            try self.options.cancel.check();
        }
        _ = try self.decoder.feed(raw);
    }
    pub fn onFrame(self: *Stream, _: Bytes, data: Bytes) !void {
        if (data.len == 0) return;
        if (std.mem.eql(u8, data, "[DONE]")) return error.MissingTerminalResponse;
        try self.deliver(data);
        if (self.decoder.terminal != null) return error.TerminalReceived;
    }
    fn failure(self: *Stream, err: anyerror) anyerror {
        if (!self.started and self.attempt.websocket and transportFailure(err)) self.retry = err;
        return err;
    }
    fn consume(self: *Stream, transport: Transport) !msg.Message {
        const opening = self.options.wait(self.options.connect_ms);
        try opening.check();
        const reader = transport.open(transport.ctx, self.attempt, opening) catch |err| return self.failure(err);
        defer reader.close(reader.ctx);
        opening.check() catch |err| return self.failure(err);
        var framer: wire.Framer = .{ .kind = .sse, .allocator = std.heap.c_allocator };
        defer framer.deinit();
        var wait = self.options.wait(self.options.idle_ms);
        while (self.decoder.terminal == null) {
            wait.check() catch |err| return self.failure(err);
            const chunk = reader.next(reader.ctx, wait) catch |err| return self.failure(err);
            wait.check() catch |err| return self.failure(err);
            if (chunk) |bytes| {
                const previous = self.decoder.events;
                if (self.attempt.websocket) {
                    try self.deliver(bytes);
                } else {
                    framer.feed(bytes, self) catch |err| {
                        if (self.decoder.terminal == null) return err;
                    };
                }
                if (self.decoder.events != previous) wait = self.options.wait(self.options.idle_ms);
            } else {
                if (!self.attempt.websocket) framer.end(self) catch |err| {
                    if (self.decoder.terminal == null) return err;
                };
                if (!self.started and self.attempt.websocket) return self.failure(error.TransportDisconnected);
                break;
            }
        }
        try self.options.cancel.check();
        return self.decoder.finish();
    }
};

/// Only pre-delivery failures may open another transport. The host sends the
/// full input when continuation is false and never infers it from a prior socket.
pub fn run(arena: std.mem.Allocator, options: Options, transport: Transport) !Result {
    var attempt: Attempt = .{ .websocket = options.mode != .sse, .continuation = options.mode != .sse and options.continuation };
    var limit_retried = false;
    var requests: u32 = 0;
    while (true) {
        try options.cancel.check();
        var stream = Stream{
            .options = options,
            .attempt = attempt,
            .decoder = .{ .arena = arena, .options = .{ .model = options.model, .provider = "openai-codex", .api = "openai-codex-responses", .codex = true, .grammar = options.grammar, .route_key = options.route_key } },
        };
        requests += 1;
        const message = stream.consume(transport) catch |err| {
            try options.cancel.check();
            if (stream.started or stream.retry == null) return err;
            if (err == error.ConnectionLimit and !limit_retried) {
                limit_retried = true;
                continue;
            }
            if (err == error.PreviousResponseNotFound and attempt.continuation) {
                attempt.continuation = false;
                continue;
            }
            if (options.mode != .auto or !attempt.websocket or !transportFailure(err)) return err;
            attempt = .{ .websocket = false, .continuation = false };
            continue;
        };
        return .{ .message = message, .end_turn = stream.decoder.end_turn, .requests = requests };
    }
}
