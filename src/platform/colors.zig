//! Terminal color queries share the keyboard handshake's trailing DA1 fence.
// Pi tui/src/{terminal-colors,tui}.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const Bytes = []const u8;
pub const Rgb = [3]u8;
pub const Scheme = enum { light, dark };

pub const Accent = union(enum) {
    foreground,
    ansi: u8,
    indexed: u8,
    rgb: Rgb,

    pub fn bold(self: Accent, buf: *[24]u8) Bytes {
        return switch (self) {
            .foreground => "\x1b[1;39m",
            .ansi => |index| std.fmt.bufPrint(buf, "\x1b[1;3{d}m", .{index}),
            .indexed => |index| std.fmt.bufPrint(buf, "\x1b[1;38;5;{d}m", .{index}),
            .rgb => |v| std.fmt.bufPrint(buf, "\x1b[1;38;2;{d};{d};{d}m", .{ v[0], v[1], v[2] }),
        } catch unreachable;
    }
};
const foreground = 16;
const background = 17;
const palette_mask = 0xffff;
const all = 0x3ffff;

pub const enable = "\x1b[?2031h";
pub const disable = "\x1b[?2031l";
pub const query = blk: {
    var value: Bytes = "\x1b]10;?\x07\x1b]11;?\x07";
    for (0..16) |i| value = value ++ std.fmt.comptimePrint("\x1b]4;{d};?\x07", .{i});
    break :blk value ++ "\x1b[c";
};

fn channel(hex: Bytes) ?u8 {
    if (hex.len == 0 or hex.len > 4) return null;
    var n: u32 = 0;
    var max: u32 = 0;
    for (hex) |b| {
        n = n * 16 + (std.fmt.charToDigit(b, 16) catch return null);
        max = max * 16 + 15;
    }
    return @intCast((n * 255 + max / 2) / max);
}

fn color(raw: Bytes) ?Rgb {
    var value = std.mem.trim(u8, raw, " \t");
    if (std.mem.cutPrefix(u8, value, "#")) |hex| {
        if (hex.len != 6 and hex.len != 12) return null;
        const n = hex.len / 3;
        return .{ channel(hex[0..n]) orelse return null, channel(hex[n..][0..n]) orelse return null, channel(hex[2 * n ..]) orelse return null };
    }
    const alpha = std.ascii.startsWithIgnoreCase(value, "rgba:");
    if (alpha) value = value[5..] else if (std.ascii.startsWithIgnoreCase(value, "rgb:")) value = value[4..];
    var parts = std.mem.splitScalar(u8, value, '/');
    var rgb: Rgb = undefined;
    for (&rgb) |*ch| ch.* = channel(parts.next() orelse return null) orelse return null;
    if (alpha) if (parts.next()) |s| {
        _ = channel(s) orelse return null;
    };
    return if (parts.next() != null) null else rgb;
}

pub fn paletteIndex(text: Bytes) ?u4 {
    if (text.len == 0 or text.len > 3) return null;
    for (text) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(u4, text, 10) catch null;
}

const Reply = struct { slot: u5, rgb: Rgb };
pub fn parse(body: Bytes) ?Reply {
    const first = std.mem.cutScalar(u8, body, ';') orelse return null;
    var value = first[1];
    const slot: u5 = if (std.mem.eql(u8, first[0], "10")) foreground else if (std.mem.eql(u8, first[0], "11")) background else blk: {
        if (!std.mem.eql(u8, first[0], "4")) return null;
        const second = std.mem.cutScalar(u8, value, ';') orelse return null;
        value = second[1];
        break :blk paletteIndex(second[0]) orelse return null;
    };
    return .{ .slot = slot, .rgb = color(value) orelse return null };
}

pub const Colors = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    palette: ?[16]Rgb = null,
    scheme: ?Scheme = null,
};
const Batch = struct {
    deadline: i64,
    seen: u32 = 0,
    applied: u32 = 0,
    values: [18]Rgb = undefined,
};

pub const Reports = struct {
    live: bool = false,
    keyboard_pending: bool = false,
    status_pending: bool = false,
    automatic: bool = false,
    refresh: bool = false,
    older: bool = false,
    pending: ?Batch = null,
    current: Colors = .{},
    changed: bool = false,

    pub fn start(self: *Reports) void {
        self.* = .{ .live = true, .keyboard_pending = true, .automatic = self.automatic, .refresh = true, .changed = true };
    }
    pub fn stop(self: *Reports) void {
        self.* = .{ .automatic = self.automatic };
    }
    // Replies are untagged. Retire a superseded batch at its DA1, not on timeout.
    // Coalesce further changes while both fences are outstanding.
    pub fn request(self: *Reports, now: i64) bool {
        if (!self.live or !self.refresh or self.older) return false;
        self.older = self.pending != null;
        self.pending = .{ .deadline = now + 100 };
        self.refresh = false;
        return true;
    }
    pub fn appearance(self: *Reports, scheme: Scheme) void {
        if (!self.live or !self.automatic) return;
        if (self.current.scheme != scheme) {
            self.current.scheme = scheme;
            self.changed = true;
        }
        self.refresh = true; // Same appearance, possibly a new palette.
    }
    pub fn expectsOsc(self: *const Reports, body: Bytes) bool {
        return (self.status_pending and std.mem.eql(u8, body, "7501;?")) or (self.pending != null and parse(body) != null);
    }
    pub fn osc(self: *Reports, body: Bytes) void {
        if (self.pending == null or self.older or self.refresh) return;
        const batch = &self.pending.?;
        const reply = parse(body) orelse return;
        const bit = @as(u32, 1) << reply.slot;
        if (batch.seen & bit != 0) return;
        batch.seen |= bit;
        batch.values[reply.slot] = reply.rgb;
    }
    pub fn fence(self: *Reports) void {
        if (self.older) {
            self.older = false;
            return;
        }
        if (self.pending) |*batch| self.apply(batch);
        self.pending = null;
    }
    fn apply(self: *Reports, batch: *Batch) void {
        if (self.refresh or self.older or batch.applied == batch.seen) return;
        batch.applied = batch.seen;
        var next = self.current;
        if (batch.seen & (1 << foreground) != 0) next.fg = batch.values[foreground];
        if (batch.seen & (1 << background) != 0) next.bg = batch.values[background];
        if (batch.seen & palette_mask == palette_mask) next.palette = batch.values[0..16].*;
        if (!std.meta.eql(self.current, next)) {
            self.current = next;
            self.changed = true;
        }
    }
    pub fn updated(self: *Reports, now: i64) bool {
        if (self.pending) |*batch| {
            if (batch.seen == all or now >= batch.deadline) self.apply(batch);
        }
        defer self.changed = false;
        return self.changed;
    }
};

test "OSC colors normalize each channel independently and reject extra fields" {
    const t = std.testing;
    try t.expectEqual(Reply{ .slot = 3, .rgb = .{ 255, 128, 0 } }, parse("4;003;RgBa:F/8000/000/ff").?);
    try t.expectEqual(Reply{ .slot = foreground, .rgb = .{ 0, 255, 128 } }, parse("10;#0000FfFf8080").?);
    try t.expectEqual(Reply{ .slot = background, .rgb = .{ 17, 34, 51 } }, parse("11; 1/22/333 ").?);
    for ([_]Bytes{ "4;16;#abcdef", "4;+3;#abcdef", "11;#abc", "11;0/0/a/b", "10;rgb:f//0", "10;0/00000/0", "10;rgba:1/2/3/!", "4;0;#abcdef\x1b[0m" }) |s| try t.expect(parse(s) == null);
}

test "partial colors at timeout, late complete palette, duplicate reports and disposal" {
    const t = std.testing;
    var r: Reports = .{ .automatic = true };
    r.start();
    try t.expect(r.request(1) and r.updated(1));
    r.osc("11;#123456");
    r.osc("11;#ffffff");
    try t.expect(!r.updated(100) and r.current.bg == null);
    try t.expect(r.updated(101));
    try t.expectEqual(Rgb{ 18, 52, 86 }, r.current.bg.?);
    for (0..16) |i| {
        var buf: [32]u8 = undefined;
        r.osc(try std.fmt.bufPrint(&buf, "4;{d};#ffff00", .{i}));
        try t.expectEqual(i == 15, r.updated(250));
    }
    r.fence();
    r.appearance(.dark);
    try t.expect(r.updated(260) and r.request(260));
    r.osc("11;#123456");
    r.fence();
    try t.expect(!r.updated(300) and r.current.palette != null);
    r.stop();
    r.osc("10;#000000");
    r.appearance(.light);
    r.fence();
    try t.expect(!r.updated(999) and !r.request(999));
}

test "only the latest query can publish across overlapping appearance notifications" {
    const t = std.testing;
    var r: Reports = .{ .automatic = true };
    r.start();
    try t.expect(r.request(0));
    r.appearance(.light);
    try t.expect(r.request(110));
    r.appearance(.dark);
    try t.expect(!r.request(111));
    r.osc("11;#000000");
    r.fence();
    try t.expect(r.request(222));
    r.osc("11;#ffffff");
    r.fence();
    try t.expect(r.current.bg == null);
    r.osc("11;#222222");
    r.fence();
    try t.expectEqual(Rgb{ 34, 34, 34 }, r.current.bg.?);
}
