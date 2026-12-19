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

/// Convert system UTF-16 composed-character ranges to UTF-8 boundaries in one pass.
pub fn markClusters(text: []const u8, marks: *std.bit_set.Dynamic) !void {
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
    marks.unsetAll();
    marks.set(0);
    while (it.i < text.len) {
        const range = bounds(value, units);
        if (range.start != units or range.len <= 0) return error.InvalidCursor;
        const end = units + range.len;
        while (units < end) {
            const cp = it.nextCodepoint() orelse return error.InvalidCursor;
            units += if (cp > 0xffff) @as(isize, 2) else 1;
        }
        if (units != end) return error.InvalidCursor;
        marks.set(it.i);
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
