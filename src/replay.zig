//! Deterministic, test-only transport. Never imported by the installed executable.
const std = @import("std");
const telemetry = @import("telemetry.zig");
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

const virtual = @import("models/virtual.zig");
const Route = struct { id: Bytes, thinking: ?msg.Thinking = null, state: ?wire.Span = null, fail: bool = false, wait: bool = false };
const Script = struct {
    responses: []const Bytes,
    routing: ?struct { id: Bytes, targets: []const virtual.Target, decisions: []const Route } = null,
    refused_at: ?usize = null,
    overflow_at: ?usize = null,
    chunk: usize = 17,
    append_on_bind: bool = false,
    cancel_on_request: ?usize = null,
    require_finish: bool = true,
    rpc_hooks: bool = false,
    shutdown_on_bind: bool = false,
    fail_on_bind: ?usize = null,
    exit_on_bind: bool = false,
    history_room: ?usize = null,
    full_on_retry: bool = false,
    fail_first_preflight: bool = false,
    wait_first_preflight: bool = false,
    continuation_check: ?enum { wait, reject, fatal, routed_fatal, stalled } = null,
    terminate_tools: bool = false,
    reject_input: ?Bytes = null,
    wait_input: ?Bytes = null,
    replacement_text: ?Bytes = null,
    turn_note: []const Bytes = &.{},
    veto_switch: bool = false,
    veto_fork: bool = false,
    diagnostics: []const rpc.Diagnostic = &.{},
    replacement_diagnostics: ?[]const rpc.Diagnostic = null,
};

pub const Replay = struct {
    script: Script,
    issued: usize = 0,
    decisions: usize = 0,
    binds: usize = 0,
    bound: ?*session.Session = null,
    trace_gate: @import("runtime.zig").Gate = .{},
    trace_fd: ?c_int = null,
    spans_fd: ?c_int = null,
    memory: ?telemetry.Memory = null,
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
        const spans = try fd("RHO_TEST_SPANS_FD");
        return .{
            .script = script,
            .trace_fd = try fd("RHO_TEST_TRACE_FD"),
            .hold_fd = try fd("RHO_TEST_HOLD_FD"),
            .spans_fd = spans,
            .memory = if (spans != null) .init(try a.alloc(telemetry.Record, 256), try a.alloc(telemetry.Block, 256)) else null,
        };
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
    fn dump(self: *Replay, memory: *telemetry.Memory) !void {
        var spans: [256]telemetry.Record = undefined;
        var blocks: [256]telemetry.Block = undefined;
        const data = try wire.encode(std.heap.c_allocator, try memory.snapshot(&spans, &blocks));
        defer std.heap.c_allocator.free(data);
        try os.write(self.spans_fd.?, data);
    }
    pub fn dispose(self: *Replay) void {
        defer self.trace_gate.deinit();
        if (self.memory) |*memory| {
            self.dump(memory) catch {};
            memory.deinit();
        }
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
        self.bound = s;
        if (self.memory) |*memory| s.trace = memory.context();
        self.binds += 1;
        try self.trace(.{ .type = .bound });
        if (self.script.exit_on_bind) std.c.exit(73);
        if (self.script.fail_on_bind == self.binds) return error.ScriptedBindFailure;
        if (self.script.append_on_bind) try s.appendStartup(&.{.{ .text = "bound" }});
        if (self.binds == 1) if (self.script.history_room) |room| {
            try limits.check(s.history.bytes, room, limits.max.history);
            s.history.bytes = limits.max.history - room;
        };
    }
    pub fn preflight(p: ?*anyopaque, input: msg.Message, cancel: *const os.Cancel) !void {
        const self: *Replay = @ptrCast(@alignCast(p.?));
        if (self.script.reject_input) |bad| for (input.content) |part| {
            if (part == .text and std.mem.eql(u8, part.text, bad)) return error.ScriptedPreflightFailure;
        };
        const wait = if (self.script.wait_input) |text| for (input.content) |part| {
            if (part == .text and std.mem.eql(u8, part.text, text)) break true;
        } else false else false;
        if (wait) return self.waitAtBarrier(cancel);
        if (self.script.wait_first_preflight) {
            self.script.wait_first_preflight = false;
            var none: [0]std.c.pollfd = .{};
            while (!cancel.stopped()) _ = std.c.poll(&none, 0, 10);
            return error.Aborted;
        }
        if (self.script.fail_first_preflight) {
            self.script.fail_first_preflight = false;
            return error.ScriptedPreflightFailure;
        }
    }
    const tools = @import("tools/runner.zig");
    pub fn terminate(_: ?*anyopaque, _: tools.Invocation, _: @import("runtime.zig").Result) !tools.Patch {
        return .{ .terminate = true };
    }
    pub fn prepareNext(_: ?*anyopaque, s: *session.Session) !void {
        try s.queue(.steer, .{ .role = .user, .content = &.{.{ .text = "held" }} });
        s.commits.lock();
        defer s.commits.unlock();
        s.model = .{ .id = "literal" };
    }
    pub fn check(ctx: *anyopaque, model: chat.Model, cancel: *const os.Cancel) !void {
        const self: *Replay = @ptrCast(@alignCast(ctx));
        const mode = self.script.continuation_check.?;
        if (!std.mem.eql(u8, model.id, if (mode == .routed_fatal or mode == .stalled) "small" else "literal")) return;
        switch (mode) {
            .reject => return error.NotAvailable,
            .fatal, .routed_fatal => return error.SessionSyncFailed,
            .stalled => return error.OutputStalled,
            .wait => return self.waitAtBarrier(cancel),
        }
    }
    // Change the queue during either model or input preflight, then release the worker.
    fn waitAtBarrier(self: *Replay, cancel: *const os.Cancel) !void {
        const hold = self.hold_fd orelse return self.waitForAbort(cancel);
        self.hold_fd = null;
        try os.write(hold, "!");
        var fds = [_]std.c.pollfd{.{ .fd = hold, .events = std.c.POLL.IN, .revents = 0 }};
        while (true) {
            try cancel.check();
            const n = std.c.poll(&fds, 1, 10);
            if (n > 0) break;
            if (n < 0 and std.c.errno(n) != .INTR) return error.Aborted;
        }
        var byte: [1]u8 = undefined;
        if (try os.read(hold, &byte) != 1) return error.Aborted;
        return cancel.check();
    }
    fn waitForAbort(self: *Replay, cancel: *const os.Cancel) !void {
        if (self.hold_fd) |hold| {
            self.hold_fd = null;
            try os.write(hold, "!");
        }
        var none: [0]std.c.pollfd = .{};
        while (!cancel.stopped()) _ = std.c.poll(&none, 0, 10);
        return error.Aborted;
    }
    pub fn finalText(p: ?*anyopaque, _: Allocator, text: Bytes) !?Bytes {
        const self: *Replay = @ptrCast(@alignCast(p.?));
        const replacement = self.script.replacement_text orelse return null;
        try self.trace(.{ .type = .finalize, .original = text, .replacement = replacement });
        return replacement;
    }
    pub fn router(self: *Replay) ?virtual.Router {
        const config = self.script.routing orelse return null;
        return .{ .id = config.id, .targets = config.targets, .ctx = self, .route = route };
    }
    fn route(ctx: *anyopaque, _: Allocator, query: virtual.Query) !virtual.Decision {
        const self: *Replay = @ptrCast(@alignCast(ctx));
        const decisions = self.script.routing.?.decisions;
        const n = self.decisions;
        self.decisions += 1;
        try self.trace(.{ .type = .route, .reason = query.reason, .selection = query.selected.id, .thinking = query.selected.thinking, .state = query.state, .previous = if (query.previous) |m| m.model else null, .failed = if (query.failed) |m| m.model else null, .stop = if (query.failed) |m| m.stopReason else null, .messages = query.messages.len });
        if (n >= decisions.len) return error.RouteExhausted;
        const decision = decisions[n];
        if (decision.fail) return error.FakeRouteFailure;
        if (decision.wait) try self.waitForAbort(query.cancel);
        return .{ .id = decision.id, .thinking = decision.thinking orelse std.meta.stringToEnum(msg.Thinking, query.selected.thinking).?, .state = if (decision.state) |v| .{ .bytes = v.bytes } else null };
    }
    pub fn rpcHooks(self: *Replay) rpc.Hooks {
        if (!self.script.rpc_hooks) return .{};
        return .{ .ctx = self, .handlers = &.{.{ .input = transform }}, .input = intercept, .answer = answered, .beforeSwitch = beforeSwitch, .beforeFork = beforeFork, .shutdown = shutdown, .detach = detach, .shutdown_on_bind = self.script.shutdown_on_bind, .diagnostics = diagnostics };
    }
    fn diagnostics(p: *anyopaque) []const rpc.Diagnostic {
        const self: *Replay = @ptrCast(@alignCast(p));
        if (self.binds > 1) if (self.script.replacement_diagnostics) |items| return items;
        return self.script.diagnostics;
    }
    fn transform(_: ?*anyopaque, _: std.mem.Allocator, event: @import("extensions.zig").Input) !@import("extensions.zig").Action {
        if (std.mem.eql(u8, event.text, "/handled")) return .handled;
        if (std.mem.cutPrefix(u8, event.text, "/rewrite ")) |value| return .{ .transform = .{ .text = value } };
        return .pass;
    }
    fn intercept(_: *anyopaque, text: Bytes) rpc.Input {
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
    fn beforeFork(p: *anyopaque, target: @import("store/branch.zig").Selection) bool {
        const self: *Replay = @ptrCast(@alignCast(p));
        self.trace(.{ .type = .before_fork, .entryId = target.entryId, .position = target.position }) catch return false;
        return !self.script.veto_fork;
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
        if (event.type == .message_end and event.message.?.role == .assistant and self.script.replacement_text != null) {
            const s = self.bound.?;
            if (s.journal) |j| if (j.file) |file| {
                var pool = std.heap.ArenaAllocator.init(s.gpa);
                defer pool.deinit();
                const raw = try j.index.nodes.items[j.index.leaf().?].raw(pool.allocator(), .{ .file = file.fd });
                try self.trace(.{ .type = .persisted, .row = wire.Raw{ .bytes = raw } });
            };
        }
        try self.trace(.{ .type = .event, .event = event });
        if (std.c.getenv("RHO_TEST_RETRY_SYNC")) |when| if (std.mem.eql(u8, std.mem.span(when), @tagName(event.type))) {
            _ = std.c.close(1);
        };
        if (self.script.full_on_retry and event.type == .auto_retry_start) {
            const s = self.bound.?;
            s.commits.lock();
            defer s.commits.unlock();
            s.history.bytes = limits.max.history;
        }
        if (event.type == .turn_end and self.script.turn_note.len > 0) {
            const blocks = try self.bound.?.gpa.alloc(msg.Block, self.script.turn_note.len);
            defer self.bound.?.gpa.free(blocks);
            for (blocks, self.script.turn_note) |*block, note| block.* = .{ .text = note };
            try self.bound.?.deferCustom(blocks);
        }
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
        if (self.script.overflow_at == self.issued) return error.ContextLengthExceeded;
        if (self.script.refused_at == self.issued or ((self.script.full_on_retry or std.c.getenv("RHO_TEST_RETRY_SYNC") != null) and self.issued == 1)) {
            decoder.retry_after_ms = 0;
            return error.RateLimited;
        }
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
