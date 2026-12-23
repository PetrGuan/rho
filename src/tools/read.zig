//! Bounded text reads. Adapted from Pi core/tools/{read,truncate}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const tree = @import("../platform/path.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const max_bytes = 50 * 1024;
const max_lines = 2000;

pub const File = struct {
    fd: c_int,
    remaining: ?u64,

    pub fn close(self: File) void {
        _ = std.c.close(self.fd);
    }

    fn regular(fd: c_int, parent: ?tree.Parent, credentials: tree.CredentialFiles) !File {
        errdefer _ = std.c.close(fd);
        var info: std.c.Stat = undefined;
        if (std.c.fstat(fd, &info) != 0) return error.StatFailed;
        if (!std.c.S.ISREG(info.mode)) return error.NotRegularFile;
        if (parent) |p| try credentials.check(p.dir, p.leaf, info);
        return .{ .fd = fd, .remaining = if (info.size > 0) @intCast(info.size) else null };
    }

    /// @file is explicit user input; opening it does not grant the model access to its directory.
    pub fn explicit(path: Bytes) !File {
        if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        return regular(try std.posix.openat(std.c.AT.FDCWD, path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0), null, .{});
    }

    pub fn inTree(root: c_int, cwd: Bytes, path: Bytes) !File {
        return openRelative(root, try tree.relative(cwd, path), .{}, &.{});
    }

    fn openRelative(root: c_int, name: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !File {
        const parent = try tree.Parent.open(root, name, false, cancel);
        defer parent.close();
        return regular(try std.posix.openat(parent.dir, parent.leaf, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0), parent, credentials);
    }

    fn find(a: Allocator, cwd: Bytes, path: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !File {
        const target = try tree.Path.parse(a, cwd, path);
        var absolute: [std.posix.PATH_MAX]u8 = undefined;
        const root = try tree.Root.launch(if (std.mem.eql(u8, cwd, ".")) try os.cwd(&absolute) else cwd);
        defer root.close();
        return openRelative(root.fd, target.name, credentials, cancel) catch |err| {
            if (err != error.FileNotFound) return err;
            const variants = try target.candidates(a);
            for (variants[1..]) |name| {
                return openRelative(root.fd, name, credentials, cancel) catch |e| {
                    if (e != error.FileNotFound) return e;
                    continue;
                };
            }
            return err;
        };
    }

    pub fn next(self: *File, buffer: []u8) !Bytes {
        const max = @min(self.remaining orelse buffer.len, buffer.len);
        if (max == 0) return "";
        const n = try os.read(self.fd, buffer[0..max]);
        if (self.remaining) |*rest| rest.* -= n;
        return buffer[0..n];
    }

    pub fn all(self: *File, arena: Allocator, limit: usize) !Bytes {
        if (self.remaining) |n| if (n > limit) return error.LimitExceeded;
        var result: std.ArrayList(u8) = .empty;
        var chunk: [16384]u8 = undefined;
        while (true) {
            const bytes = try self.next(&chunk);
            if (bytes.len == 0) return result.items;
            try limits.append(arena, &result, bytes, limit);
        }
    }
};

pub const Range = struct { offset: u64 = 1, limit: ?u64 = null };
pub const Result = struct {
    text: Bytes,
    image: ?@import("../protocol/message.zig").Image = null,
    file_lines: u64,
    selected_bytes: u64,
    first_line_bytes: u64,
};

const Selection = struct {
    range: Range,
    line: u64 = 1,
    // The extra byte distinguishes a line ending at the cap from a partial line.
    head: [max_bytes + 1]u8 = undefined,
    stored: usize = 0,
    bytes: u64 = 0,
    first: u64 = 0,
    decoder: @import("utf8.zig").Decoder = .{},

    fn retain(self: *Selection, s: Bytes) !void {
        self.bytes = try std.math.add(u64, self.bytes, s.len);
        const n = @min(s.len, self.head.len - self.stored);
        @memcpy(self.head[self.stored..][0..n], s[0..n]);
        self.stored += n;
    }

    pub fn decoded(self: *Selection, s: Bytes) !void {
        var start: usize = 0;
        while (start < s.len) {
            const at = std.mem.findScalarPos(u8, s, start, '\n') orelse s.len;
            if (self.line >= self.range.offset) {
                const i = self.line - self.range.offset;
                const n = self.range.limit orelse std.math.maxInt(u64);
                if (i < n) {
                    try self.retain(s[start..at]);
                    if (i == 0) self.first = self.bytes;
                    if (at < s.len and i + 1 < n) try self.retain("\n");
                }
            }
            if (at == s.len) break;
            self.line = try std.math.add(u64, self.line, 1);
            start = at + 1;
        }
    }

    fn push(self: *Selection, s: Bytes) !void {
        try self.decoder.push(s, self);
    }

    fn finish(self: *Selection, a: Allocator) !Result {
        try self.decoder.end(self);
        const offset = self.range.offset;
        if (offset > self.line) return error.OffsetBeyondEnd;
        const available = self.line - offset + 1;
        const selected = @min(self.range.limit orelse available, available);
        const head = self.head[0..self.stored];
        const last_empty = head.len != 0 and head[head.len - 1] == '\n';
        const over_lines = selected -| @as(u64, @intFromBool(last_empty)) > max_lines;
        const text = if (self.first > max_bytes)
            try std.fmt.allocPrint(a, "[Line {d} is {d} bytes, exceeds 50KB limit.]", .{ offset, self.first })
        else if (self.bytes > max_bytes or over_lines) blk: {
            var end: usize = 0;
            var n: u64 = 0;
            for (head, 0..) |ch, i| {
                if (ch != '\n') continue;
                end = i;
                n += 1;
                if (n == max_lines) break;
            }
            const warning: Bytes = if (n == max_lines) "" else " (50KB limit)";
            break :blk try std.fmt.allocPrint(a, "{s}\n\n[Showing lines {d}-{d} of {d}{s}. Use offset={d} to continue.]", .{ head[0..end], offset, offset + n - 1, self.line, warning, offset + n });
        } else if (selected < available)
            try std.fmt.allocPrint(a, "{s}\n\n[{d} more lines in file. Use offset={d} to continue.]", .{ head, available - selected, offset + selected })
        else
            try a.dupe(u8, head);
        return .{ .text = text, .file_lines = self.line, .selected_bytes = self.bytes, .first_line_bytes = self.first };
    }
};

/// Exact registered paths select already loaded bytes, never a second filesystem lookup.
pub const Snapshots = std.StringHashMapUnmanaged(Bytes);
pub fn snapshot(a: Allocator, text: Bytes, range: Range, cancel: *const os.Cancel) !Result {
    if (range.offset == 0) return error.InvalidOffset;
    try cancel.check();
    var selection: Selection = .{ .range = range };
    try selection.decoded(text);
    try cancel.check();
    return selection.finish(a);
}

/// Returned text is owned by arena. The descriptor never escapes the call, even on cancellation.
pub fn read(arena: Allocator, cwd: Bytes, path: Bytes, range: Range, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !Result {
    try cancel.check();
    var file = try File.find(arena, cwd, path, credentials, cancel);
    defer file.close();
    if (range.offset == 0) return error.InvalidOffset;
    const images = @import("../attachments.zig");
    var prefix: [32]u8 = undefined;
    const n = std.c.pread(file.fd, &prefix, prefix.len, 0);
    if (n > 0) if (images.imageType(prefix[0..@intCast(n)])) |mime| {
        const bytes = try file.all(arena, 4 * 1024 * 1024);
        try cancel.check();
        if (!std.mem.eql(u8, images.imageType(bytes) orelse return error.InvalidImage, mime)) return error.InvalidImage;
        const image = try images.original(arena, bytes, mime);
        return .{ .text = try arena.print("Read image file [{s}]", .{mime}), .image = image, .file_lines = 0, .selected_bytes = bytes.len, .first_line_bytes = 0 };
    };
    return select(arena, &file, range, cancel);
}

fn select(a: Allocator, file: anytype, range: Range, cancel: *const os.Cancel) !Result {
    if (range.offset == 0) return error.InvalidOffset;
    var reader: Selection = .{ .range = range };
    var chunk: [32768]u8 = undefined;
    while (true) {
        try cancel.check();
        const s = try file.next(&chunk);
        try cancel.check();
        if (s.len == 0) break;
        try reader.push(s);
    }
    return reader.finish(a);
}

test "split UTF-8, invalid sequences, BOM and limit before display cap" {
    const t = std.testing;
    const raw = "\u{feff}你\r\n🍏\xc3\n\xe2\x82\n\xff\xfe\x80\xed\xa0\x80\n";
    const expected = "\u{feff}你\r\n🍏�\n�\n������\n";
    for (1..raw.len + 1) |size| {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var r: Selection = .{ .range = .{} };
        var i: usize = 0;
        while (i < raw.len) : (i += size) try r.push(raw[i..@min(raw.len, i + size)]);
        const result = try r.finish(a);
        try t.expectEqualStrings(expected, result.text);
        try t.expectEqual(expected.len, result.selected_bytes);
        try t.expectEqual(5, result.file_lines);
    }
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var r: Selection = .{ .range = .{ .offset = 2, .limit = 0 } };
    try r.push("one\ntwo\n");
    try t.expectEqualStrings("\n\n[2 more lines in file. Use offset=2 to continue.]", (try r.finish(a)).text);
    var long: Selection = .{ .range = .{} };
    for (0..2001) |_| try long.push("a\n");
    try t.expect(std.mem.endsWith(u8, (try long.finish(a)).text, "[Showing lines 1-2000 of 2002. Use offset=2001 to continue.]"));
    var empty: Selection = .{ .range = .{} };
    try t.expectEqualStrings("", (try empty.finish(a)).text);
    empty.range.offset = 2;
    try t.expectError(error.OffsetBeyondEnd, empty.finish(a));
}

test "read only initial size; a size-zero stream still gets read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(t.io, "log", .{});
    defer f.close(t.io);
    try f.writeStreamingAll(t.io, "one");
    var snap = try File.inTree(tmp.dir.handle, "/tmp", "log");
    defer snap.close();
    try f.writeStreamingAll(t.io, "two");
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    try t.expectEqualStrings("one", (try select(pool.allocator(), &snap, .{}, &.{})).text);
    var zero = try tmp.dir.createFile(t.io, "proc", .{});
    defer zero.close(t.io);
    var stream = try File.inTree(tmp.dir.handle, "/tmp", "proc");
    defer stream.close();
    try zero.writeStreamingAll(t.io, "late");
    try t.expectEqualStrings("late", (try select(pool.allocator(), &stream, .{}, &.{})).text);
    try t.expectError(error.OutsideWorktree, File.inTree(tmp.dir.handle, "/tmp", "../log"));
    try t.expectError(error.OutsideWorktree, File.inTree(tmp.dir.handle, "/tmp", "/tmp2/log"));
}

test "200 MiB single-line file fits a 64 KiB result heap and fixed scanning window" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const size = 200 * 1024 * 1024;
    const f = try tmp.dir.createFile(t.io, "long", .{});
    defer f.close(t.io);
    try f.setLength(t.io, size);
    var source = try File.inTree(tmp.dir.handle, "/tmp", "long");
    defer source.close();
    var heap: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&heap);
    const result = try select(fixed.allocator(), &source, .{}, &.{});
    try t.expectEqual(1, result.file_lines);
    try t.expectEqual(size, result.selected_bytes);
    try t.expectEqual(size, result.first_line_bytes);
    try t.expectEqualStrings("[Line 1 is 209715200 bytes, exceeds 50KB limit.]", result.text);
}

test "byte truncation never splits a code point or drops a complete leading line" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var r: Selection = .{ .range = .{ .offset = 2 } };
    try r.push("ignore\nfirst\n");
    const buf: [max_bytes - 7]u8 = @splat('x');
    try r.push(&buf);
    try r.push("你\n");
    const actual = try r.finish(pool.allocator());
    try t.expectEqualStrings("first\n\n[Showing lines 2-2 of 4 (50KB limit). Use offset=3 to continue.]", actual.text);
}

test "cancel mid-read stops consuming" {
    const Fake = struct {
        cancel: os.Cancel = .{},
        calls: usize = 0,
        pub fn next(self: *@This(), _: []u8) !Bytes {
            self.calls += 1;
            self.cancel.stop();
            return "late";
        }
    };
    var f: Fake = .{};
    try std.testing.expectError(error.Aborted, select(std.testing.allocator, &f, .{}, &f.cancel));
    try std.testing.expectEqual(1, f.calls);
}
