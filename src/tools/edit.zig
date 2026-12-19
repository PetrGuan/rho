//! Plan a complete edit before touching the destination. Byte offsets, never UTF-16 indices.
// Adapted from Pi core/tools/{edit,edit-diff}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const os = @import("../platform.zig");
const unicode = @import("../platform/unicode.zig");
const limits = @import("../limits.zig");
const diff = @import("diff.zig");
const Change = diff.Change;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const bom = "\xef\xbb\xbf";

/// Only the private validation copy is rewritten. Never discard a malformed edits field.
pub fn prepare(_: ?*anyopaque, a: Allocator, args: *Value) !void {
    if (args.* != .object) return error.InvalidArguments;
    var edits = std.json.Array.init(a);
    if (wire.field(args.*, "edits")) |input| {
        const v = if (input == .string) try wire.parse(a, input.string) else input;
        switch (v) {
            .object => try edits.append(v),
            .array => edits = v.array,
            else => return error.InvalidEdits,
        }
    }
    if (args.object.contains("oldText") or args.object.contains("newText")) {
        var pair: Value = .{ .object = .empty };
        for ([_]Bytes{ "oldText", "newText" }) |key| {
            const text = try wire.str(args.*, key) orelse return error.InvalidLegacyEdit;
            try pair.object.put(a, key, .{ .string = text });
            _ = args.object.orderedRemove(key);
        }
        try edits.append(pair);
    }
    try args.object.put(a, "edits", .{ .array = edits });
}

pub const Edit = struct { old: Bytes, new: Bytes };

pub fn replacements(a: Allocator, args: Value) ![]const Edit {
    const list = wire.field(args, "edits") orelse return error.InvalidEdits;
    if (list != .array or list.array.items.len == 0) return error.InvalidEdits;
    try limits.check(0, list.array.items.len, limits.max.blocks);
    const edits = try a.alloc(Edit, list.array.items.len);
    for (edits, list.array.items) |*item, pair| {
        item.old = try wire.str(pair, "oldText") orelse return error.InvalidEdits;
        item.new = try wire.str(pair, "newText") orelse return error.InvalidEdits;
        if (item.old.len == 0) return error.EmptyOldText;
        try checkText(item.old);
        try checkText(item.new);
    }
    return edits;
}

pub fn checkText(s: Bytes) !void {
    try limits.check(0, s.len, limits.max.frame);
    if (std.mem.findScalar(u8, s, 0) != null) return error.NotTextFile;
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
}

fn lf(a: Allocator, s: Bytes) !Bytes {
    if (std.mem.findScalar(u8, s, '\r') == null) return s;
    const normalized = try std.mem.replaceOwned(u8, a, s, "\r\n", "\n");
    std.mem.replaceScalar(u8, normalized, '\r', '\n');
    return normalized;
}

fn fuzzy(a: Allocator, s: Bytes, trim_end: bool) !Bytes {
    const text = try unicode.normalize(a, s, .nfkc);
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var space: ?usize = null;
    while (it.i < text.len) {
        const pos = it.i;
        const ch = it.nextCodepoint().?;
        if (ch == '\n') {
            if (space) |end| {
                try out.appendSlice(a, text[start..end]);
                start = pos;
                space = null;
            }
            continue;
        }
        switch (ch) {
            9, 11...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => {
                if (space == null) space = pos;
                continue;
            },
            else => space = null,
        }
        const replacement: u8 = switch (ch) {
            0x2018...0x201b => '\'',
            0x201c...0x201f => '"',
            0x2010...0x2015, 0x2212 => '-',
            else => continue,
        };
        try out.appendSlice(a, text[start..pos]);
        try out.append(a, replacement);
        start = it.i;
    }
    const end = if (trim_end) space orelse text.len else text.len;
    if (start == 0) return text[0..end];
    try out.appendSlice(a, text[start..end]);
    return out.items;
}

/// Linear even when the entire file repeats a near-match. Count overlapping occurrences too.
fn unique(a: Allocator, base: Bytes, needle: Bytes, cancel: *const os.Cancel, scanned: *usize) !?usize {
    if (needle.len == 0 or needle.len > base.len) return null;
    try cancel.check();
    limits.check(scanned.*, base.len, limits.max.edit_scan) catch return error.EditScanLimitExceeded;
    scanned.* += base.len;
    if (needle.len == 1) {
        const first = std.mem.findScalar(u8, base, needle[0]) orelse return null;
        if (std.mem.findScalarPos(u8, base, first + 1, needle[0]) != null) return error.AmbiguousOldText;
        return first;
    }
    const prefix = try a.alloc(u32, needle.len);
    defer a.free(prefix);
    prefix[0] = 0;
    var n: usize = 0;
    for (needle[1..], 1..) |ch, i| {
        if (i % 65536 == 0) try cancel.check();
        while (n > 0 and ch != needle[n]) n = prefix[n - 1];
        if (ch == needle[n]) n += 1;
        prefix[i] = @intCast(n);
    }
    var found: ?usize = null;
    n = 0;
    for (base, 0..) |ch, i| {
        if (i % 65536 == 0) try cancel.check();
        while (n > 0 and ch != needle[n]) n = prefix[n - 1];
        if (ch == needle[n]) n += 1;
        if (n == needle.len) {
            if (found != null) return error.AmbiguousOldText;
            found = i + 1 - n;
            n = prefix[n - 1];
        }
    }
    return found;
}

fn splice(a: Allocator, base: Bytes, start: usize, end: usize, changes: []const Change) !Bytes {
    var size = end - start;
    for (changes) |change| size -= change.end - change.start;
    for (changes) |change| {
        try limits.check(size, change.text.len, limits.max.frame);
        size += change.text.len;
    }
    var out = try std.ArrayList(u8).initCapacity(a, size);
    var pos = start;
    for (changes) |change| {
        out.appendSliceAssumeCapacity(base[pos..change.start]);
        out.appendSliceAssumeCapacity(change.text);
        pos = change.end;
    }
    out.appendSliceAssumeCapacity(base[pos..end]);
    return out.items;
}

fn nextLine(s: Bytes, pos: usize) usize {
    return if (std.mem.findScalarPos(u8, s, pos, '\n')) |p| p + 1 else s.len;
}

/// Project only touched lines back to the original, consuming both views monotonically.
fn widen(a: Allocator, base: Bytes, folded: Bytes, changes: []Change) ![]Change {
    var i: usize = 0;
    var n: usize = 0;
    var x: usize = 0;
    var y: usize = 0;
    while (i < changes.len) {
        while (nextLine(folded, y) <= changes[i].start) {
            x = nextLine(base, x);
            y = nextLine(folded, y);
        }
        const start = x;
        const from = y;
        const first = i;
        while (true) {
            while (y < changes[i].end) {
                x = nextLine(base, x);
                y = nextLine(folded, y);
            }
            i += 1;
            if (i == changes.len or changes[i].start >= y) break;
        }
        const text = try splice(a, folded, from, y, changes[first..i]);
        changes[n] = .{ .start = start, .end = x, .text = text };
        n += 1;
    }
    return changes[0..n];
}

/// Project exact ranges, never re-search them in a different spelling. If NFKC composes
/// across a boundary, normalizing the pieces cannot reproduce the whole: refuse the edit.
fn project(a: Allocator, base: Bytes, folded: Bytes, exact: []Change, cancel: *const os.Cancel) !void {
    std.mem.sortUnstable(Change, exact, {}, Change.less);
    var raw: usize = 0;
    var pos: usize = 0;
    for (exact) |*change| {
        try cancel.check();
        if (change.start < raw) return error.OverlappingEdits;
        for ([_]*usize{ &change.start, &change.end }) |edge| {
            const end = edge.*;
            const piece = try fuzzy(a, base[raw..end], end == base.len or base[end] == '\n');
            if (!std.mem.startsWith(u8, folded[pos..], piece)) return error.UnstableEditBoundary;
            raw = end;
            pos += piece.len;
            edge.* = pos;
        }
        if (change.start == change.end) return error.UnstableEditBoundary;
    }
    if (!std.mem.eql(u8, folded[pos..], try fuzzy(a, base[raw..], true))) return error.UnstableEditBoundary;
}

fn match(a: Allocator, base: Bytes, edits: []const Edit, cancel: *const os.Cancel, scanned: *usize) ![]Change {
    const changes = try a.alloc(Change, edits.len);
    const folded = try fuzzy(a, base, true);
    const same = std.mem.eql(u8, base, folded);
    // Keep exact ranges at the front and fuzzy ranges at the back until both use one view.
    var front: usize = 0;
    var back = edits.len;
    for (edits) |edit| {
        try cancel.check();
        if (edit.old.len == 0) return error.EmptyOldText;
        const needle = try lf(a, edit.old);
        const exact = try unique(a, base, needle, cancel, scanned);
        const key = try fuzzy(a, needle, true);
        const unchanged = std.mem.eql(u8, needle, key);
        // Even an exact occurrence may have an indistinguishable second spelling.
        const found = if (same and unchanged) exact else try unique(a, folded, key, cancel, scanned);
        const text = try lf(a, edit.new);
        if (exact) |start| {
            changes[front] = .{ .start = start, .end = start + needle.len, .text = text };
            front += 1;
        } else {
            const literal = if (same or unchanged) null else try unique(a, folded, needle, cancel, scanned);
            const start = literal orelse found orelse return error.OldTextNotFound;
            const len = if (literal != null) needle.len else key.len;
            back -= 1;
            changes[back] = .{ .start = start, .end = start + len, .text = text };
        }
    }
    const use_folded = front != edits.len;
    if (use_folded and front != 0 and !same) try project(a, base, folded, changes[0..front], cancel);
    std.mem.sortUnstable(Change, changes, {}, Change.less);
    for (changes[1..], changes[0 .. changes.len - 1]) |right, left| {
        if (right.start < left.end) return error.OverlappingEdits;
    }
    return if (use_folded) widen(a, base, folded, changes) else changes;
}

test "maximum batch stops on the first definitive miss and caps total uniqueness scans" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const text = try a.alloc(u8, limits.max.frame);
    @memset(text, 'x');
    var edits: [limits.max.blocks]Edit = undefined;
    for (&edits, 0..) |*item, i| {
        const key = try std.fmt.allocPrint(a, "[{d}]", .{i});
        @memcpy(text[i * 16 ..][0..key.len], key);
        item.* = .{ .old = key, .new = "y" };
    }
    var scanned: usize = 0;
    const first = edits[0].old;
    edits[0].old = "absent";
    try t.expectError(error.OldTextNotFound, match(a, text, &edits, &.{}, &scanned));
    try t.expectEqual(text.len, scanned);
    scanned = 0;
    edits[0].old = first;
    try t.expectError(error.EditScanLimitExceeded, match(a, text, &edits, &.{}, &scanned));
    try t.expectEqual(limits.max.edit_scan, scanned);
}

const Original = struct {
    text: Bytes,
    crlf: ?usize,
    extra: usize = 0,
    out: std.ArrayList(u8) = .empty,

    fn offset(self: *Original, pos: usize) usize {
        while (self.crlf) |at| {
            if (at >= pos + self.extra) break;
            self.extra += 1;
            self.crlf = std.mem.findPos(u8, self.text, at + 2, "\r\n");
        }
        return pos + self.extra;
    }

    fn push(self: *Original, a: Allocator, part: Bytes) !void {
        if (part.len == 0) return;
        // A lone CR and a newly adjacent LF represent two breaks, not one CRLF.
        if (part[0] == '\n' and self.out.getLastOrNull() == '\r') try limits.append(a, &self.out, "\n", limits.max.frame);
        try limits.append(a, &self.out, part, limits.max.frame);
    }
};

fn restore(a: Allocator, raw: Bytes, changes: []const Change) !Bytes {
    var original: Original = .{ .text = raw, .crlf = std.mem.find(u8, raw, "\r\n") };
    const last = std.mem.findScalarLast(u8, raw, '\n');
    var line_end: ?usize = null;
    var pos: usize = 0;
    for (changes) |change| {
        const start = original.offset(change.start);
        try original.push(a, raw[pos..start]);
        if (line_end == null or line_end.? < start) line_end = std.mem.findScalarPos(u8, raw, start, '\n') orelse last;
        const ending: Bytes = if (line_end) |p| (if (p > 0 and raw[p - 1] == '\r') "\r\n" else "\n") else "\r";
        const part = if (ending[0] == '\r') try std.mem.replaceOwned(u8, a, change.text, "\n", ending) else change.text;
        try original.push(a, part);
        pos = original.offset(change.end);
    }
    try original.push(a, raw[pos..]);
    return original.out.items;
}

pub const Plan = struct { bytes: Bytes, details: diff.Details };

pub fn plan(a: Allocator, path: Bytes, source: Bytes, edits: []const Edit, cancel: *const os.Cancel) !Plan {
    try cancel.check();
    if (edits.len == 0 or edits.len > limits.max.blocks) return error.InvalidEdits;
    try checkText(source);
    const raw = std.mem.cutPrefix(u8, source, bom) orelse source;
    const base = try lf(a, raw);
    var scanned: usize = 0;
    const changes = try match(a, base, edits, cancel, &scanned);
    const result = try splice(a, base, 0, base.len, changes);
    if (std.mem.eql(u8, base, result)) return error.NoChange;
    try cancel.check();
    const details = try diff.generate(a, path, base, result, changes);
    const content = if (raw.ptr == base.ptr) result else try restore(a, raw, changes);
    try limits.check(content.len, source.len - raw.len, limits.max.frame);
    return .{ .bytes = if (source.len == raw.len) content else try std.mem.concat(a, u8, &.{ bom, content }), .details = details };
}
