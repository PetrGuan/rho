//! Single-owner Zig RPC client. No client loop or child is linked into the CLI.
//! Call step to drive both pipes; finish with close. Only subscribe, unsubscribe
//! and answer may be called from a callback. Borrowed data lasts through that call.
// Pi modes/rpc/{rpc-client,jsonl}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const process = @import("platform/rpc_child.zig");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
pub const Options = process.Options;
pub const Exit = process.Exit;
pub const command_timeout_ms = 30000;
pub const prompt_timeout_ms = 60000;
pub const Failure = enum { timeout, write_failed, output_closed, process_exited, process_unknown, protocol_error, transport_error, stopped };
pub const Response = struct { command: Bytes, success: bool, data: ?Bytes, message: ?Bytes, raw: Bytes };
pub const Outcome = union(enum) { response: Response, failed: Failure };
pub const Handler = struct { ctx: *anyopaque, complete: *const fn (*anyopaque, u64, Outcome) void };
pub const Event = struct { kind: Bytes, raw: Bytes, ui_id: ?Bytes = null };
pub const Listener = struct { ctx: *anyopaque, notify: *const fn (*anyopaque, Event) void };
pub const Disposition = enum { started, handled, queued };
const Subscription = struct { id: u64, listener: Listener };
const Pending = struct {
    id: u64,
    name: [64]u8 = undefined,
    len: usize,
    handler: Handler,
    deadline: i64,
    sent: bool = false,
    fn complete(self: Pending, result: Outcome) void {
        self.handler.complete(self.handler.ctx, self.id, result);
    }
};
const Frame = struct { id: ?u64, bytes: []u8, pos: usize = 0 };
// A []u8 field alone would also accept a JSON array of byte values.
const String = struct {
    text: Bytes,
    pub fn jsonParse(a: Allocator, s: *std.json.Scanner, options: std.json.ParseOptions) !String {
        if (try s.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .text = try std.json.innerParse(Bytes, a, s, options) };
    }
};
const Envelope = struct { type: String, id: wire.Span = .{ .bytes = "" } };
const Reply = struct { id: String, command: String, success: bool, data: wire.Span = .{ .bytes = "" }, @"error": ?String = null };
fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}
fn decode(comptime T: type, a: Allocator, raw: Bytes) !T {
    return std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidRpcRecord;
}
fn ticket(id: Bytes) ?u64 {
    const digits = std.mem.cutPrefix(u8, id, "req_") orelse return null;
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

pub const Client = struct {
    gpa: Allocator,
    child: process.Child,
    reader: wire.Framer,
    serial: u64 = 0,
    pending: std.ArrayList(Pending) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    bytes: usize = 0,
    listeners: std.ArrayList(Subscription) = .empty,
    pumping: bool = false,
    ended: ?Failure = null,
    eof_at: ?i64 = null,
    closed: bool = false,
    can_wait: bool = true,

    /// The caller owns the returned client and must not copy it or reap its child.
    pub fn spawn(gpa: Allocator, options: Options) !Client {
        return .{ .gpa = gpa, .child = try process.Child.spawn(gpa, options), .reader = .{ .kind = .jsonl, .allocator = gpa, .jsonl_limit = limits.max.history } };
    }
    pub fn exitStatus(self: *const Client) ?Exit {
        return self.child.status;
    }
    pub fn pendingCount(self: *const Client) usize {
        return if (self.closed) 0 else self.pending.items.len;
    }
    fn nextId(self: *Client) !u64 {
        self.serial = try std.math.add(u64, self.serial, 1);
        return self.serial;
    }
    fn connected(self: *const Client) !void {
        if (self.closed or self.ended != null or self.eof_at != null or self.child.status != null) return error.Disconnected;
    }
    /// Listener contexts must live through the current dispatch, even if unsubscribed in it.
    pub fn subscribe(self: *Client, listener: Listener) !u64 {
        try self.connected();
        try limits.check(self.listeners.items.len, 1, limits.max.events);
        const id = try self.nextId();
        try self.listeners.append(self.gpa, .{ .id = id, .listener = listener });
        return id;
    }
    pub fn unsubscribe(self: *Client, id: u64) void {
        if (self.closed) return;
        for (self.listeners.items, 0..) |item, i| if (item.id == id) {
            _ = self.listeners.orderedRemove(i);
            return;
        };
    }
    fn enqueue(self: *Client, id: ?u64, data: []u8) !void {
        try limits.check(self.frames.items.len, 1, limits.max.events);
        try limits.check(self.bytes, data.len, limits.max.queued_bytes + 1);
        try self.frames.append(self.gpa, .{ .id = id, .bytes = data });
        self.bytes += data.len;
    }
    fn drop(self: *Client, index: usize) void {
        const f = self.frames.orderedRemove(index);
        self.bytes -= f.bytes.len;
        self.gpa.free(f.bytes);
    }
    /// Queue a JSON-serializable command struct without id. Registration precedes
    /// the first write; an error returned here starts no request and calls no handler.
    pub fn send(self: *Client, command: anytype, handler: Handler, timeout_ms: u32) !u64 {
        try self.connected();
        if (self.pumping) return error.Reentrant;
        if (timeout_ms == 0) return error.InvalidTimeout;
        const deadline = try process.now() + timeout_ms;
        try limits.check(self.pending.items.len, 1, limits.max.events);
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const raw = try wire.encode(a, command);
        try wire.validate(a, raw, limits.max.frame);
        if (raw.len < 2 or raw[0] != '{' or std.mem.findAny(u8, raw, "\r\n") != null) return error.InvalidCommand;
        const meta = try decode(Envelope, a, raw);
        const name = meta.type.text;
        if (name.len == 0 or name.len > 64 or meta.id.bytes.len != 0 or eq(name, "extension_ui_response")) return error.InvalidCommand;
        const id = try self.nextId();
        var p: Pending = .{ .id = id, .len = name.len, .deadline = deadline, .handler = handler };
        @memcpy(p.name[0..p.len], name);
        const bytes = try self.gpa.print("{{\"id\":\"req_{d}\",{s}\n", .{ id, raw[1..] });
        errdefer self.gpa.free(bytes);
        try wire.validate(a, bytes[0 .. bytes.len - 1], limits.max.frame);
        try self.pending.append(self.gpa, p);
        errdefer _ = self.pending.pop();
        try self.enqueue(id, bytes);
        if (eq(name, "prompt") or eq(name, "steer") or eq(name, "follow_up")) self.can_wait = false;
        return id;
    }
    /// Reverse UI confirmations have their own IDs and no command response.
    pub fn answer(self: *Client, ui_id: Bytes, confirmed: ?bool) !void {
        try self.connected();
        if (ui_id.len == 0 or ui_id.len > limits.max.frame or !std.unicode.utf8ValidateSlice(ui_id)) return error.InvalidUiId;
        const raw = try wire.encode(self.gpa, .{ .type = .extension_ui_response, .id = ui_id, .confirmed = confirmed, .cancelled = if (confirmed == null) @as(?bool, true) else null });
        defer self.gpa.free(raw);
        try limits.check(0, raw.len, limits.max.frame);
        const bytes = try std.mem.concat(self.gpa, u8, &.{ raw, "\n" });
        errdefer self.gpa.free(bytes);
        try self.enqueue(null, bytes);
    }
    fn find(self: *Client, id: u64) ?usize {
        for (self.pending.items, 0..) |p, i| if (p.id == id) return i;
        return null;
    }
    fn fail(self: *Client, why: Failure) void {
        if (self.ended != null) return;
        self.ended = why;
        self.child.closeInput();
        self.child.closeOutput();
        while (self.frames.items.len != 0) self.drop(self.frames.items.len - 1);
        while (self.pending.pop()) |p| p.complete(.{ .failed = why });
    }
    fn expire(self: *Client, now: i64) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].deadline > now) {
                i += 1;
                continue;
            }
            const p = self.pending.swapRemove(i);
            var partial = false;
            if (!p.sent) for (self.frames.items, 0..) |frame, k| {
                if (frame.id != p.id) continue;
                partial = frame.pos != 0;
                self.drop(k);
                break;
            };
            p.complete(.{ .failed = .timeout });
            // Never splice another command onto a partial JSON line or resend its prefix.
            if (partial) return self.fail(.write_failed);
        }
    }
    pub fn onFrame(self: *Client, _: Bytes, raw: Bytes) !void {
        if (raw.len == 0 or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidRpcRecord;
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const meta = try decode(Envelope, a, raw);
        const kind = meta.type.text;
        if (eq(kind, "response")) {
            const parsed = try decode(Reply, a, raw);
            const id = ticket(parsed.id.text) orelse return;
            const i = self.find(id) orelse return; // Late or duplicate replies are not events.
            const p = self.pending.items[i];
            if (!p.sent or !eq(parsed.command.text, p.name[0..p.len]) or (!parsed.success and parsed.@"error" == null)) return error.InvalidRpcRecord;
            const overdue = try process.now() >= p.deadline;
            _ = self.pending.swapRemove(i);
            if (overdue) return p.complete(.{ .failed = .timeout });
            p.complete(.{ .response = .{ .command = parsed.command.text, .success = parsed.success, .raw = raw, .message = if (parsed.@"error") |v| v.text else null, .data = if (parsed.data.bytes.len != 0) parsed.data.bytes else null } });
            return;
        }
        if (kind.len == 0) return error.InvalidRpcRecord;
        const ui = if (eq(kind, "extension_ui_request")) (try decode(String, a, meta.id.bytes)).text else null;
        const event: Event = .{ .kind = kind, .raw = raw, .ui_id = ui };
        var snapshot: [limits.max.events]Subscription = undefined;
        const listeners = snapshot[0..self.listeners.items.len];
        @memcpy(listeners, self.listeners.items);
        for (listeners) |sub| sub.listener.notify(sub.listener.ctx, event);
    }
    fn write(self: *Client) !void {
        if (self.frames.items.len == 0 or self.ended != null) return;
        const f = &self.frames.items[0];
        const rest = f.bytes[f.pos..];
        const n = c.write(self.child.input, rest.ptr, rest.len);
        if (n < 0 and (c.errno(n) == .INTR or c.errno(n) == .AGAIN)) return;
        if (n <= 0) return self.drain(if (try self.child.observe()) .process_exited else .write_failed);
        f.pos += @intCast(n);
        if (f.pos == f.bytes.len) {
            if (f.id) |id| self.pending.items[self.find(id).?].sent = true;
            self.drop(0);
        }
    }
    fn read(self: *Client) !bool {
        var buf: [16384]u8 = undefined;
        const n = c.read(self.child.output, &buf, buf.len);
        if (n < 0) {
            if (c.errno(n) == .INTR or c.errno(n) == .AGAIN) return false;
            return error.ReadFailed;
        }
        if (n == 0) {
            self.child.closeOutput();
            self.eof_at = try process.now();
            try self.reader.end(self);
            return false;
        }
        try self.reader.feed(buf[0..@intCast(n)], self);
        return true;
    }
    fn drain(self: *Client, reason: Failure) !void {
        // Keep complete responses already buffered in the pipe. A descendant
        // may keep writing after the peer exits, so never wait for it here.
        for (0..64) |_| {
            if (self.child.output < 0 or !try self.read()) break;
        }
        self.fail(reason);
    }
    fn drive(self: *Client, max_wait_ms: u32) !void {
        const now = try process.now();
        self.expire(now);
        if (self.ended != null) return;
        if (try self.child.observe()) return self.drain(.process_exited);
        var delay: i64 = @min(max_wait_ms, 25);
        for (self.pending.items) |p| delay = @min(delay, p.deadline - now);
        if (self.eof_at) |eof| {
            if (now - eof >= 100) return self.fail(.output_closed);
            delay = @min(delay, 5);
        }
        var fds = [_]c.pollfd{
            .{ .fd = self.child.output, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = if (self.frames.items.len == 0 or self.eof_at != null) -1 else self.child.input, .events = c.POLL.OUT, .revents = 0 },
        };
        const n = c.poll(&fds, 2, @intCast(delay));
        if (n < 0 and c.errno(n) != .INTR) return error.PollFailed;
        if (n > 0 and fds[0].revents != 0) _ = try self.read();
        self.expire(try process.now());
        if (n > 0 and fds[1].revents != 0 and self.eof_at == null) try self.write();
    }
    /// One bounded I/O turn; false means the connection is terminal. Deadlines
    /// are monotonic and include queueing. Only this caller runs callbacks.
    pub fn step(self: *Client, max_wait_ms: u32) !bool {
        if (self.pumping) return error.Reentrant;
        if (self.ended != null) return false;
        self.pumping = true;
        defer self.pumping = false;
        self.drive(max_wait_ms) catch |err| {
            self.fail(switch (err) {
                error.InvalidRpcRecord, error.LimitExceeded => .protocol_error,
                error.ProcessOutcomeUnknown => .process_unknown,
                else => .transport_error,
            });
            return err;
        };
        return self.ended == null;
    }
    /// Reject any pending calls exactly once, release buffers and reap the child.
    pub fn close(self: *Client) !Exit {
        if (self.pumping) return error.Reentrant;
        if (self.closed) return self.child.status orelse error.ProcessOutcomeUnknown;
        self.pumping = true;
        defer self.pumping = false;
        self.closed = true;
        if (self.ended == null) {
            self.ended = .stopped;
            while (self.pending.pop()) |p| p.complete(.{ .failed = .stopped });
        }
        for (self.frames.items) |f| self.gpa.free(f.bytes);
        self.frames.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.listeners.deinit(self.gpa);
        self.reader.deinit();
        return self.child.stop();
    }

    /// Use on a fresh client or after a completed promptAndWait. Unidentified
    /// events cannot safely be attributed across manual prompts or timeouts.
    pub fn promptAndWait(self: *Client, message: Bytes, listener: Listener, timeout_ms: u32) !Disposition {
        try self.connected();
        if (self.pumping) return error.Reentrant;
        if (!self.can_wait or self.pendingCount() != 0) return error.UnattributableRun;
        const deadline = try process.now() + timeout_ms;
        var wait: Wait = .{ .listener = listener, .gpa = self.gpa, .deadline = deadline };
        const sub = try self.subscribe(.{ .ctx = &wait, .notify = Wait.event });
        defer self.unsubscribe(sub);
        _ = try self.send(.{ .type = .prompt, .message = message }, .{ .ctx = &wait, .complete = Wait.complete }, @min(timeout_ms, command_timeout_ms));
        // Keep the stack handler alive until it has received its single outcome.
        while (!wait.answered) _ = try self.step(timeout_ms);
        if (wait.failure) |err| {
            if (err == error.CommandRejected and !wait.started) self.can_wait = true;
            return err;
        }
        const d = wait.disposition.?;
        while (d == .started and !wait.settled) {
            if (self.ended != null) return error.Disconnected;
            const remaining = deadline - try process.now();
            if (remaining <= 0) return error.SettlementTimeout;
            _ = try self.step(@intCast(remaining));
            if (wait.failure) |err| return err;
        }
        self.can_wait = d != .queued;
        return d;
    }
};

const Wait = struct {
    gpa: Allocator,
    listener: Listener,
    deadline: i64,
    answered: bool = false,
    disposition: ?Disposition = null,
    failure: ?anyerror = null,
    started: bool = false,
    settled: bool = false,
    fn event(ctx: *anyopaque, e: Event) void {
        const self: *Wait = @ptrCast(@alignCast(ctx));
        if (self.settled or self.failure != null) return;
        const now = process.now() catch |err| {
            self.failure = err;
            return;
        };
        if (now >= self.deadline) {
            self.failure = error.SettlementTimeout;
            return;
        }
        if (eq(e.kind, "agent_start")) self.started = true;
        if (self.started and eq(e.kind, "agent_settled")) self.settled = true;
        self.listener.notify(self.listener.ctx, e);
    }
    fn complete(ctx: *anyopaque, _: u64, outcome: Outcome) void {
        const self: *Wait = @ptrCast(@alignCast(ctx));
        self.answered = true;
        switch (outcome) {
            .failed => |why| self.failure = switch (why) {
                .timeout => error.CommandTimeout,
                .process_exited => error.ProcessExited,
                .write_failed => error.WriteFailed,
                else => error.Disconnected,
            },
            .response => |value| {
                if (!value.success) {
                    self.failure = error.CommandRejected;
                    return;
                }
                var pool = std.heap.ArenaAllocator.init(self.gpa);
                defer pool.deinit();
                const data = decode(struct { disposition: Disposition }, pool.allocator(), value.data orelse "") catch |err| {
                    self.failure = err;
                    return;
                };
                self.disposition = data.disposition;
            },
        }
    }
};

test "registration and frame allocation succeed or leave no pending callback" {
    const t = std.testing;
    const Sample = struct {
        fn complete(ctx: *anyopaque, _: u64, result: Outcome) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            if (result != .failed or result.failed != .stopped) unreachable;
            count.* += 1;
        }
        fn check(a: Allocator) !void {
            var client: Client = .{ .gpa = a, .child = .{ .pid = -1, .input = -1, .output = -1 }, .reader = .{ .allocator = a, .kind = .jsonl } };
            var count: usize = 0;
            var accepted: usize = 0;
            defer {
                client.child.status = .{ .code = 0 };
                _ = client.close() catch unreachable;
                if (count != accepted or client.pendingCount() != 0) unreachable;
            }
            const handler: Handler = .{ .ctx = &count, .complete = complete };
            _ = try client.send(.{ .type = .get_state }, handler, 100);
            accepted += 1;
            _ = try client.send(.{ .type = .clear_queue }, handler, 100);
            accepted += 1;
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Sample.check, .{});
}

test "client rejects caller IDs, malformed fields, token inheritance and excess requests" {
    const t = std.testing;
    try t.expectError(error.InvalidEnvironment, Client.spawn(t.allocator, .{ .executable = "/no-such-peer", .cwd = "/", .environment = &.{"OSC7577_TOKEN=synthetic"} }));
    try t.expectError(error.BadArgument, Client.spawn(t.allocator, .{ .executable = "/no-such-peer", .cwd = "/", .args = &.{"a\x00b"} }));
    const Counter = struct {
        fn complete(p: *anyopaque, _: u64, _: Outcome) void {
            const count: *usize = @ptrCast(@alignCast(p));
            count.* += 1;
        }
    };
    var count: usize = 0;
    const handler: Handler = .{ .ctx = &count, .complete = Counter.complete };
    var client: Client = .{ .gpa = t.allocator, .child = .{ .pid = -1, .input = -1, .output = -1 }, .reader = .{ .allocator = t.allocator, .kind = .jsonl } };
    defer {
        client.child.status = .{ .code = 0 };
        _ = client.close() catch unreachable;
    }
    try t.expectError(error.InvalidCommand, client.send(.{ .type = .get_state, .id = "caller" }, handler, 100));
    try t.expectError(error.InvalidCommand, client.send(.{ .type = .extension_ui_response }, handler, 100));
    try t.expectError(error.InvalidRpcRecord, client.onFrame("", "{\"type\":[97]}"));
    for (0..limits.max.events) |_| _ = try client.send(.{ .type = .get_state }, handler, 100);
    try t.expectError(error.LimitExceeded, client.send(.{ .type = .get_state }, handler, 100));
    client.expire(std.math.maxInt(i64));
    try t.expectEqual(limits.max.events, count);
    try t.expectEqual(0, client.bytes);
    try t.expectEqual(0, client.pendingCount());
    try t.expect(client.ended == null);
}
