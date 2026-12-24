//! Explicitly authorized macOS shell tool. Pi core/tools/bash.ts (MIT, Earendil Inc.).
const std = @import("std");
const child = @import("../platform/child.zig");
const os = @import("../platform.zig");
const rt = @import("../runtime.zig");
const wire = @import("../protocol/wire.zig");
const output = @import("command_output.zig");
const Root = @import("../platform/path.zig").Root;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Command = struct {
    root: Root,
    text: Bytes,
    timeout_ms: ?i64 = null,
    host: ?@import("approval.zig").Host = null,

    pub fn parse(root: Root, args: std.json.Value) !Command {
        const text = try wire.str(args, "command") orelse return error.MissingCommand;
        if (text.len > 128 * 1024 or std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.InvalidCommand;
        var cmd: Command = .{ .root = root, .text = text };
        if (wire.field(args, "timeout")) |value| {
            const value_s: f64 = switch (value) {
                .integer => @floatFromInt(value.integer),
                .float => value.float,
                else => return error.InvalidTimeout,
            };
            if (!std.math.isFinite(value_s) or value_s <= 0 or value_s * 1000 > std.math.maxInt(i32)) return error.InvalidTimeout;
            cmd.timeout_ms = @intFromFloat(@ceil(value_s * 1000));
        }
        return cmd;
    }

    pub fn run(self: Command, a: Allocator, mailbox: *rt.Mailbox, key: rt.Ticket) !rt.Result {
        try mailbox.cancel.check();
        // A forced shutdown must also wait for unfinished spill files to be discarded.
        _ = os.live_children.fetchAdd(1, .seq_cst);
        defer os.childFinished();
        var pool = std.heap.ArenaAllocator.init(mailbox.gpa);
        defer pool.deinit();
        const scratch = pool.allocator();
        var stream: Stream = .{ .capture = .{ .a = scratch }, .mailbox = mailbox, .key = key };
        defer stream.capture.deinit();
        const text = try scratch.dupeSentinel(u8, self.text, 0);
        const argv = [_:null]?[*:0]const u8{ "/bin/bash", "--noprofile", "--norc", "-c", "--", text.ptr };
        try self.root.verify();
        if (self.host) |host| try host.check();
        const result = try child.run(scratch, .{ .dir = self.root.fd, .argv = &argv, .timeout_ms = self.timeout_ms }, mailbox.cancel, &stream);
        // The command outcome is fixed before the spill file is closed or reported.
        stream.capture.finish(result.output_closed) catch |err| return if (result.cleanup_unknown) error.ProcessOutcomeUnknown else err;
        return self.render(a, &stream.capture, result) catch |err| return if (result.cleanup_unknown) error.ProcessOutcomeUnknown else err;
    }

    fn render(self: Command, a: Allocator, capture: *const output.Capture, result: child.Result) !rt.Result {
        const view = capture.snapshot();
        var text: Bytes = if (view.content.len == 0 and result.reason == .exited) "(no output)" else view.content;
        var details: ?wire.Raw = null;
        if (view.truncated or capture.failure != null) {
            const note = if (capture.failure) |why| try a.print("Could not save the full output: {s}", .{why}) else try a.print("Full output: {s}", .{capture.path.?});
            const shown: Bytes = if (!view.truncated) "Output incomplete" else if (view.lastLinePartial) try a.print("Showing last {d} bytes of a long line", .{view.outputBytes}) else try a.print("Showing lines {d}-{d} of {d}", .{ view.totalLines + 1 - view.outputLines, view.totalLines, view.totalLines });
            text = try a.print("{s}{s}[{s}. {s}]", .{ text, if (text.len == 0) @as(Bytes, "") else "\n\n", shown, note });
            details = .{ .bytes = try wire.encode(a, .{ .truncation = view, .fullOutputPath = capture.path, .fullOutputError = capture.failure }) };
        }
        const status: Bytes = switch (result.reason) {
            .exited => if (result.exit_code == 0) "" else try a.print("Command exited with code {d}", .{result.exit_code}),
            .aborted => "Command aborted",
            .inherited => try a.print("The shell exited with code {d}; background processes exceeded the output grace period.", .{result.exit_code}),
            .timeout => blk: {
                const message = try a.print("Command timed out after {d} seconds", .{seconds(self.timeout_ms.?)});
                if (result.exited_after_ms) |at| {
                    if (at < self.timeout_ms.?) break :blk try a.print("{s}. The shell exited with code {d} after {d} seconds, but background processes held the output pipe open until timeout.", .{ message, result.exit_code, seconds(at) });
                }
                break :blk message;
            },
        };
        if (status.len != 0) {
            text = if (text.len == 0) status else try a.print("{s}\n\n{s}", .{ text, status });
        } else if (details == null and view.content.len != 0) {
            // The unformatted success path still borrows the capture's shorter-lived arena.
            text = try a.dupe(u8, view.content);
        }
        if (result.cleanup_unknown) text = try a.print("{s}\n\nShell exit code {d}; process cleanup unconfirmed. Check before retrying.", .{ text, result.exit_code });
        const full = try capture.full(a);
        const clipped = full.truncated or !result.output_closed;
        const structured = try wire.encode(a, .{
            .output = full.output,
            .truncated = clipped,
            .full_output_path = if (clipped) capture.path else null,
            .full_output_error = if (clipped) capture.failure else null,
            .exit_code = result.exit_code,
            .wall_time_seconds = seconds(result.elapsed_ms),
            .shell_exit_ms = result.exited_after_ms,
            .output_closed_ms = result.output_closed_after_ms,
            .reason = result.reason,
            .output_closed = result.output_closed,
            .cleanup_unknown = result.cleanup_unknown,
            .raw_bytes = capture.raw,
        });
        return .{ .text = text, .structured = .{ .json = .{ .bytes = structured } }, .details = details, .is_error = status.len != 0 or result.cleanup_unknown, .aborted = result.reason == .aborted and !result.cleanup_unknown, .process_unknown = result.cleanup_unknown };
    }
};

fn seconds(ms: i64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000;
}

test "a timed out writer retains the leader's status and incomplete capture is never a success" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cmd = Command{ .root = undefined, .text = "", .timeout_ms = 250 };
    for ([_]bool{ true, false }) |closed| {
        var capture = output.Capture{ .a = a };
        defer capture.deinit();
        try capture.push("before");
        try capture.finish(closed);
        const result = try cmd.render(a, &capture, .{
            .reason = .timeout,
            .exit_code = 9,
            .elapsed_ms = 260,
            .exited_after_ms = 25,
            .output_closed_after_ms = if (closed) 255 else null,
            .output_closed = closed,
            .cleanup_unknown = !closed,
        });
        try t.expect(result.is_error and result.process_unknown == !closed);
        try t.expect(std.mem.find(u8, result.text, "shell exited with code 9") != null);
        const detail = try wire.parse(a, result.structured.?.json.bytes);
        try t.expectEqual(9, (try wire.number(detail, "exit_code")).?);
        try t.expectEqual(25, (try wire.number(detail, "shell_exit_ms")).?);
        try t.expectEqual(@as(?u64, if (closed) 255 else null), try wire.number(detail, "output_closed_ms"));
        try t.expectEqualStrings("before", (try wire.str(detail, "output")).?);
        if (!closed) {
            try t.expect(try wire.str(detail, "full_output_path") == null);
            try t.expectEqualStrings("OutputIncomplete", (try wire.str(detail, "full_output_error")).?);
        }
    }
}

const Stream = struct {
    capture: output.Capture,
    mailbox: *rt.Mailbox,
    key: rt.Ticket,
    next: i64 = 0,

    pub fn push(self: *Stream, bytes: Bytes) !void {
        try self.capture.push(bytes);
        const now = os.nowMs(.MONOTONIC);
        if (now < self.next or self.mailbox.cancel.stopped()) return;
        self.next = now + 100;
        self.mailbox.preview(self.key, self.capture.snapshot().content) catch |err| {
            if (err != error.Aborted) return err;
        };
    }
};
