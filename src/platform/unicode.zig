//! macOS Unicode tables, loaded only for non-ASCII names or edits.
const std = @import("std");
const limits = @import("../limits.zig");
const Ref = *anyopaque;
const Range = extern struct { start: isize, len: isize };
const utf8 = 0x08000100;
pub const Form = enum { nfd, nfkc, path_key };

fn symbol(lib: *std.DynLib, comptime T: type, name: [:0]const u8) !T {
    return lib.lookup(T, name) orelse error.UnicodeLibraryUnavailable;
}

pub fn normalize(a: std.mem.Allocator, text: []const u8, form: Form) ![]const u8 {
    try limits.check(0, text.len, limits.max.frame);
    for (text) |byte| {
        if (!std.ascii.isAscii(byte)) break;
    } else return if (form == .path_key) try std.ascii.allocLowerString(a, text) else text;
    var cf = try std.DynLib.openZ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation");
    defer cf.close();
    const release = try symbol(&cf, *const fn (Ref) callconv(.c) void, "CFRelease");
    const create = try symbol(&cf, *const fn (?Ref, [*]const u8, isize, u32, u8) callconv(.c) ?Ref, "CFStringCreateWithBytes");
    const copy = try symbol(&cf, *const fn (?Ref, isize, Ref) callconv(.c) ?Ref, "CFStringCreateMutableCopy");
    const convert = try symbol(&cf, *const fn (Ref, isize) callconv(.c) void, "CFStringNormalize");
    const length = try symbol(&cf, *const fn (Ref) callconv(.c) isize, "CFStringGetLength");
    const bytes = try symbol(&cf, *const fn (Ref, Range, u32, u8, u8, ?[*]u8, isize, *isize) callconv(.c) isize, "CFStringGetBytes");
    const original = create(null, text.ptr, @intCast(text.len), utf8, 0) orelse return error.InvalidUtf8;
    defer release(original);
    const value = copy(null, 0, original) orelse return error.OutOfMemory;
    defer release(value);
    if (form == .path_key) {
        const fold = try symbol(&cf, *const fn (Ref, usize, ?Ref) callconv(.c) void, "CFStringFold");
        fold(value, 1, null); // kCFCompareCaseInsensitive; never used as an on-disk name.
    }
    convert(value, if (form == .nfkc) 3 else 0);
    const range: Range = .{ .start = 0, .len = length(value) };
    var n: isize = 0;
    if (bytes(value, range, utf8, 0, 0, null, 0, &n) != range.len or n < 0) return error.InvalidUtf8;
    if (n > limits.max.frame) return error.LimitExceeded;
    const out = try a.alloc(u8, @intCast(n));
    if (bytes(value, range, utf8, 0, 0, out.ptr, n, &n) != range.len or n != out.len) return error.InvalidUtf8;
    return out;
}

/// Unicode simple case folding retains a one-scalar mapping for literal search.
pub const Fold = struct {
    const sys = @import("system");
    lib: ?std.DynLib = null,
    convert: ?@TypeOf(&sys.u_foldCase) = null,

    pub fn deinit(self: *Fold) void {
        if (self.lib) |*lib| lib.close();
    }
    pub fn scalar(self: *Fold, cp: u21) !u21 {
        if (cp < 128) return std.ascii.toLower(@intCast(cp));
        if (self.convert == null) {
            var lib = std.DynLib.openZ("/usr/lib/libicucore.A.dylib") catch return error.UnicodeLibraryUnavailable;
            errdefer lib.close();
            self.convert = try symbol(&lib, @TypeOf(&sys.u_foldCase), "u_foldCase");
            self.lib = lib;
        }
        return @intCast(self.convert.?(@intCast(cp), sys.U_FOLD_CASE_DEFAULT));
    }
};

/// Find a break independent of earlier context (UAX #29). Otherwise start at the hard line.
pub fn clusterStart(text: []const u8, byte: usize) usize {
    var right = byte;
    var span: usize = 1024;
    while (right > 0) : (span *= 2) {
        var start = byte -| span;
        while (text[start] & 0xc0 == 0x80) start -= 1;
        if (std.mem.findScalarLast(u8, text[start..right], '\n')) |lf| return start + lf + 1;
        if (nearbyBreak(text, start, right)) |pos| return pos;
        right = start;
    }
    return 0;
}

fn nearbyBreak(text: []const u8, start: usize, byte: usize) ?usize {
    const sys = @import("system");
    var icu = std.DynLib.openZ("/usr/lib/libicucore.A.dylib") catch return null;
    defer icu.close();
    const property = icu.lookup(@TypeOf(&sys.u_getIntPropertyValue), "u_getIntPropertyValue") orelse return null;
    var it = std.unicode.Utf8View.initUnchecked(text[start..]).iterator();
    var prev = property(it.nextCodepoint().?, sys.UCHAR_GRAPHEME_CLUSTER_BREAK);
    while (start + it.i <= byte) {
        const pos = start + it.i;
        const cp = it.nextCodepoint().?;
        const current = property(cp, sys.UCHAR_GRAPHEME_CLUSTER_BREAK);
        // Do not guess across prepends, joiners, Indic linkers or regional-indicator pairs.
        if (prev != sys.U_GCB_PREPEND and prev != sys.U_GCB_ZWJ) switch (current) {
            sys.U_GCB_OTHER => if (prev == sys.U_GCB_OTHER or property(cp, sys.UCHAR_INDIC_CONJUNCT_BREAK) != sys.U_INCB_CONSONANT) return pos,
            sys.U_GCB_LV, sys.U_GCB_LVT => if (prev != sys.U_GCB_L) return pos,
            sys.U_GCB_REGIONAL_INDICATOR => if (prev != sys.U_GCB_REGIONAL_INDICATOR) return pos,
            else => {},
        };
        prev = current;
    }
    return null;
}

/// Convert system UTF-16 composed-character ranges to UTF-8 boundaries in one pass.
pub fn markClusters(input: []const u8, offset: usize, marks: *std.bit_set.Dynamic) !void {
    // Only the last ASCII base before a non-ASCII suffix could acquire a combining mark.
    var start = offset;
    while (start < input.len and input[start] < 128 and input[start] != '\r') start += 1;
    if (start < input.len and start > offset) start -= 1;
    marks.setRangeValue(.{ .start = offset, .end = start + 1 }, true);
    if (start == input.len) return;
    const text = input[start..];
    const view = try std.unicode.Utf8View.init(text);
    var cf = try std.DynLib.openZ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation");
    defer cf.close();
    const release = try symbol(&cf, *const fn (Ref) callconv(.c) void, "CFRelease");
    const create = try symbol(&cf, *const fn (?Ref, [*]const u8, isize, u32, u8) callconv(.c) ?Ref, "CFStringCreateWithBytes");
    const bounds = try symbol(&cf, *const fn (Ref, isize) callconv(.c) Range, "CFStringGetRangeOfComposedCharactersAtIndex");
    const value = create(null, text.ptr, @intCast(text.len), utf8, 0) orelse return error.InvalidUtf8;
    defer release(value);
    var units: isize = 0;
    var it = view.iterator();
    marks.setRangeValue(.{ .start = start + 1, .end = input.len + 1 }, false);
    while (it.i < text.len) {
        if (it.i + 1 < text.len and text[it.i] < 128 and text[it.i] != '\r' and text[it.i + 1] < 128) {
            it.i += 1;
            units += 1;
            marks.set(start + it.i);
            continue;
        }
        const range = bounds(value, units);
        if (range.start != units or range.len <= 0) return error.InvalidCursor;
        const end = units + range.len;
        while (units < end) {
            const cp = it.nextCodepoint() orelse return error.InvalidCursor;
            // CoreFoundation may attach the next line's combining mark to the LF.
            if (cp == '\n') marks.set(start + it.i);
            units += if (cp > 0xffff) @as(isize, 2) else 1;
        }
        if (units != end) return error.InvalidCursor;
        marks.set(start + it.i);
    }
}

test "normalization preserves supplementary characters, path folding is not NFKC" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try std.testing.expectEqualStrings("cafe\u{301}🍏", try normalize(a, "café🍏", .nfd));
    try std.testing.expectEqualStrings("A,é", try normalize(a, "Ａ，e\u{301}", .nfkc));
    try std.testing.expectEqualStrings("ａe\u{301}", try normalize(a, "ＡÉ", .path_key));
}
