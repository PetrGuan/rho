//! After ordinary Escape expiry, only a terminal reply can still claim the ESC.
const std = @import("std");
const Reports = @import("../platform/colors.zig").Reports;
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

fn classify(p: *const Reports, text: Bytes) Decision {
    if (text[0] == '[') {
        if (text.len == 1) return .wait;
        if (text[1] != '?') return .literal;
        const last = text[text.len - 1];
        if (text.len == 2 or std.ascii.isDigit(last) or last == ';') return .wait;
        const report = csi(text[1 .. text.len - 1], last) orelse return .literal;
        return switch (report) {
            .dark, .light => if (p.automatic) .report else .literal,
            .attributes, .kitty => if (p.pending != null) .report else .literal,
        };
    }
    if (text[0] != ']' or p.pending == null) return .literal;
    // Do not suppress cancellation at the first ESC of ST: it could start an encoded Enter.
    const last = text[text.len - 1];
    if (text.len >= 2 and text[text.len - 2] == 27) return if (last == '\\') .report else .literal;
    if (std.mem.startsWith(u8, text, "]7501;?")) {
        if (text.len == "]7501;?".len or last == 27) return .wait;
        return if (last == 7) .report else .literal;
    }
    const decision = osc(p, text);
    return if (decision == .report and last == 27) .wait else decision;
}

/// Look for an actual reply, not just a common prefix like `]4;` after a cancelled edit.
pub fn osc(p: ?*const Reports, text: Bytes) Decision {
    if (std.mem.startsWith(u8, "]7501;?", text)) return if (text.len == "]7501;?".len) .report else .wait;
    if (p == null or p.?.pending == null) return .literal;
    for ([_]Bytes{ "]10;", "]11;", "]4;" }) |prefix| {
        if (std.mem.startsWith(u8, prefix, text)) return .wait;
        const body = std.mem.cutPrefix(u8, text, prefix) orelse continue;
        const last = body[body.len - 1];
        if (last == 7 or last == 27) return .report;
        if (prefix[1] == '4' and std.mem.findScalar(u8, body, ';') == null) return if (body.len <= 3 and std.ascii.isDigit(last)) .wait else .literal;
        if (std.ascii.isHex(last) or std.mem.findScalar(u8, " \t#;:/rRgG", last) != null) return .wait;
    }
    return .literal;
}

pub const Result = struct { decision: Decision, taken: usize };

/// Reuse the still-empty ESC buffer. An unmatched control is left for ordinary key handling.
pub fn probe(p: ?*const Reports, gap: i64, buffer: []u8, len: *usize, input: Bytes) Result {
    const expired: Result = .{ .decision = .literal, .taken = 0 };
    const reports = p orelse return expired;
    if (gap >= 150 or (!reports.automatic and reports.pending == null)) return expired;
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
    wanted: []const Key,
    pub fn key(self: *Probe, v: Key) !void {
        try std.testing.expect(self.index < self.wanted.len);
        try std.testing.expectEqualDeep(self.wanted[self.index], v);
        self.index += 1;
    }
};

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
        try std.testing.expectEqual([3]u8{ 255, 136, 68 }, reports.current.bg.?);
        try std.testing.expect(reports.current.scheme == .light and reports.refresh);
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
