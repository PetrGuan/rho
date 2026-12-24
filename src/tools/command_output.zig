//! Combined command output. Pi core/tools/{output-accumulator,truncate}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const utf8 = @import("utf8.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
pub const max_bytes = 50 * 1024;
pub const max_lines = 2000;
const half = 512 * 1024;
const log_limit = 64 * 1024 * 1024;

const Log = struct {
    dir: c_int,
    fd: c_int,
    file: c.Stat,
    name: [:0]const u8,
    path: [:0]const u8,

    fn open(a: Allocator) !Log {
        const sys = @import("system");
        var temp: [std.posix.PATH_MAX]u8 = undefined;
        const base = c.getenv("TMPDIR") orelse blk: {
            const n = sys.confstr(sys._CS_DARWIN_USER_TEMP_DIR, &temp, temp.len);
            if (n == 0 or n > temp.len) return error.NoTempDirectory;
            break :blk temp[0 .. n - 1 :0].ptr;
        };
        if (base[0] != '/') return error.InvalidTempDirectory;
        var resolved: [std.posix.PATH_MAX]u8 = undefined;
        const parent = std.mem.span(c.realpath(base, &resolved) orelse return error.NoTempDirectory);
        if (!std.unicode.utf8ValidateSlice(parent) or std.mem.findAny(u8, parent, "\r\n") != null) return error.InvalidTempDirectory;
        const dir = try std.posix.openat(c.AT.FDCWD, parent, os.search_dir, 0);
        errdefer _ = c.close(dir);
        const info = try os.requireWriteDirectory(dir);
        if (info.mode & 0o077 != 0) return error.NotPrivateTempDirectory;
        var nonce: [16]u8 = undefined;
        c.arc4random_buf(&nonce, nonce.len);
        const name = try a.printSentinel("rho-bash-{s}.log", .{std.fmt.bytesToHex(nonce, .lower)}, 0);
        const path = try a.printSentinel("{s}/{s}", .{ parent, name }, 0);
        if (path.len >= std.posix.PATH_MAX) return error.NameTooLong;
        const fd = try std.posix.openatZ(dir, name.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        errdefer _ = c.close(fd);
        return .{ .dir = dir, .fd = fd, .file = try tree.stat(fd), .name = name, .path = path };
    }
    fn write(self: *Log, bytes: Bytes) !void {
        try os.write(self.fd, bytes);
    }
    fn publish(self: *Log, size: u64) !Bytes {
        const fd = self.fd;
        self.fd = -1;
        if (c.close(fd) != 0) return error.CloseFailed;
        const file = try tree.lookup(c.AT.FDCWD, self.path.ptr) orelse return error.OutputFileChanged;
        if (!tree.sameFile(self.file, file) or file.size != size or file.nlink != 1 or file.mode & 0o077 != 0) return error.OutputFileChanged;
        _ = c.close(self.dir);
        return self.path;
    }
    fn discard(self: *Log) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        defer _ = c.close(self.dir);
        _ = os.requireWriteDirectory(self.dir) catch return;
        if (tree.lookup(self.dir, self.name.ptr) catch null) |current| {
            if (tree.sameFile(self.file, current)) _ = c.unlinkat(self.dir, self.name.ptr, 0);
        }
    }
};

pub const Snapshot = struct {
    content: Bytes,
    truncated: bool,
    truncatedBy: ?enum { bytes, lines } = null,
    totalLines: u64,
    totalBytes: u64,
    outputBytes: usize,
    outputLines: usize,
    lastLinePartial: bool = false,
    maxLines: usize = max_lines,
    maxBytes: usize = max_bytes,
};

pub const Full = struct { output: Bytes, truncated: bool };
pub const Capture = Accumulator(Log);

fn boundary(bytes: Bytes, offset: usize) usize {
    var i = offset;
    while (i < bytes.len and bytes[i] & 0xc0 == 0x80) i += 1;
    return i;
}

/// The arena is per process invocation. Raw bytes go to disk only after display truncation.
pub fn Accumulator(comptime File: type) type {
    return struct {
        a: Allocator,
        decoder: utf8.Decoder = .{},
        retained: std.ArrayList(u8) = .empty,
        prefix: std.ArrayList(u8) = .empty,
        file: ?File = null,
        path: ?Bytes = null,
        failure: ?Bytes = null,
        raw: u64 = 0,
        bytes: u64 = 0,
        complete_lines: u64 = 0,
        last_line: u64 = 0,
        started: bool = false,
        state: union(enum) { open, finished, failed: anyerror } = .open,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.discard();
            if (self.state == .open) self.state = .finished;
        }

        fn lines(self: *const Self) u64 {
            return self.complete_lines + @as(u64, @intFromBool(self.last_line != 0));
        }

        pub fn decoded(self: *Self, input: Bytes) !void {
            if (input.len == 0) return;
            const s = if (self.started) input else std.mem.cutPrefix(u8, input, "\xef\xbb\xbf") orelse input;
            self.started = true;
            self.bytes = try std.math.add(u64, self.bytes, s.len);
            self.complete_lines += std.mem.countScalar(u8, s, '\n');
            self.last_line = if (std.mem.findScalarLast(u8, s, '\n')) |at| s.len - at - 1 else self.last_line + s.len;
            try self.retained.appendSlice(self.a, s);
            if (self.retained.items.len > 3 * half) {
                // Never rescan or move the entire tail on every small read.
                const buf = self.retained.items;
                std.mem.copyForwards(u8, buf[half .. 2 * half], buf[buf.len - half ..]);
                self.retained.items.len = 2 * half;
            }
        }

        fn save(self: *Self, raw_chunk: Bytes) !void {
            if (self.raw > log_limit) return error.OutputFileLimitExceeded;
            if (self.file == null) {
                self.file = try File.open(self.a);
                try self.file.?.write(self.prefix.items);
            }
            try self.file.?.write(raw_chunk);
        }

        fn discard(self: *Self) void {
            if (self.file) |*file| file.discard();
            self.file = null;
        }

        fn fail(self: *Self, err: anyerror) void {
            self.failure = @errorName(err);
            self.discard();
        }

        pub fn push(self: *Self, raw_chunk: Bytes) !void {
            if (self.state != .open) return error.OutputAlreadyFinished;
            self.appendRaw(raw_chunk) catch |err| {
                self.state = .{ .failed = err };
                self.discard();
                return err;
            };
        }

        fn appendRaw(self: *Self, raw_chunk: Bytes) !void {
            self.raw = try std.math.add(u64, self.raw, raw_chunk.len);
            try self.decoder.push(raw_chunk, self);
            if (self.failure != null) return;
            if (self.bytes > max_bytes or self.lines() > max_lines) {
                self.save(raw_chunk) catch |err| self.fail(err);
            } else try self.prefix.appendSlice(self.a, raw_chunk);
        }

        pub fn finish(self: *Self, closed: bool) !void {
            switch (self.state) {
                .open => {},
                .finished => return,
                .failed => |err| return err,
            }
            self.decoder.end(self) catch |err| {
                self.state = .{ .failed = err };
                self.discard();
                return err;
            };
            self.state = .finished;
            if (!closed and self.failure == null) return self.fail(error.OutputIncomplete);
            if (self.failure != null) return;
            if (self.file == null and (self.bytes > max_bytes or self.lines() > max_lines)) self.save("") catch |err| return self.fail(err);
            if (self.file) |*file| {
                self.path = file.publish(self.raw) catch |err| return self.fail(err);
                self.file = null;
            }
        }

        pub fn snapshot(self: *const Self) Snapshot {
            const buf = self.retained.items;
            const truncated = self.lines() > max_lines or self.bytes > max_bytes;
            var out: Snapshot = .{ .content = buf, .totalLines = self.lines(), .totalBytes = self.bytes, .outputBytes = buf.len, .outputLines = @intCast(self.lines()), .truncated = truncated };
            if (!truncated) return out;
            const end = (std.mem.cutSuffix(u8, buf, "\n") orelse buf).len;
            const floor = end -| max_bytes;
            var start = end;
            var n: usize = 0;
            while (n < max_lines) {
                const stop = if (n == 0) end else start - 1;
                const line = if (std.mem.findScalarLast(u8, buf[floor..stop], '\n')) |i| floor + i + 1 else floor;
                if (line == floor and floor > 0 and buf[floor - 1] != '\n') {
                    if (n == 0 or std.mem.trim(u8, buf[start..end], " \t\r\n").len == 0) {
                        start = boundary(buf, floor);
                        out.lastLinePartial = true;
                        n += 1;
                    }
                    break;
                }
                start = line;
                n += 1;
                if (start == floor) break;
            }
            out.truncatedBy = if (n == max_lines) .lines else .bytes;
            out.content = buf[start..end];
            out.outputBytes = out.content.len;
            out.outputLines = n;
            return out;
        }

        pub fn full(self: *const Self, a: Allocator) !Full {
            const buf = self.retained.items;
            if (self.bytes <= 2 * half) return .{ .output = buf, .truncated = false };
            // Include the omission notice itself in the 1 MiB output budget.
            const side = half - 32;
            var head: usize = side;
            while (head > 0 and !std.unicode.utf8ValidateSlice(buf[0..head])) head -= 1;
            const tail = buf[boundary(buf, buf.len - side)..];
            return .{ .output = try a.print("{s}\n\n[... {d} bytes omitted ...]\n\n{s}", .{ buf[0..head], self.bytes - head - tail.len, tail }), .truncated = true };
        }
    };
}

test "spill publication is final, including a split codepoint and an incomplete pipe" {
    const t = std.testing;
    const LogProbe = struct {
        var published: usize = 0;
        var discarded: usize = 0;
        a: Allocator,
        saved: std.ArrayList(u8) = .empty,

        fn open(a: Allocator) !@This() {
            return .{ .a = a };
        }
        fn write(self: *@This(), bytes: Bytes) !void {
            try self.saved.appendSlice(self.a, bytes);
        }
        fn publish(self: *@This(), size: u64) !Bytes {
            published += 1;
            if (self.saved.items.len != size or !std.mem.endsWith(u8, self.saved.items, "月\xff")) return error.IncompleteLog;
            return "private.log";
        }
        fn discard(_: *@This()) void {
            discarded += 1;
        }
    };
    var failed: Accumulator(LogProbe) = .{ .a = t.failing_allocator };
    defer failed.deinit();
    try t.expectError(error.OutOfMemory, failed.push("data"));
    try t.expectError(error.OutOfMemory, failed.finish(true));
    for ([_]bool{ true, false }) |closed| {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var out: Accumulator(LogProbe) = .{ .a = pool.allocator() };
        defer out.deinit();
        LogProbe.published = 0;
        LogProbe.discarded = 0;
        const prefix: [max_bytes]u8 = @splat('x');
        try out.push(&prefix);
        for ("月\xff") |b| try out.push(&.{b});
        try t.expect(out.path == null);
        try out.finish(closed);
        try out.finish(!closed);
        try t.expectError(error.OutputAlreadyFinished, out.push("late"));
        try t.expectEqual(@intFromBool(closed), LogProbe.published);
        try t.expectEqual(@intFromBool(!closed), LogProbe.discarded);
        if (closed) {
            try t.expectEqualStrings("private.log", out.path.?);
        } else {
            try t.expect(out.path == null);
            try t.expectEqualStrings("OutputIncomplete", out.failure.?);
        }
        try t.expect(std.mem.endsWith(u8, out.snapshot().content, "月�"));
    }
}

test "output failures never publish a path or lose decoded counts and tail" {
    const t = std.testing;
    const Broken = struct {
        const Mode = enum { create, write, close };
        var mode: Mode = .create;
        var drops: usize = 0;
        fn open(_: Allocator) !@This() {
            if (mode == .create) return error.CreateFailed;
            return .{};
        }
        fn write(_: *@This(), _: Bytes) !void {
            if (mode == .write) return error.WriteFailed;
        }
        fn publish(_: *@This(), _: u64) !Bytes {
            return error.CloseFailed;
        }
        fn discard(_: *@This()) void {
            drops += 1;
        }
    };
    for ([_]Broken.Mode{ .create, .write, .close }) |mode| {
        Broken.mode = mode;
        Broken.drops = 0;
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        var out: Accumulator(Broken) = .{ .a = pool.allocator() };
        defer out.deinit();
        const fill: [max_bytes]u8 = @splat('x');
        try out.push(&fill);
        try t.expect(!out.snapshot().truncated);
        for ("🍏") |byte| try out.push(&.{byte});
        try out.push("\xff\n");
        try out.finish(true);
        const view = out.snapshot();
        try t.expect(out.path == null and out.failure != null and view.lastLinePartial);
        try t.expectEqual(@intFromBool(mode != .create), Broken.drops);
        try t.expectEqual(max_bytes + 6, out.raw);
        try t.expectEqual(max_bytes + 8, view.totalBytes);
        try t.expectEqual(1, view.totalLines);
        try t.expect(std.mem.endsWith(u8, view.content, "🍏�"));
        try t.expect(!(try out.full(pool.allocator())).truncated);
    }
}
