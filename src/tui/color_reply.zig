//! After ordinary Escape expiry, only a terminal reply can still claim the ESC.
const std = @import("std");
const colors = @import("../platform/colors.zig");
const Reports = colors.Reports;
const Bytes = []const u8;
const Decision = enum { wait, report, literal };

pub fn csi(params: Bytes, final: u8) ?enum { attributes, kitty, dark, light } {
    const fields = std.mem.cutPrefix(u8, params, "?") orelse return null;
    if (final == 'n') {
        if (std.mem.eql(u8, fields, "997;1")) return .dark;
        if (std.mem.eql(u8, fields, "997;2")) return .light;
        return null;
    }
    if (final != 'c' and final != 'u') return null;
    var groups = std.mem.splitScalar(u8, fields, ';');
    while (groups.next()) |group| {
        if (group.len == 0) return null;
        for (group) |b| if (!std.ascii.isDigit(b)) return null;
        if (final == 'u') return if (groups.next() == null) .kitty else null;
    }
    return .attributes;
}

pub fn possiblePrivate(p: ?*const Reports, text: Bytes) bool {
    const fields = std.mem.cutPrefix(u8, text, "?") orelse return false;
    if (p) |session| {
        if (session.automatic and (std.mem.startsWith(u8, "997;1", fields) or std.mem.startsWith(u8, "997;2", fields))) return true;
        if (session.pending == null and !session.keyboard_pending) return false;
    }
    var digit = false;
    for (fields) |b| {
        if (b == ';' and (!digit or (p != null and p.?.pending == null))) return false;
        digit = std.ascii.isDigit(b);
        if (!digit and b != ';') return false;
    }
    return true;
}

/// Both the grace period and an already-dismissed Escape need the same complete reply.
pub fn classify(p: ?*const Reports, text: Bytes) Decision {
    if (text[0] == '[') {
        if (text.len == 1) return .wait;
        if (text[1] != '?') return .literal;
        const last = text[text.len - 1];
        if (text.len == 2 or std.ascii.isDigit(last) or last == ';') return if (possiblePrivate(p, text[1..])) .wait else .literal;
        const report = csi(text[1 .. text.len - 1], last) orelse return .literal;
        return switch (report) {
            .dark, .light => if (p != null and p.?.automatic) .report else .literal,
            .attributes => if (p == null or p.?.pending != null) .report else .literal,
            .kitty => if (p == null or p.?.keyboard_pending) .report else .literal,
        };
    }
    if (text[0] != ']') return .literal;
    // Do not suppress cancellation at the first ESC of ST: it could start an encoded Enter.
    const last = text[text.len - 1];
    const st = text.len >= 2 and text[text.len - 2] == 27;
    if (st and last != '\\') return .literal;
    if (st or last == 7) {
        const body = text[1 .. text.len - 1 - @intFromBool(st)];
        const expected = if (p) |session| session.expectsOsc(body) else std.mem.eql(u8, body, "7501;?");
        return if (expected) .report else .literal;
    }
    return if (possibleOsc(p, text[1..])) .wait else .literal;
}

pub fn possibleOsc(p: ?*const Reports, text: Bytes) bool {
    if ((p == null or p.?.status_pending) and std.mem.startsWith(u8, "7501;?\x1b", text)) return true;
    if (p == null or p.?.pending == null) return false;
    for ([_]Bytes{ "10;", "11;", "4;" }) |prefix| {
        if (std.mem.startsWith(u8, prefix, text)) return true;
        var body = std.mem.cutPrefix(u8, text, prefix) orelse continue;
        if (prefix[0] == '4') {
            const id = std.mem.sliceTo(body, ';');
            if (colors.paletteIndex(id) == null) return false;
            if (body.len == id.len) return true;
            body = body[id.len + 1 ..];
        }
        for (body) |b| if (!std.ascii.isHex(b) and std.mem.findScalar(u8, " \t#:/rRgG\x1b", b) == null) return false;
        return true;
    }
    return false;
}

// A signal cancels a draft, not the terminal's reply. Keep its prefix separately
// from the point where fresh typed bytes must be replayed on a mismatch.
pub fn interrupted(p: ?*const Reports, buf: []u8, n: usize, osc: bool) ?usize {
    if (p == null or n + 1 >= buf.len) return null;
    if (!(if (osc) possibleOsc(p, buf[0..n]) else possiblePrivate(p, buf[0..n]))) return null;
    std.mem.copyBackwards(u8, buf[1..][0..n], buf[0..n]);
    buf[0] = if (osc) ']' else '[';
    return n + 1;
}

pub const Result = struct { decision: Decision, taken: usize };

/// Reuse the still-empty ESC buffer. An unmatched control is left for ordinary key handling.
pub fn probe(p: ?*const Reports, gap: i64, buffer: []u8, len: *usize, input: Bytes) Result {
    const expired: Result = .{ .decision = .literal, .taken = 0 };
    const reports = p orelse return expired;
    if (gap >= 150 or (len.* == 0 and !reports.automatic and reports.pending == null)) return expired;
    for (input, 0..) |b, i| {
        buffer[len.*] = b;
        const decision = classify(reports, buffer[0 .. len.* + 1]);
        if (decision == .literal) return .{ .decision = .literal, .taken = i };
        len.* += 1;
        if (decision == .report) return .{ .decision = .report, .taken = i + 1 };
        if (len.* == buffer.len) return .{ .decision = .literal, .taken = i + 1 };
    }
    return .{ .decision = .wait, .taken = input.len };
}

const Parser = @import("input.zig").Parser;
const Key = @import("input.zig").Key;
pub const Probe = struct {
    index: usize = 0,
    guards: usize = 0,
    wanted: []const Key,
    pub fn key(self: *Probe, v: Key) !void {
        if (v == .report_guard or v == .report_timeout) {
            self.guards += 1;
            return;
        }
        try std.testing.expect(self.index < self.wanted.len);
        try std.testing.expectEqualDeep(self.wanted[self.index], v);
        self.index += 1;
    }
};

test "CSI, OSC, aborted replies, UTF-8, bracketed paste and Kitty alternate layout survive any cut" {
    const raw = "\x1b]7501;?\x1b\\\x1b[?7u\x1b[?1;2c\x1b]11;blah\x18A\x1bPxyz\x1a月\x1b[200~x\r\ny🍎\x1b[201~\x1b[1089::99;5u\x1b[99;5:3u\x1b[13;2u\x1b[D\r";
    const keys = [_]Key{ .status, .kitty, .attributes, .{ .text = "A" }, .{ .text = "月" }, .{ .paste = "x\r\ny🍎" }, .interrupt, .newline, .left, .enter };
    for (0..raw.len + 2) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &keys };
        if (cut <= raw.len) {
            try p.feed(raw[0..cut], 0, &q);
            try p.feed(raw[cut..], 1, &q);
        } else for (raw, 0..) |_, i| try p.feed(raw[i .. i + 1], @intCast(i), &q);
        try p.expire(500, &q);
        try std.testing.expectEqual(keys.len, q.index);
    }
}

test "OSC colors and scheme reports are not keys at any split, and stay literal inside paste" {
    const raw = "\x1b]10;rgb:0/0/0\x07\x1b]11;#ff8844\x1b\\\x1b[?1;2c\x1b[?997;2n";
    for (0..raw.len + 1) |cut| {
        var reports: Reports = .{ .automatic = true };
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var sink: Probe = .{ .wanted = &.{ .{ .paste = raw }, .attributes, .{ .text = "x" } } };
        try p.feed("\x1b[200~" ++ raw ++ "\x1b[201~", 10, &sink);
        try std.testing.expect(reports.current.scheme == null and reports.pending.?.seen == 0);
        try p.feed(raw[0..cut], 12, &sink);
        try p.expire(65, &sink);
        for (raw[cut..]) |b| try p.feed(&.{b}, 90, &sink);
        try p.feed("x", 91, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
        try std.testing.expectEqual(@as(usize, @intFromBool(cut > 0 and raw[cut - 1] == 27)), sink.guards);
        try std.testing.expectEqual([3]u8{ 255, 136, 68 }, reports.current.bg.?);
        try std.testing.expect(reports.current.scheme == .light and reports.refresh);
    }
}

test "a dismissed escape quarantines split keys and late replies without consuming new text" {
    for ([_]Bytes{ "\r", "\n", "\x08", "\x7f", "[13u", "[13;1:1u", "[27;1;13~", "[200~old\r\x1b[201~", "[A", "[1D", "[1;2C", "OF", "O1D", "[Z", "OP", "[1;2Q", "[I", "[O", "OM", "[?7u", "[?1;2c", "]7501;?\x1b\\" }) |suffix| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var sink: Probe = .{ .wanted = &.{ .escape, .{ .text = "x" } } };
        try p.feed("\x1b", 0, &sink);
        try p.expire(50, &sink);
        p.dismissedEscape();
        p.discardPartial();
        for (suffix) |byte| try p.feed(&.{byte}, 51, &sink);
        try p.feed("x", 60, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "draft handoff drops only the incomplete key across every byte boundary" {
    for ([_]Bytes{ "\x1b\r", "\x1b[13u", "\x1b[27;2;13~", "月", "\x1b[200~old\r/quit\r\x1b[201~" }) |sequence| {
        for (1..sequence.len) |cut| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = &.{ .{ .text = "x" }, .enter } };
            try p.feed(sequence[0..cut], 0, &q);
            p.discardPartial();
            try p.expire(200, &q);
            try p.feed(sequence[cut..], 201, &q);
            try p.feed("x\r", 202, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "an expired repeat of an Option chord cannot cancel or exit the restored editor" {
    var p: Parser = .{ .gpa = std.testing.allocator, .in_view = true };
    defer p.deinit();
    var sink: Probe = .{ .wanted = &.{ .review_restored, .review_restored, .review_restored } };
    try p.feed("\x1b\x04", 0, &sink);
    p.in_view = false;
    p.discardPartial();
    for ([_]i64{ 100, 200, 300 }, [_]Bytes{ "\x04", "d", "D" }) |at, tail| {
        try p.feed("\x1b", at, &sink);
        try p.expire(at + 50, &sink);
        try p.feed(tail, at + 60, &sink);
        try std.testing.expect(p.held(.eof));
    }
    try std.testing.expectEqual(sink.wanted.len, sink.index);
}

test "an unmatched suffix delivers a deferred editor Escape before fresh text" {
    for ([_]Bytes{ "n", "[g", "OK", "]0" }) |text| {
        var p: Parser = .{ .gpa = std.testing.allocator, .encoding = .csi };
        defer p.deinit();
        p.discardKey(.eof);
        p.encoding = .legacy;
        var sink: Probe = .{ .wanted = if (text.len == 1) &.{ .escape, .{ .text = text } } else &.{ .escape, .{ .text = text[0..1] }, .{ .text = text[1..] } } };
        try p.feed("\x1b", 10, &sink);
        try p.expire(60, &sink);
        try p.feed(text, 70, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "a new clear is not the terminator of a stale key" {
    for ([_]Bytes{ "\x1b", "\x1b[117;", "\x1bO", "\xe6\x9c", "\x1b]7501;?" }) |prefix| {
        for ([_]Bytes{ "\x1b[117;5u", "\x1b[27;5;117~", "\x15" }) |clear| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = &.{ .clear, .enter } };
            try p.feed(prefix, 0, &q);
            p.discardPartial();
            for (clear) |byte| try p.feed(&.{byte}, 100, &q);
            if (std.mem.startsWith(u8, prefix, "\x1b]") and clear.len == 1) try p.feed("old payload\r\x07", 100, &q);
            try p.feed("\r", 101, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "an ESC before the handoff still owns its suffix after an unterminated OSC" {
    for ([_]Bytes{ "[13u", "[27;1;13~", "\r", "\\" }) |suffix| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{.{ .text = "x" }} };
        try p.feed("\x1b]7501;?\x1b", 0, &q);
        p.discardPartial();
        try p.expire(40, &q);
        for (suffix) |byte| try p.feed(&.{byte}, 50, &q);
        try p.feed("x", 70, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "only editing controls cross an incomplete OSC, not payload, CR or LF" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .history_previous, .history_next, .clear, .undo, .home, .eof, .backspace, .kill, .interrupt, .{ .text = "x" } } };
    try p.feed("\x1b]7501;?", 0, &q);
    p.discardPartial();
    try p.feed("\x10\x0e\x15\x1f\x01\x04\x7f\x0b\x03junk\r\n\x07x", 42, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "a fresh ESC after a stale OSC admits ST only inside the key deadline" {
    for ([_]i64{ 34, 35, 36 }) |delay| {
        for ([_]bool{ false, true }) |poll| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = if (delay < 35) &.{.{ .text = "x" }} else &.{ .escape, .{ .text = "\\" }, .{ .text = "x" } } };
            try p.feed("\x1b]7501;?", 0, &q);
            p.discardPartial();
            try p.feed("\x1b", 100, &q);
            if (poll) try p.expire(100 + delay, &q);
            try p.feed("\\x", 100 + delay, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "new Escape after a stale OSC sees the same next bytes with and without a poll timeout" {
    for ([_]bool{ false, true }) |poll| {
        var reports: Reports = .{ .automatic = true };
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var sink: Probe = .{ .wanted = &.{ .escape, .{ .text = "x" }, .enter } };
        try p.feed("\x1b]7501;?", 0, &sink);
        p.discardPartial();
        try p.feed("\x1b", 50, &sink);
        if (poll) try p.expire(90, &sink);
        try p.feed("x\r", 90, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "a late bracket is tentative only until a non-report or deadline, including a cancelled paste" {
    var reports: Reports = .{ .automatic = true };
    reports.start();
    try std.testing.expect(reports.request(0));
    for ([_]Bytes{ "[x", "[?x", "]4;x", "]11;x" }) |text| {
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var keys: [8]Key = undefined;
        keys[0] = .escape;
        for (0..text.len) |i| keys[i + 1] = .{ .text = text[i..][0..1] };
        var sink: Probe = .{ .wanted = keys[0 .. text.len + 1] };
        try p.feed("\x1b", 0, &sink);
        for (text) |b| try p.feed(&.{b}, 75, &sink);
        try p.expire(150, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
    var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
    defer p.deinit();
    var sink: Probe = .{ .wanted = &.{.bad_paste} };
    try p.feed("\x1b", 0, &sink);
    try p.feed("[", 75, &sink);
    p.interrupt();
    try p.feed("200~do not send\r\x1b[201~", 80, &sink);
    try std.testing.expectEqual(1, sink.index);
}
