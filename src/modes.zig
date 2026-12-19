//! One stdout writer for text, event JSON and the initial RPC session commands.
const std = @import("std");
const cli = @import("cli.zig");
const os = @import("platform.zig");
const events = @import("protocol/events.zig");
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const Session = @import("session.zig").Session;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

fn timestamp(buf: *[32]u8) !Bytes {
    const ms: u64 = @intCast(os.nowMs(.REALTIME));
    const instant: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const date = instant.getEpochDay().calculateYearDay();
    const day = date.calculateMonthDay();
    const seconds = instant.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        date.year, day.month.numeric(), day.day_index + 1, seconds.getHoursIntoDay(), seconds.getMinutesIntoHour(), seconds.getSecondsIntoMinute(), ms % 1000,
    });
}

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
fn drain(w: *std.Io.Writer, data: []const Bytes, splat: usize) std.Io.Writer.Error!usize {
    os.write(1, w.buffered()) catch return error.WriteFailed;
    w.end = 0;
    var written: usize = 0;
    for (data, 0..) |slice, i| {
        const repeat = if (i + 1 == data.len) splat else 1;
        for (0..repeat) |_| os.write(1, slice) catch return error.WriteFailed;
        written += slice.len * repeat;
    }
    return written;
}

pub const Output = struct {
    mode: cli.Mode,
    session: *Session,
    listeners: []const events.Listener,
    id: [32]u8 = undefined,

    fn line(_: *Output, value: anytype) !void {
        var buffer: [8192]u8 = undefined;
        var writer: std.Io.Writer = .{ .buffer = &buffer, .vtable = &.{ .drain = drain } };
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &writer);
        try writer.writeByte('\n');
        try writer.flush();
    }
    pub fn notify(ctx: *anyopaque, event: events.Event) !void {
        const self: *Output = @ptrCast(@alignCast(ctx));
        if (self.mode == .json or self.mode == .rpc) try self.line(event);
    }
    pub fn bind(self: *Output) !void {
        var random: [16]u8 = undefined;
        std.c.arc4random_buf(&random, random.len);
        self.id = std.fmt.bytesToHex(random, .lower);
        if (self.mode == .json) {
            var buf: [32]u8 = undefined;
            try self.line(.{ .type = .session, .version = 3, .id = &self.id, .timestamp = try timestamp(&buf), .cwd = self.session.cwd });
        }
        try self.session.bind(.{ .listeners = self.listeners });
    }

    pub fn print(self: *Output, initial: Bytes, images: []const msg.Block, rest: []const Bytes) !u8 {
        if (initial.len == 0 and rest.len == 0) return error.MissingPrompt;
        var last: ?msg.Message = null;
        var i: usize = 0;
        while (i <= rest.len) : (i += 1) {
            if (i == 0 and initial.len == 0) continue;
            const text = if (i == 0) initial else rest[i - 1];
            const blocks = try self.session.gpa.alloc(msg.Block, 1 + if (i == 0) images.len else 0);
            defer self.session.gpa.free(blocks);
            blocks[0] = .{ .text = text };
            if (i == 0) @memcpy(blocks[1..], images);
            last = try self.session.prompt(.{ .role = .user, .content = blocks });
            if (last.?.stopReason != .stop) break;
        }
        // Pi's JSON consumer takes the model outcome from the terminal event, not exit status.
        if (self.mode == .json) return 0;
        const m = last orelse return error.MissingPrompt;
        if (m.stopReason == .@"error" or m.stopReason == .aborted or self.session.cancel.stopped()) {
            try os.write(2, m.errorMessage orelse "Operation aborted");
            try os.write(2, "\n");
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

    // shortcut: state/lifecycle only until the concurrent command dispatcher in #27.
    pub fn rpc(self: *Output) !void {
        var f: wire.Framer = .{ .allocator = self.session.gpa, .kind = .jsonl };
        defer f.deinit();
        var buf: [16384]u8 = undefined;
        while (true) {
            const count = try os.read(0, &buf);
            if (count == 0) break;
            try f.feed(buf[0..count], self);
        }
        try f.end(self);
    }

    pub fn onFrame(self: *Output, _: Bytes, payload: Bytes) !void {
        var pool = std.heap.ArenaAllocator.init(self.session.gpa);
        defer pool.deinit();
        const command = wire.parse(pool.allocator(), payload) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.reject(null, "parse");
        };
        const id = wire.str(command, "id") catch return self.reject(null, "parse");
        const kind = (wire.str(command, "type") catch null) orelse return self.reject(id, "parse");
        if (std.mem.eql(u8, kind, "get_state")) {
            try self.line(.{ .type = .response, .id = id, .command = kind, .success = true, .data = .{
                .sessionId = &self.id,
                .isStreaming = self.session.busy(),
                .isCompacting = false,
                .autoCompactionEnabled = false,
                .messageCount = self.session.history.entries.items.len,
                .pendingMessageCount = 0,
                .thinkingLevel = self.session.model.thinking,
                .steeringMode = if (self.session.steering.mode == .all) @as(Bytes, "all") else "one-at-a-time",
                .followUpMode = if (self.session.follow_up.mode == .all) @as(Bytes, "all") else "one-at-a-time",
            } });
        } else if (std.mem.eql(u8, kind, "new_session")) {
            try self.session.reset();
            try self.bind();
            try self.line(.{ .type = .response, .id = id, .command = kind, .success = true, .data = .{ .cancelled = false } });
        } else try self.reject(id, kind);
    }

    fn reject(self: *Output, id: ?Bytes, kind: Bytes) !void {
        try self.line(.{ .type = .response, .id = id, .command = kind, .success = false, .@"error" = "Invalid or unsupported RPC command" });
    }
};
