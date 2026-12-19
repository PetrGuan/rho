const std = @import("std");
const t = std.testing;
const edit = @import("edit.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Bytes = []const u8;

fn change(old: Bytes, new: Bytes) edit.Edit {
    return .{ .old = old, .new = new };
}

test "legacy, stringified and object edits are folded before validation without hiding bad input" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const array = "[{\"oldText\":\"a\",\"newText\":\"A\"}]";
    for ([_]Bytes{ array, array[1 .. array.len - 1], try wire.encode(a, array), try wire.encode(a, array[1 .. array.len - 1]) }) |json| {
        var args = try wire.parse(a, try std.mem.concat(a, u8, &.{ "{\"path\":\"x\",\"edits\":", json, ",\"oldText\":\"b\",\"newText\":\"B\"}" }));
        try edit.prepare(null, a, &args);
        try t.expectEqual(2, args.object.count());
        try t.expectEqualDeep(@as([]const edit.Edit, &.{ change("a", "A"), change("b", "B") }), try edit.replacements(a, args));
    }
    var bad = try wire.parse(a, "{\"edits\":false,\"oldText\":\"x\",\"newText\":\"y\"}");
    try t.expectError(error.InvalidEdits, edit.prepare(null, a, &bad));
}

test "match the original, reject the whole edit on missing, ambiguous, empty, overlapping or unchanged input" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const p = try edit.plan(a, "x", "abc", &.{ change("b", "a"), change("a", "b") }, &.{});
    try t.expectEqualStrings("bac", p.bytes);
    try t.expectEqualStrings("-1 abc\n+1 bac", p.details.diff);
    try t.expectEqualStrings("--- x\n+++ x\n@@ -1,1 +1,1 @@\n-abc\n\\ No newline at end of file\n+bac\n\\ No newline at end of file\n", p.details.patch);
    try t.expectError(error.OldTextNotFound, edit.plan(a, "x", "abc", &.{ change("a", "A"), change("A", "B") }, &.{}));
    try t.expectError(error.AmbiguousOldText, edit.plan(a, "x", "aaa", &.{change("aa", "A")}, &.{}));
    try t.expectError(error.AmbiguousOldText, edit.plan(a, "x", "a-b\na—b", &.{change("a-b", "A")}, &.{}));
    try t.expectError(error.OverlappingEdits, edit.plan(a, "x", "abc", &.{ change("ab", "A"), change("bc", "C") }, &.{}));
    try t.expectError(error.EmptyOldText, edit.plan(a, "x", "abcd", &.{change("", "b")}, &.{}));
    try t.expectError(error.NoChange, edit.plan(a, "x", "abc", &.{ change("a", "ab"), change("b", "") }, &.{}));
    try t.expectError(error.InvalidUtf8, edit.plan(a, "x", "\xff", &.{change("a", "b")}, &.{}));
}

test "BOM, mixed endings and CR seams: the diff is LF, untouched file regions retain their bytes" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const p = try edit.plan(a, "mix", "\u{feff}🍏\r\na\r\nb\nc\rd", &.{ change("a\nb", "x\ry"), change("d", "z\nZ") }, &.{});
    try t.expectEqualStrings("\u{feff}🍏\r\nx\r\ny\nc\rz\nZ", p.bytes);
    try t.expectEqualStrings(" 1 🍏\n-2 a\n-3 b\n+2 x\n+3 y\n 4 c\n-5 d\n+5 z\n+6 Z", p.details.diff);
    try t.expectEqual(2, p.details.firstChangedLine);
    try t.expectEqualStrings("a\r\n\nB\nc", (try edit.plan(a, "x", "a\rb\nc", &.{change("b", "\nB")}, &.{})).bytes);
    try t.expectEqualStrings("a\r\n\nc", (try edit.plan(a, "x", "a\rb\nc", &.{change("b", "")}, &.{})).bytes);
    try t.expectEqualStrings("a\rb\rc", (try edit.plan(a, "x", "a\rx", &.{change("x", "b\nc")}, &.{})).bytes);
}

test "one fuzzy baseline, merged touched lines, Unicode and repeated nearby context" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const p = try edit.plan(a, "x", "keep　\r\nＡ，🍏 ‘cafe\u{301}’—light  \r\nuntouched  \nend\r", &.{ change("A,🍏", "月"), change("'café'-", "star"), change("end", "last") }, &.{});
    try t.expectEqualStrings("keep　\r\n月 starlight\r\nuntouched  \nlast\n", p.bytes);
    try t.expectError(error.UnstableEditBoundary, edit.plan(a, "x", "e\u{301}|ｅ|Ａ", &.{ change("e", "X"), change("A", "Y") }, &.{}));
    const pinned = try edit.plan(a, "x", "e\u{301}|target|Ａ", &.{ change("A", "Y"), change("target", "X") }, &.{});
    try t.expectEqualStrings("é|X|Y", pinned.bytes);
    const mixed = try edit.plan(a, "x", "x target y\nＡ\n", &.{ change("target ", "T-"), change("A", "B") }, &.{});
    try t.expectEqualStrings("x T-y\nB\n", mixed.bytes);
    const dup = try edit.plan(a, "x", "replace me   \nafter   \n", &.{change("replace me\n", "after\n")}, &.{});
    try t.expectEqualStrings("after\nafter   \n", dup.bytes);
    try t.expectEqualStrings("--- x\n+++ x\n@@ -1,2 +1,2 @@\n-replace me   \n+after\n after   \n", dup.details.patch);
    const exact = try edit.plan(a, "x", "Ａ\r\nhello   \r\n", &.{change("hello", "x")}, &.{});
    try t.expectEqualStrings("Ａ\r\nx   \r\n", exact.bytes);
}

test "long, repeated near matches remain linear" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try a.alloc(u8, 512 * 1024);
    @memset(base, 'a');
    const needle = try a.alloc(u8, 8192);
    @memset(needle, 'a');
    needle[needle.len - 1] = 'b';
    try t.expectError(error.OldTextNotFound, edit.plan(a, "x", base, &.{change(needle, "b")}, &.{}));
}

test "diff groups nearby changes, omits distant regions and refuses oversized lines" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const gap: [50]u8 = @splat('\n');
    const p = try edit.plan(a, "x", "first\n" ++ gap ++ "last\n", &.{ change("first", "a\nb"), change("last", "y") }, &.{});
    try t.expect(std.mem.find(u8, p.details.diff, "   ...\n") != null);
    try t.expect(std.mem.find(u8, p.details.patch, "@@ -48,5 +49,5 @@") != null);
    const removed = try edit.plan(a, "x", "hello\n", &.{change("hello\n", "")}, &.{});
    try t.expectEqualStrings("--- x\n+++ x\n@@ -1,1 +0,0 @@\n-hello\n", removed.details.patch);
    const long = try a.alloc(u8, limits.max.diff + 1);
    @memset(long, 'x');
    long[0] = 'a';
    try t.expectError(error.DiffTooLarge, edit.plan(a, "x", long, &.{change("a", "b")}, &.{}));
}
