//! Framing, key events and paste cancellation. Pi tui/src/{stdin-buffer,keys}.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const Parser = @import("input.zig").Parser;
const Probe = @import("color_reply.zig").Probe;
const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
const Reports = @import("../platform/colors.zig").Reports;

test "reverse Tab never becomes a forward completion or a held menu confirmation" {
    const bytes = "\x1b[Z\x1b[1;2Z\x1b[27;2;9~\x1b[9;2:1u\x1b[9;2:2u\x1b[9;2:3u\t";
    for (0..bytes.len + 1) |cut| {
        var p = Parser{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q = Probe{ .wanted = &.{ .backtab, .backtab, .backtab, .backtab, .tab } };
        try p.feed(bytes[0..cut], 0, &q);
        try p.feed(bytes[cut..], 1, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "reverse Tab cannot replace the key that returned focus from history" {
    const Handoff = struct {
        parser: *Parser,
        pub fn key(self: @This(), k: @import("input.zig").Key) !void {
            if (k != .escape or self.parser.handoff != .view) return error.UnexpectedKey;
            self.parser.discardKey(k);
            self.parser.dismissedEscape();
        }
    };
    for ([_][]const u8{ "\x1b[Z", "\x1b[9;2:1u", "\x1b[27;2;9~" }) |bytes| {
        var delayed = Parser{ .gpa = std.testing.allocator, .handoff = .view };
        defer delayed.deinit();
        delayed.returned_by = .{ .key = .text, .encoding = .legacy, .code = 'q' };
        const handoff = Handoff{ .parser = &delayed };
        try delayed.feed(bytes[0..1], 0, handoff);
        try delayed.expire(200, handoff);
        delayed.discardPartial();
        delayed.handoff = .none;
        try delayed.feed(bytes[1..], 201, handoff);
        try std.testing.expect(!delayed.check_submission and delayed.held(.{ .text = "q" }));
        for (1..bytes.len + 1) |cut| {
            var p = Parser{ .gpa = std.testing.allocator, .handoff = .view };
            defer p.deinit();
            p.returned_by = .{ .key = .text, .encoding = .legacy, .code = 'q' };
            var q = Probe{ .wanted = &.{} };
            try p.feed(bytes[0..cut], 0, &q);
            p.discardPartial();
            p.handoff = .none;
            try p.feed(bytes[cut..], 1, &q);
            try std.testing.expect(!p.check_submission and p.returned_by != null and p.returned_by.?.code == 'q');
        }
    }
}

test "an unfinished CSI inside a reply holds work until cancellation or a bounded timeout" {
    for ([_]bool{ false, true }) |timeout| {
        var reports: Reports = .{};
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var q: Probe = .{ .wanted = if (timeout) &.{} else &.{.interrupt} };
        try p.feed("\x1b]11;rgb:f/\x1b[99;5", 0, &q);
        try p.expire(149, &q);
        try std.testing.expect(p.waitingForEscape());
        if (timeout) {
            try p.expire(150, &q);
            try std.testing.expectEqual(1, q.guards);
            p.consumedTimeout();
            try std.testing.expect(!p.waitingForEscape());
        }
        try p.feed("uf/f\x07", if (timeout) 200 else 149, &q);
        try std.testing.expect(!p.waitingForEscape() and q.index == q.wanted.len);
        reports.fence();
        try std.testing.expect(reports.current.bg != null);
    }
}

test "a Kitty release across a view handoff belongs to the interrupted OSC" {
    const release = "\x1b[99;5:3u";
    for (0..release.len + 1) |cut| {
        var reports: Reports = .{};
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports, .in_view = true };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .interrupt, .{ .text = "/" } } };
        try p.feed("\x1b]11;rgb:f/\x1b[99;5:1u", 0, &q);
        p.in_view = false;
        p.handoff = .view;
        try p.feed(release[0..cut], 1, &q);
        p.discardPartial();
        p.handoff = .none;
        try p.feed(release[cut..], 2, &q);
        try p.feed("f/f\x07/", 3, &q);
        reports.fence();
        try std.testing.expect(reports.current.bg != null and q.index == q.wanted.len);
    }
}

test "keyboard negotiation does not drop literal text after a delayed Escape" {
    for ([_]i64{ 75, 151, 400 }) |arrival| {
        var reports: Reports = .{};
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .escape, .{ .text = "]" }, .{ .text = "11;abc" }, .kitty } };
        try p.feed("\x1b", 0, &q);
        try p.feed("]11;abc\x1b", 75, &q);
        if (arrival == 400) try p.expire(160, &q);
        try p.feed("[?7u", arrival, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "Ctrl+C drops pre-cancel literal replay without abandoning a valid ST" {
    for ([_]bool{ false, true }) |complete| {
        var reports: Reports = .{};
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .escape, .interrupt, .{ .text = "/" } } };
        try p.feed("\x1b", 0, &q);
        try p.feed(if (complete) "]11;#ffffff\x1b" else "]11;abc\x1b", 75, &q);
        try p.feed("\x03", 151, &q);
        try p.feed(if (complete) "\\/" else "/", 200, &q);
        reports.fence();
        try std.testing.expectEqual(complete, reports.current.bg != null);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "encoded interruption preserves a tentative OSC body and both halves of ST" {
    for ([_][]const u8{ "\x1b[99;5u", "\x1b[27;5;99~", "\x1b[99;5:1u\x1b[99;5:3u" }) |key| {
        for ([_]bool{ false, true }) |inside_st| {
            var reports: Reports = .{};
            reports.start();
            try std.testing.expect(reports.request(0));
            var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
            defer p.deinit();
            var q: Probe = .{ .wanted = if (inside_st)
                &.{ .interrupt, .{ .text = "/" } }
            else
                &.{ .escape, .interrupt, .{ .text = "/" } } };
            if (inside_st) {
                try p.feed("\x1b]11;#ffffff\x1b", 0, &q);
            } else {
                try p.feed("\x1b", 0, &q);
                try p.feed("]11;rgb:f/", 75, &q);
            }
            for (key) |b| try p.feed(&.{b}, 76, &q);
            try p.feed(if (inside_st) "\\/" else "f/f\x07/", 77, &q);
            reports.fence();
            try std.testing.expectEqual([3]u8{ 255, 255, 255 }, reports.current.bg.?);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "Kitty repeats still edit and scroll but cannot confirm or switch focus" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var sink: Probe = .{ .wanted = &.{ .enter, .{ .text = "x" }, .{ .text = "x" }, .page_up, .page_up, .enter } };
    try p.feed("\x1b[13;1:1u\x1b[13;1:2u\x1b[13;1:3u\x1b[57414;1:2u\x1b[109;5:2u\x1b[9;1:2u\x1b[57369;1:2u\x1b[27;1:2u", 0, &sink);
    try p.feed("x\x1b[120;1:2u\x1b[120;1:3u\x1b[120;1:2u\x1b[5~\x1b[57354;1:2u\x1b[13;1:1u", 1, &sink);
    try std.testing.expectEqual(sink.wanted.len, sink.index);
}

test "split viewport keys stay distinct from releases and from bracketed paste text" {
    const bytes = "\x1b[17~\x1b[5~\x1b[6~\x1b[57369u\x1b[57369;1:3u\x1b[200~\x1b[17~\x1b[201~";
    for (0..bytes.len + 1) |cut| {
        var p = Parser{ .gpa = std.testing.allocator };
        defer p.deinit();
        var sink = Probe{ .wanted = &.{ .transcript, .page_up, .page_down, .transcript, .{ .paste = "\x1b[17~" } } };
        try p.feed(bytes[0..cut], 0, &sink);
        try p.feed(bytes[cut..], 1, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "modifyOtherKeys and CSI-u agree on cancellation, EOF and Alt+Enter" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .interrupt, .eof, .newline, .newline, .eof, .interrupt } };
    try p.feed("\x1b[27;5;99~\x1b[27;5;100~\x1b[27;3;13~\x1b[13;3u\x1b[100;5u\x1b[99;5u", 10, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "oversized paste discards even control characters through a fragmented terminator" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "x" } } };
    try p.feed("\x1b[200~", 0, &q);
    const part: [65536]u8 = @splat('a');
    for (0..limits.max.frame / part.len) |_| try p.feed(&part, 1, &q);
    try p.feed("x\r\n\x03\x04\x1b[20", 2, &q);
    try p.feed("1~x", 3, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "an interrupt while pasting never turns a pending suffix into commands" {
    for (1..paste_start.len) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "x" } } };
        try p.feed(paste_start[0..cut], 0, &q);
        p.interrupt();
        try p.expire(100, &q);
        try p.feed(paste_start[cut..], 101, &q);
        try p.feed("do not submit\r\n\x1b[201~x", 102, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
    for (0..paste_end.len) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "y" } } };
        try p.feed("\x1b[200~", 0, &q);
        try p.feed(paste_end[0..cut], 1, &q);
        p.interrupt();
        if (cut == 0) try p.feed("do not submit\r\n", 2, &q);
        try p.feed(paste_end[cut..], 3, &q);
        try p.feed("y", 4, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "a lone escape expires once; resetting cancels the pending key and unterminated paste" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .escape, .{ .text = "a" } } };
    try p.feed("\x1b", 10, &q);
    try p.expire(44, &q);
    try std.testing.expectEqual(0, q.index);
    try p.expire(45, &q);
    try p.feed("\x1b[200~\na", 100, &q);
    p.reset();
    try p.feed("a\x1b", 120, &q);
    p.reset();
    try p.expire(300, &q);
    try std.testing.expectEqual(2, q.index);
}
