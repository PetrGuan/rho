//! Kitty graphics on an explicitly enabled alternate screen, never the main screen.
// Based on Pi tui/src/{terminal-image,components/image}.ts (MIT, Earendil Inc.).
const std = @import("std");
const Bytes = []const u8;
const Writer = std.Io.Writer;
const chunk = 4096;
pub const limit = 4;
pub const Slots = [limit]?Placement;
pub const Cleanup = [limit * 48 + 8]u8;

fn env(name: [*:0]const u8) Bytes {
    return std.mem.span(std.c.getenv(name) orelse return "");
}

pub fn enabled() bool {
    if (!std.mem.eql(u8, env("RHO_TERMINAL_IMAGES"), "kitty")) return false;
    const term = env("TERM");
    if (term.len == 0 or std.ascii.eqlIgnoreCase(term, "dumb") or std.ascii.startsWithIgnoreCase(term, "screen") or std.ascii.startsWithIgnoreCase(term, "tmux")) return false;
    for ([_][*:0]const u8{ "TMUX", "STY", "ZELLIJ", "ITERM_SESSION_ID" }) |name| if (env(name).len != 0) return false;
    const host = env("TERM_PROGRAM");
    if (host.len != 0) {
        for ([_]Bytes{ "kitty", "ghostty", "wezterm" }) |name| if (std.ascii.eqlIgnoreCase(name, host)) return true;
        return false; // An inherited KITTY_WINDOW_ID does not identify the inner terminal.
    }
    return std.mem.eql(u8, term, "xterm-kitty") or std.mem.eql(u8, term, "xterm-ghostty") or env("KITTY_WINDOW_ID").len != 0;
}

pub const Budget = struct {
    bytes: usize = 256 * 1024,
    pixels: usize = 4 * 1024 * 1024,

    /// Message data is borrowed while the session is idle. Recheck the entire APC
    /// alphabet at the output boundary, even for an image supplied by a Zig host.
    pub fn take(self: *Budget, mime: Bytes, data: Bytes) ?Image {
        if (!std.mem.eql(u8, mime, "image/png") or data.len > self.bytes or data.len < 60 or data.len % 4 != 0) return null;
        self.bytes -= data.len;
        const decoder = std.base64.standard.Decoder;
        var scratch: [chunk / 4 * 3]u8 = undefined;
        var image: Image = undefined;
        var rest = data;
        while (rest.len > 0) {
            const part = rest[0..@min(rest.len, chunk)];
            const n = decoder.calcSizeForSlice(part) catch return null;
            if (part.len < rest.len and n != scratch.len) return null;
            decoder.decode(scratch[0..n], part) catch return null;
            if (rest.len == data.len) {
                if (!std.mem.startsWith(u8, scratch[0..n], "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")) return null;
                const width = std.mem.readInt(u32, scratch[16..20], .big);
                const height = std.mem.readInt(u32, scratch[20..24], .big);
                if (width == 0 or height == 0 or width > self.pixels / height) return null;
                image = .{ .width = width, .height = height, .data = data };
            }
            rest = rest[part.len..];
        }
        self.pixels -= image.width * image.height;
        return image;
    }
};

pub const Box = struct { columns: usize, rows: usize };
pub const Image = struct {
    width: usize,
    height: usize,
    data: Bytes,

    // Between adjacent cell counts choose the smaller aspect-ratio distortion.
    fn nearest(n: usize, d: usize) usize {
        const upper = (n + d - 1) / d;
        return if (upper > 1 and n * n < (upper - 1) * upper * d * d) upper - 1 else upper;
    }
    pub fn fit(self: Image, columns: usize) Box {
        // Pi's default 9x18 cells, two columns of margin, at most 60x30 cells.
        const w = @max(1, @min(columns -| 2, 60));
        const h = (w + 1) / 2;
        return if (w * self.height <= 2 * h * self.width)
            .{ .columns = w, .rows = nearest(w * self.height, 2 * self.width) }
        else
            .{ .columns = nearest(2 * h * self.width, self.height), .rows = h };
    }
};

pub const Placement = struct {
    image: Image,
    box: Box,
    row: usize, // one-based terminal row
    hidden: usize,
    rows: usize,

    fn emit(self: Placement, w: *Writer, id: u32, upload: bool) !void {
        const action: Bytes = if (upload) "a=T,f=100" else "a=p";
        try w.print("\x1b[{d};1H\x1b_G{s},q=2,C=1,c={d},r={d},i={d}", .{ self.row, action, self.box.columns, self.rows, id });
        if (self.rows != self.box.rows) {
            const y = self.image.height * self.hidden / self.box.rows;
            const end = (self.image.height * (self.hidden + self.rows) + self.box.rows - 1) / self.box.rows;
            try w.print(",y={d},h={d}", .{ y, end - y });
        }
        if (!upload) return w.writeAll("\x1b\\");
        var data = self.image.data;
        while (data.len > 0) {
            if (data.len != self.image.data.len) try w.writeAll("\x1b_G");
            if (self.image.data.len > chunk) {
                if (data.len == self.image.data.len) try w.writeByte(',');
                try w.writeAll(if (data.len > chunk) "m=1" else "m=0");
            }
            const n = @min(data.len, chunk);
            try w.writeByte(';');
            try w.writeAll(data[0..n]);
            try w.writeAll("\x1b\\");
            data = data[n..];
        }
    }
};

/// Only numeric IDs survive an upload. Never delete another application’s graphics.
pub const Layer = struct {
    ids: [limit]u32 = @splat(0),
    serial: u32 = 0,
    writing: bool = false,

    pub fn deletions(self: *const Layer, buf: *Cleanup, keep: ?*const Slots) Bytes {
        var w = Writer.fixed(buf);
        if (self.writing) w.writeAll("\x1b\\") catch unreachable; // Close a partial APC before restoring the terminal.
        for (self.ids, 0..) |id, i| {
            if (id == 0) continue;
            const mode: u8 = if (keep != null and keep.?[i] != null) 'i' else 'I';
            w.print("\x1b_Ga=d,d={c},i={d},q=2\x1b\\", .{ mode, id }) catch unreachable;
        }
        return w.buffered();
    }
    pub fn erase(self: *Layer, term: anytype, keep: ?*const Slots) !void {
        if (self.serial == 0) return;
        var buf: Cleanup = undefined;
        const commands = self.deletions(&buf, keep);
        if (commands.len == 0) return;
        self.writing = true;
        try term.write(commands);
        self.writing = false;
        for (&self.ids, 0..) |*id, i| {
            if (keep == null or keep.?[i] == null) id.* = 0;
        }
    }
    pub fn draw(self: *Layer, term: anytype, gpa: std.mem.Allocator, placements: *const Slots) !void {
        var small: [1024]u8 = undefined;
        var extra: usize = 0;
        for (placements, 0..) |item, i| {
            const p = item orelse continue;
            if (self.ids[i] != 0) continue;
            const n = p.image.data.len;
            extra += n + 16 * ((n + chunk - 1) / chunk);
        }
        const buf = if (extra == 0) &small else try gpa.alloc(u8, small.len + extra);
        defer if (extra != 0) gpa.free(buf);
        var w = Writer.fixed(buf);
        for (placements, 0..) |item, i| {
            const p = item orelse continue;
            const upload = self.ids[i] == 0;
            if (upload) {
                if (self.serial == 0) std.c.arc4random_buf(std.mem.asBytes(&self.serial), @sizeOf(u32));
                while (true) {
                    self.serial = self.serial % 0x7fffffff + 1;
                    if (std.mem.findScalar(u32, &self.ids, self.serial) == null) break;
                }
                self.ids[i] = self.serial;
            }
            try p.emit(&w, self.ids[i], upload);
        }
        if (w.buffered().len == 0) return;
        // One bounded write deadline for the whole frame, not a new one per chunk.
        self.writing = true;
        try term.write(w.buffered());
        self.writing = false;
    }
};

const tiny = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=";

test "Kitty validates every chunk and rejects non-PNG, control bytes and over-budget data" {
    const t = std.testing;
    var budget: Budget = .{};
    var data: [chunk * 2]u8 = @splat('A');
    @memcpy(data[0..32], tiny[0..32]);
    for ([_]usize{ 0, chunk - 1, chunk, data.len - 1 }) |i| {
        const original = data[i];
        data[i] = 0x1b;
        try t.expect(budget.take("image/png", &data) == null);
        data[i] = original;
    }
    data[chunk - 1] = '=';
    try t.expect(budget.take("image/png", &data) == null);
    try t.expect(budget.take("image/jpeg", tiny) == null);
    budget = .{ .pixels = 1, .bytes = tiny.len };
    const image = budget.take("image/png", tiny).?;
    try t.expectEqual(Box{ .columns = 60, .rows = 30 }, image.fit(80));
    try t.expectEqual(Box{ .columns = 1, .rows = 1 }, image.fit(1));
    try t.expect(budget.pixels == 0 and budget.bytes == 0 and budget.take("image/png", tiny) == null);
}

test "partial Kitty output can be terminated and only owned IDs are freed" {
    const t = std.testing;
    var layer: Layer = .{ .serial = 0x7ffffffe };
    var budget: Budget = .{};
    const image = budget.take("image/png", tiny).?;
    var slots: Slots = @splat(null);
    slots[0] = .{ .image = image, .box = image.fit(12), .row = 2, .hidden = 0, .rows = 5 };
    slots[1] = .{ .image = image, .box = image.fit(12), .row = 7, .hidden = 0, .rows = 5 };
    const Lost = struct {
        fn write(_: @This(), _: Bytes) !void {
            return error.TerminalLost;
        }
    };
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, layer.draw(Lost{}, failing.allocator(), &slots));
    var buf: Cleanup = undefined;
    try t.expectEqualStrings("", layer.deletions(&buf, null));
    try t.expectError(error.TerminalLost, layer.draw(Lost{}, t.allocator, &slots));
    try t.expectEqualStrings("\x1b\\\x1b_Ga=d,d=I,i=2147483647,q=2\x1b\\\x1b_Ga=d,d=I,i=1,q=2\x1b\\", layer.deletions(&buf, null));
}
