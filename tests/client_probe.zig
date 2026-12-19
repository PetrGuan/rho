//! Standalone client consumer for the process suite; never installed with rho.
const std = @import("std");
const rpc = @import("rho_rpc");
const Bytes = []const u8;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}
fn row(value: anytype) void {
    const a = std.heap.c_allocator;
    const data = std.json.Stringify.valueAlloc(a, value, .{}) catch @panic("fixture encoding");
    defer a.free(data);
    if (std.c.write(1, data.ptr, data.len) != data.len or std.c.write(1, "\n", 1) != 1) @panic("fixture write");
}
const State = struct {
    client: *rpc.Client,
    once: u64 = 0,
    ready: bool = false,
    tail: bool = false,
    fn first(p: *anyopaque, e: rpc.Event) void {
        const self: *State = @ptrCast(@alignCast(p));
        row(.{ .first = e.kind });
        self.client.unsubscribe(self.once);
    }
    fn background(_: *anyopaque, e: rpc.Event) void {
        row(.{ .global = e.kind });
    }
    fn event(p: *anyopaque, e: rpc.Event) void {
        const self: *State = @ptrCast(@alignCast(p));
        row(.{ .event = e.kind });
        if (eq(e.kind, "ready")) self.ready = true;
        if (e.ui_id) |id| self.client.answer(id, false) catch @panic("ui response");
    }
    fn rejected(_: *anyopaque, message: Bytes) void {
        row(.{ .rejected = message });
    }
    fn response(p: *anyopaque, id: u64, result: rpc.Outcome) void {
        const self: *State = @ptrCast(@alignCast(p));
        if (result == .failed) {
            if (self.tail and result.failed == .timeout) {
                self.client.answer("ui", null) catch |err| row(.{ .answer_error = @errorName(err) });
            }
            const fd = std.posix.openatZ(std.c.AT.FDCWD, "callback-fired", .{ .CREAT = true, .ACCMODE = .WRONLY }, 0o600) catch @panic("barrier");
            _ = std.c.close(fd);
        }
        switch (result) {
            .response => |r| row(.{ .id = id, .reply = r.command, .ok = r.success, .data = if (r.data) |raw| raw[0..@min(raw.len, 512)] else "", .size = if (r.data) |raw| raw.len else 0 }),
            .failed => |f| row(.{ .id = id, .failed = @tagName(f) }),
        }
    }
};

fn run(a: std.mem.Allocator, args: []const [:0]const u8) !void {
    const kind = args[1];
    const wd = args[3];
    const env = try a.print("CASE={s}", .{kind});
    const home = try a.print("HOME={s}", .{wd});
    const options: rpc.Options = .{ .executable = args[2], .cwd = wd, .environment = &.{ env, home, "PATH=/usr/bin:/bin" }, .args = if (args.len > 4) &.{ "--no-session", "--model", "m", "--base-url", args[4] } else &.{} };
    var client = try rpc.Client.spawn(std.heap.c_allocator, options);
    defer {
        const status = client.close() catch @panic("client close");
        switch (status) {
            .code => |code| row(.{ .exit = code }),
            .signal => |sig| row(.{ .signal = sig }),
        }
    }
    var state: State = .{ .client = &client, .tail = std.mem.startsWith(u8, kind, "tail_") };
    const handler: rpc.Handler = .{ .ctx = &state, .complete = State.response };
    const listener: rpc.Listener = .{ .ctx = &state, .notify = State.event, .rejected = State.rejected };
    state.once = try client.subscribe(.{ .ctx = &state, .notify = State.first });
    const tail = std.mem.startsWith(u8, kind, "tail_");
    if (std.mem.startsWith(u8, kind, "prompt")) {
        if (eq(kind, "prompt_warmed")) _ = try client.subscribe(.{ .ctx = &state, .notify = State.background });
        const disposition = client.promptAndWait("hello", listener, if (eq(kind, "prompt_timeout")) 300 else 4000) catch |err| {
            row(.{ .prompt_error = @errorName(err) });
            if (eq(kind, "prompt_timeout")) {
                _ = client.promptAndWait("retry", listener, 100) catch |denied| {
                    row(.{ .retry = @errorName(denied) });
                    return;
                };
                return error.ImplicitRetry;
            }
            return;
        };
        row(.{ .disposition = @tagName(disposition) });
        if (eq(kind, "prompt_warmed")) {
            const next = try client.promptAndWait("second", listener, 4000);
            return row(.{ .disposition = @tagName(next) });
        }
        if (!eq(kind, "prompt_real")) return;
        _ = try client.send(.{ .type = .clone }, handler, rpc.command_timeout_ms);
        _ = try client.send(.{ .type = .get_state }, handler, rpc.command_timeout_ms);
    } else {
        _ = try client.subscribe(listener);
        if (eq(kind, "closed_input")) {
            while (!state.ready) if (!try client.step(100)) return error.MissingReady;
        }
        const one = if (eq(kind, "partial")) blk: {
            const large = try a.alloc(u8, 1024 * 1024);
            @memset(large, 'x');
            break :blk try client.send(.{ .type = .prompt, .message = large }, handler, rpc.command_timeout_ms);
        } else if (eq(kind, "tail_run")) try client.send(.{ .type = .prompt, .message = "one" }, handler, 3000) else try client.send(.{ .type = .get_state }, handler, rpc.command_timeout_ms);
        if (eq(kind, "half") or tail) while (!state.ready) {
            if (!try client.step(100)) return error.MissingReady;
        };
        const two = if (tail) blk: {
            const large = try a.alloc(u8, 1024 * 1024);
            @memset(large, 'x');
            break :blk try client.send(.{ .type = .get_state, .padding = large }, handler, rpc.command_timeout_ms);
        } else try client.send(.{ .type = .clear_queue }, handler, 3000);
        row(.{ .one = one, .two = two });
        if (eq(kind, "close")) return;
        // Drive a real pipe to the exact boundary before expiring the test waiter.
        if (tail or eq(kind, "partial") or eq(kind, "late")) {
            const id = if (tail) two else one;
            while (true) {
                if (!try client.step(100)) return error.MissingWrite;
                const pending = for (client.pending.items) |*p| {
                    if (p.id == id) break p;
                } else return error.MissingWaiter;
                if (eq(kind, "late")) {
                    if (!pending.sent) continue;
                } else {
                    if (pending.sent) return error.UnexpectedWrite;
                    if (client.frames.items[0].pos == 0) continue;
                }
                pending.deadline = 0;
                break;
            }
        }
    }
    while (client.pendingCount() != 0 or tail) {
        const active = client.step(100) catch |err| {
            row(.{ .step_error = @errorName(err) });
            break;
        };
        if (!active) break;
    }
    row(.{ .pending = client.pendingCount() });
}
pub fn main(init: std.process.Init.Minimal) !void {
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try run(a, try init.args.toSlice(a));
}
