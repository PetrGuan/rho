//! One stdout writer for text, event JSON and RPC.
const std = @import("std");
const cli = @import("cli.zig");
const os = @import("platform.zig");
const events = @import("protocol/events.zig");
const msg = @import("protocol/message.zig");
const Stream = @import("rpc_io.zig").Stream;
const Session = @import("session.zig").Session;
const ext = @import("extensions.zig");
const Bytes = []const u8;
pub const request_warning = "The service may already have processed this request. Check before retrying.\n";

fn writeText(text: Bytes) !void {
    if (std.c.isatty(1) == 0) return os.write(1, text);
    // Only the terminal projection is sanitized; redirected output preserves the exact bytes.
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    var start: usize = 0;
    while (it.i < text.len) {
        const pos = it.i;
        const ch = it.nextCodepoint().?;
        if ((ch < 32 and ch != '\n' and ch != '\t') or (ch >= 0x7f and ch < 0xa0)) {
            try os.write(1, text[start..pos]);
            try os.write(1, "�");
            start = it.i;
        }
    }
    try os.write(1, text[start..]);
}

// Use one fixed buffer, including for agent_end which can contain many complete messages.
// Only the owner writes stdout. A slow reader blocks this producer, not an unbounded queue.
const Line = struct {
    stream: ?*Stream,
    writer: std.Io.Writer,
    fn write(self: *Line, data: Bytes) std.Io.Writer.Error!void {
        if (self.stream) |stream| {
            stream.write(data) catch return error.WriteFailed;
        } else os.write(1, data) catch return error.WriteFailed;
    }
};
fn drain(w: *std.Io.Writer, data: []const Bytes, splat: usize) std.Io.Writer.Error!usize {
    const dest: *Line = @fieldParentPtr("writer", w);
    try dest.write(w.buffered());
    w.end = 0;
    var written: usize = 0;
    for (data, 0..) |slice, i| {
        const repeat = if (i + 1 == data.len) splat else 1;
        for (0..repeat) |_| try dest.write(slice);
        written += slice.len * repeat;
    }
    return written;
}

pub const Output = struct {
    mode: cli.Mode,
    sources: ?*@import("resource_state.zig").State = null,
    session: *Session,
    listeners: []const events.Listener,
    id: [32]u8 = undefined,
    extensions: ext.Runtime = .{},

    stream: ?*Stream = null,
    json_run_open: bool = false,
    broken: bool = false,
    pub fn line(self: *Output, value: anytype) !void {
        if (self.broken) return error.WriteFailed;
        errdefer self.broken = true;
        var buffer: [8192]u8 = undefined;
        var dest: Line = .{ .stream = self.stream, .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = drain } } };
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &dest.writer);
        try dest.writer.writeByte('\n');
        try dest.writer.flush();
    }
    pub fn notify(ctx: *anyopaque, event: events.Event) !void {
        const self: *Output = @ptrCast(@alignCast(ctx));
        if (self.mode == .json or self.mode == .rpc) try self.line(event);
        if (self.mode == .text and event.type == .compaction_end) {
            if (event.errorMessage) |reason| {
                try os.write(2, "Compaction: ");
                try os.write(2, reason);
                try os.write(2, "\n");
            }
            if (event.requestOutcomeUnknown == true) try os.write(2, request_warning);
        }
        if (self.mode == .json) switch (event.type) {
            .agent_start => self.json_run_open = true,
            .agent_settled => self.json_run_open = false,
            else => {},
        };
    }
    pub fn sessionId(self: *const Output) Bytes {
        return if (self.session.journal) |j| j.id else &self.id;
    }
    pub fn bind(self: *Output) !void {
        var random: [16]u8 = undefined;
        std.c.arc4random_buf(&random, random.len);
        self.id = std.fmt.bytesToHex(random, .lower);
        self.extensions.bind();
        errdefer self.extensions.invalidate();
        if (self.session.journal == null) self.session.memory_id = self.id;
        if (self.mode == .json) {
            var buf: [32]u8 = undefined;
            try self.line(.{ .type = .session, .version = 3, .id = self.sessionId(), .timestamp = if (self.session.journal) |j| j.timestamp else try os.timestamp(&buf), .cwd = self.session.cwd });
        }
        try self.session.bind(.{ .listeners = self.listeners });
    }

    pub fn ready(self: *const Output) bool {
        return if (self.sources) |source| source.ready else true;
    }
    pub fn reload(self: *Output) !void {
        const generation = self.session.generation;
        defer if (self.session.generation != generation) self.extensions.bind();
        try self.sources.?.reload(self.session);
    }
    pub fn filter(self: *const Output, a: std.mem.Allocator, text: Bytes, images: []const msg.Block, behavior: ?ext.Behavior) !?ext.Input {
        return self.extensions.apply(a, .{ .text = text, .images = images, .ticket = self.extensions.ticket orelse return error.SessionChanged, .source = switch (self.mode) {
            .rpc => .rpc,
            .interactive => .interactive,
            else => .print,
        }, .behavior = behavior });
    }
    pub fn prepareInput(self: *const Output, a: std.mem.Allocator, value: ext.Input, expand: bool) !msg.Message {
        if (!self.ready()) return error.ResourceReloadRequired;
        if (!self.extensions.current(value.ticket)) return error.SessionChanged;
        const text = value.text;
        const blocks = try a.alloc(msg.Block, 1 + value.images.len);
        @memcpy(blocks[1..], value.images);
        const result = if (expand and self.sources != null) try self.sources.?.current.catalog.expand(a, text) else text;
        if (result.len == 0 and blocks.len == 1) return error.MissingPrompt;
        blocks[0] = .{ .text = result };
        const input = msg.Message{ .role = .user, .content = blocks, .timestamp = os.nowMs(.REALTIME) };
        // User message_end is the same payload with a shorter type name.
        if (self.mode == .rpc or self.extensions.handlers.len != 0 or result.ptr != text.ptr) try @import("protocol/wire.zig").checkFrame(self.session.gpa, events.Event{ .type = .message_start, .message = input });
        return input;
    }

    pub fn print(self: *Output, initial: Bytes, images: []const msg.Block, rest: []const Bytes) !u8 {
        if (initial.len == 0 and rest.len == 0) return error.MissingPrompt;
        var last: ?msg.Message = null;
        var i: usize = 0;
        while (i <= rest.len) : (i += 1) {
            if (i == 0 and initial.len == 0) continue;
            const text = if (i == 0) initial else rest[i - 1];
            var input = std.heap.ArenaAllocator.init(self.session.gpa);
            defer input.deinit();
            const value = try self.filter(input.allocator(), text, if (i == 0) images else &.{}, null) orelse continue;
            const message = try self.prepareInput(input.allocator(), value, true);
            last = self.session.prompt(message) catch |err| {
                // RPC has its own worker-failure path. JSON must close the accepted
                // run once, but must never append to a broken protocol frame.
                if (self.json_run_open and !self.broken) {
                    self.json_run_open = false;
                    self.line(.{ .type = .agent_settled, .aborted = true, .@"error" = @errorName(err), .requestOutcomeUnknown = if (self.session.request_uncertain) @as(?bool, true) else null }) catch {};
                }
                return err;
            };
            if (last.?.stopReason != .stop) break;
        }
        // Pi's JSON consumer takes the model outcome from the terminal event, not exit status.
        if (self.mode == .json) return 0;
        const m = last orelse return 0;
        if (m.stopReason == .@"error" or m.stopReason == .aborted or self.session.cancel.stopped()) {
            try os.write(2, m.errorMessage orelse "Operation aborted");
            try os.write(2, "\n");
            if (m.requestOutcomeUnknown orelse false) try os.write(2, request_warning);
            return 1;
        }
        for (m.content) |b| {
            if (b != .text) continue;
            try writeText(b.text);
            try os.write(1, "\n");
        }
        if (m.stopReason == .length) {
            try os.write(2, "Response was truncated: the model reached its output token limit.\n");
            return 1;
        }
        return 0;
    }
};
