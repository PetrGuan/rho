//! Bounded text reads. Adapted from Pi core/tools/{read,truncate}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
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

    fn regular(fd: c_int) !File {
        errdefer _ = std.c.close(fd);
        var info: std.c.Stat = undefined;
        if (std.c.fstat(fd, &info) != 0) return error.StatFailed;
        if (!std.c.S.ISREG(info.mode)) return error.NotRegularFile;
        return .{ .fd = fd, .remaining = if (info.size > 0) @intCast(info.size) else null };
    }

    /// @file is explicit user input; opening it does not grant the model access to its directory.
    pub fn explicit(path: Bytes) !File {
        if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        return regular(try std.posix.openat(std.c.AT.FDCWD, path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0));
    }

    /// Resolve one component at a time from a directory handle. No check-then-reopen by pathname.
    pub fn inTree(root: c_int, cwd: Bytes, path: Bytes) !File {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        var relative = path;
        if (path[0] == '/') {
            const tail = std.mem.cutPrefix(u8, path, cwd) orelse return error.OutsideWorktree;
            relative = if (cwd.len == 1) tail else std.mem.cutPrefix(u8, tail, "/") orelse return error.OutsideWorktree;
        }
        var dir = root;
        defer if (dir != root) {
            _ = std.c.close(dir);
        };
        var it = std.mem.splitScalar(u8, relative, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return error.OutsideWorktree;
            if (it.index == null) {
                if (part.len == 0) return error.NotRegularFile;
                return regular(try std.posix.openat(dir, part, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0));
            }
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            const child_dir = try std.posix.openat(dir, part, .{ .NOFOLLOW = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (dir != root) _ = std.c.close(dir);
            dir = child_dir;
        }
        return error.BadPathName;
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
    // A partial multibyte sequence survives across read() boundaries.
    pending: [4]u8 = undefined,
    have: usize = 0,
    need: usize = 0,

    fn retain(self: *Selection, s: Bytes) !void {
        self.bytes = try std.math.add(u64, self.bytes, s.len);
        const n = @min(s.len, self.head.len - self.stored);
        @memcpy(self.head[self.stored..][0..n], s[0..n]);
        self.stored += n;
    }

    fn decoded(self: *Selection, s: Bytes) !void {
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

    // Like TextDecoder without BOM removal. On error retry the offending byte as a new lead.
    fn push(self: *Selection, s: Bytes) !void {
        if (self.have == 0 and std.unicode.utf8ValidateSlice(s)) return self.decoded(s);
        var i: usize = 0;
        while (i < s.len) {
            const byte = s[i];
            if (self.have == 0) {
                if (byte < 128) {
                    const start = i;
                    while (i < s.len and s[i] < 128) i += 1;
                    try self.decoded(s[start..i]);
                    continue;
                }
                if (byte < 0xc2 or byte > 0xf4) {
                    i += 1;
                    try self.decoded("�");
                    continue;
                }
                self.need = try std.unicode.utf8ByteSequenceLength(byte);
            } else if (byte & 0xc0 != 0x80 or (self.have == 1 and switch (self.pending[0]) {
                0xe0 => byte < 0xa0,
                0xed => byte > 0x9f,
                0xf0 => byte < 0x90,
                0xf4 => byte > 0x8f,
                else => false,
            })) {
                self.have = 0;
                try self.decoded("�");
                continue;
            }
            self.pending[self.have] = byte;
            self.have += 1;
            i += 1;
            if (self.have == self.need) {
                try self.decoded(self.pending[0..self.have]);
                self.have = 0;
            }
        }
    }

    fn finish(self: *Selection, a: Allocator) !Result {
        if (self.have != 0) try self.decoded("�");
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

/// Returned text is owned by arena. The descriptor never escapes the call, even on cancellation.
pub fn read(arena: Allocator, cwd: Bytes, path: Bytes, range: Range, cancel: *const os.Cancel) !Result {
    try cancel.check();
    var file = try File.inTree(std.c.AT.FDCWD, cwd, path);
    defer file.close();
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
