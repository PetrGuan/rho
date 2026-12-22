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
pub const Listener = struct { ctx: *anyopaque, notify: *const fn (*anyopaque, Event) void, rejected: ?*const fn (*anyopaque, Bytes) void = null };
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
const Reserve = enum { none, abort, ui };
const control_bytes = 8192;
const Frame = struct { id: ?u64, bytes: []u8, pos: usize = 0, reserve: Reserve };

// Bound the encoded size (including JSON escapes and our ID) during serialization,
// without preallocating eight MiB for every small query.
const Builder = struct {
    gpa: Allocator,
    writer: std.Io.Writer,
    data: std.ArrayList(u8) = .empty,
    failure: anyerror = error.InvalidCommand,
    fn append(self: *Builder, data: Bytes) std.Io.Writer.Error!void {
        limits.append(self.gpa, &self.data, data, limits.max.frame) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
    }
    fn drain(w: *std.Io.Writer, data: []const Bytes, splat: usize) std.Io.Writer.Error!usize {
        const self: *Builder = @fieldParentPtr("writer", w);
        try self.append(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data, 0..) |part, i| {
            const count = if (i + 1 == data.len) splat else 1;
            if (part.len == 0) continue;
            for (0..count) |_| try self.append(part);
            n += part.len * count;
        }
        return n;
    }
    fn encode(gpa: Allocator, prefix: Bytes, v: anytype) ![]u8 {
        var buf: [4096]u8 = undefined;
        var self: Builder = .{ .gpa = gpa, .writer = .{ .buffer = &buf, .vtable = &.{ .drain = drain } } };
        defer self.data.deinit(gpa);
        try self.data.appendSlice(gpa, prefix);
        std.json.Stringify.value(v, .{ .emit_null_optional_fields = false }, &self.writer) catch return self.failure;
        self.writer.flush() catch return self.failure;
        try self.data.append(gpa, '\n');
        return self.data.toOwnedSlice(gpa);
    }
};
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
    write_failed_at: ?i64 = null,
    partial_eof: bool = false,
    eof_at: ?i64 = null,
    closed: bool = false,
    can_wait: bool = true,

    /// The caller owns the returned client and must not copy it or reap its child.
    pub fn spawn(gpa: Allocator, options: Options) !Client {
        // Use the CLI parser: --mode can also be the literal value of another flag.
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        for (options.args) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.BadArgument;
        const args = try @import("cli.zig").parse(pool.allocator(), options.args);
        if ((args.selected != null and args.selected != .rpc) or args.show_help or args.show_version or args.list_models != null or args.refresh_models or args.auth != null or args.context_edit != null or args.export_name != null or args.management != null or args.messages.items.len != 0 or args.files.items.len != 0 or (args.session != null and (args.session.? == .list or args.session.? == .import))) return error.InvalidRpcArguments;
        try args.resolveFlags(&.{});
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
        if (self.closed or self.ended != null or self.write_failed_at != null or self.eof_at != null or self.child.status != null) return error.Disconnected;
        if (self.partialDeadline()) |deadline| if (try process.now() >= deadline) return error.Disconnected;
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
    fn enqueue(self: *Client, id: ?u64, data: []u8, kind: Reserve) !void {
        // One small abort and one UI response can always join a full ordinary FIFO.
        var reserve = if (data.len <= control_bytes) kind else Reserve.none;
        var count = self.frames.items.len;
        var used = self.bytes;
        for (self.frames.items) |f| if (f.reserve != .none) {
            count -= 1;
            used -= f.bytes.len;
            if (f.reserve == kind) reserve = .none;
        };
        if (reserve == .none) {
            try limits.check(count, 1, limits.max.events);
            try limits.check(used, data.len, limits.max.queued_bytes + 1);
        }
        try self.frames.append(self.gpa, .{ .id = id, .bytes = data, .reserve = reserve });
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
        try limits.check(self.pending.items.len, 1, limits.max.events + 1);
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const id = try self.nextId();
        var buf: [48]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&buf, "{{\"id\":\"req_{d}\"", .{id});
        const bytes = try Builder.encode(self.gpa, prefix, command);
        errdefer self.gpa.free(bytes);
        const raw = bytes[prefix.len .. bytes.len - 1];
        if (raw.len < 2 or raw[0] != '{' or std.mem.findAny(u8, raw, "\r\n") != null) return error.InvalidCommand;
        const meta = try decode(Envelope, a, raw);
        const name = meta.type.text;
        if (name.len == 0 or name.len > 64 or meta.id.bytes.len != 0 or eq(name, "extension_ui_response")) return error.InvalidCommand;
        const abort = eq(name, "abort") and bytes.len <= control_bytes;
        if (!abort and self.pending.items.len >= limits.max.events) return error.LimitExceeded;
        var p: Pending = .{ .id = id, .len = name.len, .deadline = deadline, .handler = handler };
        @memcpy(p.name[0..p.len], name);
        bytes[prefix.len] = ',';
        try wire.validate(a, bytes[0 .. bytes.len - 1], limits.max.frame);
        try self.pending.append(self.gpa, p);
        errdefer _ = self.pending.pop();
        try self.enqueue(id, bytes, if (abort) .abort else .none);
        if (eq(name, "prompt") or eq(name, "steer") or eq(name, "follow_up")) self.can_wait = false;
        return id;
    }
    /// Reverse UI confirmations have their own IDs and no command response.
    pub fn answer(self: *Client, ui_id: Bytes, confirmed: ?bool) !void {
        try self.connected();
        if (ui_id.len == 0 or ui_id.len > limits.max.frame or !std.unicode.utf8ValidateSlice(ui_id)) return error.InvalidUiId;
        const bytes = try Builder.encode(self.gpa, "", .{ .type = .extension_ui_response, .id = ui_id, .confirmed = confirmed, .cancelled = if (confirmed == null) @as(?bool, true) else null });
        errdefer self.gpa.free(bytes);
        try self.enqueue(null, bytes, .ui);
    }
    fn find(self: *const Client, id: u64) ?usize {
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
    fn stopWriting(self: *Client, now: i64) void {
        self.write_failed_at = now;
        self.child.closeInput();
        while (self.frames.items.len != 0) self.drop(self.frames.items.len - 1);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].sent) {
                i += 1;
                continue;
            }
            const p = self.pending.swapRemove(i);
            p.complete(.{ .failed = if (now >= p.deadline) .timeout else .write_failed });
        }
    }
    // Only the FIFO head may have a partially written command. Its deadline
    // determines whether any callback may still enqueue a reply, regardless of waiter order.
    fn partialDeadline(self: *const Client) ?i64 {
        if (self.frames.items.len == 0 or self.frames.items[0].pos == 0) return null;
        const id = self.frames.items[0].id orelse return null;
        return self.pending.items[self.find(id).?].deadline;
    }
    fn expire(self: *Client, now: i64) void {
        if (self.partialDeadline()) |deadline| if (now >= deadline) {
            self.partial_eof = true;
            self.stopWriting(now);
        };
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].deadline > now) {
                i += 1;
                continue;
            }
            const p = self.pending.swapRemove(i);
            if (!p.sent) for (self.frames.items, 0..) |frame, k| {
                if (frame.id != p.id) continue;
                std.debug.assert(frame.pos == 0);
                self.drop(k);
                break;
            };
            p.complete(.{ .failed = .timeout });
        }
    }
    pub fn onFrame(self: *Client, _: Bytes, raw: Bytes) !void {
        if (raw.len == 0 or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidRpcRecord;
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        wire.validate(a, raw, self.reader.jsonl_limit) catch |err| return switch (err) {
            error.LimitExceeded, error.OutOfMemory => err,
            else => error.InvalidRpcRecord,
        };
        const meta = try decode(Envelope, a, raw);
        self.expire(try process.now());
        const kind = meta.type.text;
        if (eq(kind, "response")) {
            // Rho consumes a final, unterminated JSONL row on EOF. The single
            // parse error for a timed-out prefix has no ID and no other waiter.
            if (self.partial_eof and meta.id.bytes.len == 0) {
                const tail = try decode(struct { command: String, success: bool, @"error": String }, a, raw);
                if (tail.success or !eq(tail.command.text, "parse")) return error.InvalidRpcRecord;
                self.partial_eof = false;
                return;
            }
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
        // Readiness may predate a slow callback. Never write a first byte or
        // finish a prefix on the strength of the pre-callback clock sample.
        if (f.id) |id| {
            const now = try process.now();
            if (now >= self.pending.items[self.find(id).?].deadline) return self.expire(now);
        }
        const rest = f.bytes[f.pos..];
        const n = c.write(self.child.input, rest.ptr, rest.len);
        if (n < 0 and (c.errno(n) == .INTR or c.errno(n) == .AGAIN)) return;
        if (n <= 0) {
            if (try self.child.observe()) return self.drain(.process_exited);
            return self.stopWriting(try process.now());
        }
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
        // A prompt acknowledgement is not agent_settled. Even when there are
        // no command waiters keep the output direction open for late events.
        if (self.write_failed_at) |lost| if (self.pending.items.len == 0) {
            const grace = 1000 - (now - lost);
            if (grace <= 0) return self.drain(.write_failed);
            delay = @min(delay, grace);
        };
        for (self.pending.items) |p| delay = @min(delay, @max(0, p.deadline - now));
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
        // A previous idle refresh can finish as the next prompt is accepted.
        if (eq(e.kind, "cache_warm_start") or eq(e.kind, "cache_warm_end")) return;
        if (eq(e.kind, "entry_appended")) {
            var pool = std.heap.ArenaAllocator.init(self.gpa);
            defer pool.deinit();
            const Row = struct { entry: struct { type: String, kind: ?String = null } };
            const row = decode(Row, pool.allocator(), e.raw) catch |err| {
                self.failure = err;
                return;
            };
            if (eq(row.entry.type.text, "usage") and row.entry.kind != null and eq(row.entry.kind.?.text, "cache_warm")) return;
        }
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
                    if (self.listener.rejected) |reject| reject(self.listener.ctx, value.message.?);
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

test "RPC mode cannot be overridden but an option may literally contain --mode" {
    const t = std.testing;
    for ([_][]const Bytes{ &.{ "--mode", "json" }, &.{ "--base-url", "http://127.0.0.1:1/v1", "--mode", "text" }, &.{ "--set-settings", "{}" }, &.{"--list-models"}, &.{ "auth", "list" }, &.{ "auth", "check", "--provider", "openai" }, &.{ "auth", "login", "openai", "--api-key" }, &.{ "auth", "logout", "openai" }, &.{ "--refresh-models", "--base-url", "http://127.0.0.1:1/v1" }, &.{ "--context-edit", "u", "--session", "s" }, &.{ "--export", "copy.html", "--session", "s" } }) |args| {
        try t.expectError(error.InvalidRpcArguments, Client.spawn(t.allocator, .{ .executable = "/no-such-peer", .cwd = "/", .args = args }));
    }
    try t.expectError(error.SpawnFailed, Client.spawn(t.allocator, .{ .executable = "/no-such-peer", .cwd = "/", .args = &.{ "--system-prompt", "--mode" } }));
    try t.expectError(error.SpawnFailed, Client.spawn(t.allocator, .{ .executable = "/no-such-peer", .cwd = "/", .args = &.{"-p"} }));
}

test "partial timeout also expires a sent waiter swapped behind it" {
    const t = std.testing;
    const Counter = struct {
        fn complete(p: *anyopaque, _: u64, outcome: Outcome) void {
            if (outcome != .failed or outcome.failed != .timeout) unreachable;
            const count: *usize = @ptrCast(@alignCast(p));
            count.* += 1;
        }
    };
    var count: usize = 0;
    var client: Client = .{ .gpa = t.allocator, .child = .{ .pid = -1, .input = -1, .output = -1 }, .reader = .{ .allocator = t.allocator, .kind = .jsonl } };
    defer {
        client.child.status = .{ .code = 0 };
        _ = client.close() catch unreachable;
    }
    for (0..3) |_| _ = try client.send(.{ .type = .get_state }, .{ .ctx = &count, .complete = Counter.complete }, 100);
    for (client.pending.items[0..2]) |*p| {
        p.sent = true;
        client.drop(0);
    }
    _ = client.pending.swapRemove(0);
    client.frames.items[0].pos = 1;
    for (client.pending.items) |*p| p.deadline = 100;
    client.expire(101);
    try t.expectEqual(0, client.pendingCount());
    try t.expectEqual(2, count);
    try t.expect(client.partial_eof and client.ended == null);
}

test "a sent waiter earlier in the table sees a simultaneous partial failure before its callback" {
    const t = std.testing;
    const Check = struct {
        client: *Client,
        disconnected: usize = 0,
        fn complete(ctx: *anyopaque, _: u64, result: Outcome) void {
            const check: *@This() = @ptrCast(@alignCast(ctx));
            if (result != .failed or result.failed != .timeout) unreachable;
            check.client.answer("confirm", null) catch |err| {
                if (err == error.Disconnected and check.client.partial_eof and check.client.write_failed_at != null) check.disconnected += 1;
            };
        }
    };
    var client: Client = .{ .gpa = t.allocator, .child = .{ .pid = -1, .input = -1, .output = -1 }, .reader = .{ .allocator = t.allocator, .kind = .jsonl } };
    var check: Check = .{ .client = &client };
    defer {
        client.child.status = .{ .code = 0 };
        _ = client.close() catch unreachable;
    }
    for (0..2) |_| _ = try client.send(.{ .type = .get_state }, .{ .ctx = &check, .complete = Check.complete }, 100);
    client.pending.items[0].sent = true;
    client.drop(0);
    client.frames.items[0].pos = 1;
    client.expire(std.math.maxInt(i64));
    try t.expectEqual(2, check.disconnected);
    try t.expectEqual(0, client.pendingCount());
}

test "a callback crossing the write deadline invalidates earlier pipe readiness" {
    const t = std.testing;
    const Check = struct {
        owner: *Client,
        count: usize = 0,
        fn complete(ctx: *anyopaque, _: u64, result: Outcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (result != .failed or result.failed != .timeout) unreachable;
            self.count += 1;
            // The first sample is t=1; B expires at t=2, before the real clock read.
            if (self.count == 1) self.owner.pending.items[0].deadline = 2;
        }
    };
    var pair: [2]c_int = undefined;
    try t.expect(c.pipe(&pair) == 0);
    defer _ = c.close(pair[0]);
    var client: Client = .{ .gpa = t.allocator, .child = .{ .pid = -1, .input = pair[1], .output = -1 }, .reader = .{ .allocator = t.allocator, .kind = .jsonl } };
    var check: Check = .{ .owner = &client };
    defer {
        client.child.status = .{ .code = 0 };
        _ = client.close() catch unreachable;
    }
    for (0..2) |_| _ = try client.send(.{ .type = .get_state }, .{ .ctx = &check, .complete = Check.complete }, command_timeout_ms);
    client.pending.items[0].sent = true;
    client.drop(0);
    client.pending.items[0].deadline = 0;
    client.frames.items[0].pos = 1;
    client.expire(1);
    try client.write();
    try t.expect(client.partial_eof);
    try t.expectEqual(2, check.count);
    var byte: [1]u8 = undefined;
    try t.expectEqual(0, c.read(pair[0], &byte, 1));
}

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
    _ = try client.send(.{ .type = .abort }, handler, 100);
    try client.answer("ui", null);
    try t.expectEqual(limits.max.events + 2, client.frames.items.len);
    client.expire(std.math.maxInt(i64));
    try t.expectEqual(limits.max.events + 1, count);
    try t.expectEqual(1, client.frames.items.len);
    client.drop(0);
    const payload = try t.allocator.alloc(u8, limits.max.frame);
    defer t.allocator.free(payload);
    @memset(payload, 'a');
    try t.expectError(error.LimitExceeded, client.send(.{ .type = .prompt, .message = payload }, handler, 100));
    try t.expectEqual(0, client.bytes);
    try t.expectEqual(0, client.pendingCount());
    try t.expect(client.ended == null);
    try client.enqueue(null, try t.allocator.alloc(u8, limits.max.queued_bytes + 1), .none);
    try client.answer("ui", true);
    _ = try client.send(.{ .type = .abort }, handler, 100);
    try t.expectEqual(3, client.frames.items.len);
}
