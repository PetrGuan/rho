//! Width of one plain editor grapheme, never ANSI. No process-wide locale changes.
const std = @import("std");
const sys = @import("system");

pub const Cells = struct {
    locale: sys.locale_t = null,

    pub fn deinit(self: *Cells) void {
        if (self.locale) |locale| _ = sys.freelocale(locale);
    }

    pub fn width(self: *Cells, cluster: []const u8) !usize {
        if (cluster.len == 1) return 1; // Tabs and controls are displayed as one sanitized cell.
        if (std.mem.eql(u8, cluster, "\r\n")) return 1;
        if (self.locale == null) self.locale = sys.newlocale(sys.LC_CTYPE_MASK, "en_US.UTF-8", null) orelse return error.UnicodeLibraryUnavailable;
        var it = std.unicode.Utf8View.initUnchecked(cluster).iterator();
        var total: usize = 0;
        var joined = false;
        var pictograph = false;
        while (it.nextCodepoint()) |cp| {
            switch (cp) {
                0xfe0f, 0x20e3, 0x1f1e6...0x1f1ff, 0x1f3fb...0x1f3ff => return 2,
                0x2028...0x202e, 0x2066...0x2069 => return 1, // Terminal.render replaces these with '?'.
                0x200d => joined = true,
                else => {},
            }
            if ((cp >= 0x1f000 and cp <= 0x1faff) or (cp >= 0x2600 and cp <= 0x27bf)) pictograph = true;
            const n = sys.wcwidth_l(@intCast(cp), self.locale);
            total += if (n < 0) 1 else @as(usize, @intCast(n));
        }
        return if (joined and pictograph) 2 else total;
    }
};

test "terminal cells distinguish bytes, combining marks and joined emoji" {
    var cells: Cells = .{};
    defer cells.deinit();
    for ([_][]const u8{ "A", "\t", "\r\n", "e\u{301}", "é", "\u{301}", "中", "😀", "👩‍💻", "✌️", "🇯🇵", "👍🏻", "1️⃣" }, [_]usize{ 1, 1, 1, 1, 1, 0, 2, 2, 2, 2, 2, 2, 2 }) |g, n| try std.testing.expectEqual(n, try cells.width(g));
}
