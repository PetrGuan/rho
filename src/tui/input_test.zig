//! Framing, key events and paste cancellation. Pi tui/src/{stdin-buffer,keys}.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const Parser = @import("input.zig").Parser;
const Probe = @import("color_reply.zig").Probe;
const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";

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
