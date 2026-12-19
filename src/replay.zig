//! Deterministic, test-only transport. Never imported by the installed executable.
const std = @import("std");
const os = @import("platform.zig");
const File = @import("tools/read.zig").File;
const limits = @import("limits.zig");
const wire = @import("protocol/wire.zig");
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const chat = @import("providers/chat.zig");
const session = @import("session.zig");
const rpc = @import("rpc.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const Script = struct {
    responses: []const Bytes,
    chunk: usize = 17,
    append_on_bind: bool = false,
    cancel_on_request: ?usize = null,
    require_finish: bool = true,
    rpc_hooks: bool = false,
    shutdown_on_bind: bool = false,
    fail_on_bind: ?usize = null,
    history_room: ?usize = null,
    veto_switch: bool = false,
    diagnostics: []const rpc.Diagnostic = &.{},
    replacement_diagnostics: ?[]const rpc.Diagnostic = null,
};

pub const Replay = struct {
    script: Script,
    issued: usize = 0,
    binds: usize = 0,
    trace_gate: @import("runtime.zig").Gate = .{},
    trace_fd: ?c_int = null,
    hold_fd: ?c_int = null,

    fn fd(name: [*:0]const u8) !?c_int {
        const s = std.c.getenv(name) orelse return null;
        return try std.fmt.parseInt(c_int, std.mem.span(s), 10);
    }

    pub fn init(a: Allocator) !Replay {
        const path = std.c.getenv("RHO_TEST_SCRIPT") orelse return error.MissingTestScript;
        var file = try File.explicit(std.mem.span(path));
        defer file.close();
        const bytes = try file.all(a, limits.max.record);
        // A recorded Pi fixture also carries its expected requests and stdout/stderr.
        const script = try std.json.parseFromSliceLeaky(Script, a, bytes, .{ .ignore_unknown_fields = true });
        if (script.chunk == 0) return error.InvalidChunk;
        return .{ .script = script, .trace_fd = try fd("RHO_TEST_TRACE_FD"), .hold_fd = try fd("RHO_TEST_HOLD_FD") };
    }

    fn trace(self: *Replay, record: anytype) !void {
        const output = self.trace_fd orelse return;
        self.trace_gate.lock();
        defer self.trace_gate.unlock();
        const encoded = try wire.encode(std.heap.c_allocator, record);
        defer std.heap.c_allocator.free(encoded);
        try os.write(output, encoded);
        try os.write(output, "\n");
    }
    pub fn dispose(self: *Replay) void {
        defer self.trace_gate.deinit();
        self.trace(.{ .type = .dispose }) catch return;
        if (self.hold_fd) |hold| {
            // An explicit test barrier, not a timed guess about signal delivery.
            var byte: [1]u8 = undefined;
            while (true) {
                const rc = std.c.read(hold, &byte, 1);
                if (rc == 1 and byte[0] == '?') {
                    self.trace(.{ .type = .holding, .status = os.signalStatus() }) catch return;
                    continue;
                }
                if (rc >= 0 or std.c.errno(rc) != .INTR) break;
            }
        }
    }
    pub fn bind(p: ?*anyopaque, s: *session.Session) !void {
        const self: *Replay = @ptrCast(@alignCast(p.?));
        self.binds += 1;
        try self.trace(.{ .type = .bound });
        if (self.script.fail_on_bind == self.binds) return error.ScriptedBindFailure;
        if (self.script.append_on_bind) try s.appendStartup(&.{.{ .text = "bound" }});
        if (self.binds == 1) if (self.script.history_room) |room| {
            try limits.check(s.history.bytes, room, limits.max.history);
            s.history.bytes = limits.max.history - room;
        };
    }
    pub fn rpcHooks(self: *Replay) rpc.Hooks {
        if (!self.script.rpc_hooks) return .{};
        return .{ .ctx = self, .input = intercept, .answer = answered, .beforeSwitch = beforeSwitch, .shutdown = shutdown, .detach = detach, .shutdown_on_bind = self.script.shutdown_on_bind, .diagnostics = diagnostics };
    }
    fn diagnostics(p: *anyopaque) []const rpc.Diagnostic {
        const self: *Replay = @ptrCast(@alignCast(p));
        if (self.binds > 1) if (self.script.replacement_diagnostics) |items| return items;
        return self.script.diagnostics;
    }
    fn intercept(_: *anyopaque, text: Bytes) rpc.Input {
        if (std.mem.eql(u8, text, "/handled")) return .handled;
        if (std.mem.eql(u8, text, "/shutdown")) return .shutdown;
        if (std.mem.eql(u8, text, "/confirm")) return .{ .confirm = .{ .title = "Example", .message = "Acknowledge test request?" } };
        return .pass;
    }
    fn answered(p: *anyopaque, result: ?bool) void {
        const self: *Replay = @ptrCast(@alignCast(p));
        self.trace(.{ .type = .answer, .confirmed = result }) catch {};
    }
    fn beforeSwitch(p: *anyopaque) bool {
        const self: *Replay = @ptrCast(@alignCast(p));
        return !self.script.veto_switch;
    }
    fn shutdown(p: *anyopaque) void {
        const self: *Replay = @ptrCast(@alignCast(p));
        self.trace(.{ .type = .shutdown }) catch {};
    }
    fn detach(p: *anyopaque) void {
        const self: *Replay = @ptrCast(@alignCast(p));
        self.trace(.{ .type = .detach }) catch {};
    }
    pub fn onEvent(p: *anyopaque, event: events.Event) !void {
        const self: *Replay = @ptrCast(@alignCast(p));
        try self.trace(.{ .type = .event, .event = event });
    }
    fn claim(self: *Replay) !Bytes {
        const i = self.issued;
        self.issued += 1;
        if (i >= self.script.responses.len) return error.ScriptExhausted;
        return self.script.responses[i];
    }
    pub fn send(p: *anyopaque, req: session.Request, decoder: *chat.Decoder) !?msg.Message {
        const self: *Replay = @ptrCast(@alignCast(p));
        const stream = try self.claim();
        try self.trace(.{ .type = .request, .body = wire.Raw{ .bytes = req.body } });
        if (self.script.cancel_on_request == self.issued) return error.Aborted;
        var i: usize = 0;
        while (i < stream.len) {
            try req.cancel.check();
            const to = i + @min(self.script.chunk, stream.len - i);
            try decoder.feed(stream[i..to]);
            i = to;
        }
        return null;
    }
};

test "allocation order does not depend on completion order and exhaustion never calls the network" {
    var r: Replay = .{ .script = .{ .responses = &.{ "first", "second" } } };
    const first = try r.claim();
    const second = try r.claim();
    try std.testing.expectEqualStrings("second", second);
    try std.testing.expectEqualStrings("first", first);
    try std.testing.expectEqual(2, r.issued);
    try std.testing.expectError(error.ScriptExhausted, r.claim());
}
