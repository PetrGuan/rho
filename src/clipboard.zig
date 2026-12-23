//! Opt-in clipboard transfers. Pi tui/src/native-platform.ts and tui/native (MIT, Earendil Inc.).
const std = @import("std");
const builtin = @import("builtin");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Kind = enum(c_int) { text, png, files };
pub const Result = union(enum) { unsupported, empty, text: Bytes, png: Bytes, files: []const Bytes };

fn payload(a: Allocator, kind: Kind, bytes: Bytes) !Result {
    try limits.check(0, bytes.len, limits.max.frame);
    switch (kind) {
        .text => {
            if (bytes.len == 0) return .empty;
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.ClipboardTransfer;
            return .{ .text = try a.dupe(u8, bytes) };
        },
        .png => {
            if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.ClipboardTransfer;
            return .{ .png = try a.dupe(u8, bytes) };
        },
        .files => return .unsupported,
    }
}

fn filePath(a: Allocator, url: Bytes) !Bytes {
    const rest = std.mem.cutPrefix(u8, url, "file://") orelse return error.ClipboardTransfer;
    const path = std.mem.cutPrefix(u8, rest, "localhost/") orelse if (rest.len > 0 and rest[0] == '/') rest[1..] else return error.ClipboardTransfer;
    if (std.mem.findAny(u8, path, "?#") != null) return error.ClipboardTransfer;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] != '%') continue;
        if (path.len - i < 3 or !std.ascii.isHex(path[i + 1]) or !std.ascii.isHex(path[i + 2])) return error.ClipboardTransfer;
        i += 2;
    }
    const buf = try a.alloc(u8, path.len + 1);
    const decoded = std.Uri.percentDecodeBackwards(buf[1..], path);
    if (!std.unicode.utf8ValidateSlice(decoded) or std.mem.findScalar(u8, decoded, 0) != null) return error.ClipboardTransfer;
    const start = buf.len - decoded.len - 1;
    buf[start] = '/';
    return buf[start..];
}

const Darwin = struct {
    arena: Allocator,
    kind: Kind,
    total: usize = 0,
    paths: std.ArrayList(Bytes) = .empty,
    result: Result = .empty,
    failure: ?anyerror = null,

    extern fn rho_clipboard_read(c_int, *anyopaque, *const fn (*anyopaque, ?[*]const u8, usize) callconv(.c) c_int) c_int;
    extern fn rho_clipboard_copy([*]const u8, usize) c_int;
    fn append(self: *Darwin, bytes: Bytes) !void {
        try limits.check(self.total, bytes.len, limits.max.frame);
        self.total += bytes.len;
        if (self.kind == .files) {
            try limits.check(self.paths.items.len, 1, 4096);
            try self.paths.append(self.arena, try filePath(self.arena, bytes));
            self.result = .{ .files = self.paths.items };
        } else self.result = try payload(self.arena, self.kind, bytes);
    }
    fn push(ctx: *anyopaque, data: ?[*]const u8, len: usize) callconv(.c) c_int {
        const self: *Darwin = @ptrCast(@alignCast(ctx));
        self.append(if (data) |ptr| ptr[0..len] else if (len == 0) "" else return 0) catch |err| {
            self.failure = err;
            return 0;
        };
        return 1;
    }
    fn read(a: Allocator, kind: Kind) !Result {
        var state = Darwin{ .arena = a, .kind = kind };
        const status = rho_clipboard_read(@backingInt(kind), &state, push);
        if (state.failure) |err| return err;
        return switch (status) {
            0 => .empty,
            1 => state.result,
            else => error.ClipboardTransfer,
        };
    }
};

fn windowsText(a: Allocator, buffer: []const u16) !Result {
    const end = std.mem.findScalar(u16, buffer, 0) orelse return error.ClipboardTransfer;
    if (end == 0) return .empty;
    try limits.check(0, end, limits.max.frame / 2);
    const text = std.unicode.utf16LeToUtf8Alloc(a, buffer[0..end]) catch return error.ClipboardTransfer;
    try limits.check(0, text.len, limits.max.frame);
    return .{ .text = text };
}

const Windows = struct {
    extern "user32" fn OpenClipboard(?*anyopaque) callconv(.winapi) i32;
    extern "user32" fn CloseClipboard() callconv(.winapi) i32;
    extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) i32;
    extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GlobalLock(*anyopaque) callconv(.winapi) ?[*]u16;
    extern "kernel32" fn GlobalSize(*anyopaque) callconv(.winapi) usize;
    extern "kernel32" fn GlobalUnlock(*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GlobalFree(*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
    extern "user32" fn SetClipboardData(u32, *anyopaque) callconv(.winapi) ?*anyopaque;

    fn copy(a: Allocator, owner: *anyopaque, text: Bytes) !void {
        const utf16 = try windowsBuffer(a, text);
        defer a.free(utf16);
        const handle = GlobalAlloc(0x0002, (utf16.len + 1) * 2) orelse return error.OutOfMemory;
        var transferred = false;
        defer if (!transferred) {
            _ = GlobalFree(handle);
        };
        const ptr = GlobalLock(handle) orelse return error.ClipboardTransfer;
        @memcpy(ptr[0 .. utf16.len + 1], utf16[0 .. utf16.len + 1]);
        _ = GlobalUnlock(handle);
        if (OpenClipboard(owner) == 0) return error.ClipboardTransfer;
        defer _ = CloseClipboard();
        if (EmptyClipboard() == 0 or SetClipboardData(13, handle) == null) return error.ClipboardTransfer;
        transferred = true;
    }

    fn read(a: Allocator, kind: Kind) !Result {
        if (kind != .text) return .unsupported;
        if (OpenClipboard(null) == 0) return error.ClipboardTransfer;
        defer _ = CloseClipboard();
        const unicode_text = 13;
        if (IsClipboardFormatAvailable(unicode_text) == 0) return .empty;
        const handle = GetClipboardData(unicode_text) orelse return error.ClipboardTransfer;
        const size = GlobalSize(handle);
        try limits.check(0, size, limits.max.frame);
        const ptr = GlobalLock(handle) orelse return error.ClipboardTransfer;
        defer _ = GlobalUnlock(handle);
        return windowsText(a, ptr[0 .. size / 2]);
    }
};

fn windowsBuffer(a: Allocator, text: Bytes) ![:0]u16 {
    var units = try std.unicode.calcUtf16LeLen(text);
    for (text, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or text[i - 1] != '\r')) units += 1;
    }
    try limits.check(units, 1, limits.max.frame / 2);
    const buf = try a.allocSentinel(u16, units, 0);
    errdefer a.free(buf);
    var end = try std.unicode.utf8ToUtf16Le(buf, text);
    var dest = units;
    while (dest > end) {
        end -= 1;
        dest -= 1;
        buf[dest] = buf[end];
        if (buf[end] == '\n' and (end == 0 or buf[end - 1] != '\r')) {
            dest -= 1;
            buf[dest] = '\r';
        }
    }
    return buf;
}

pub const Copy = enum { unsupported, written };
/// X11 requires a persistent selection owner; Windows requires a host-owned HWND.
pub const CopyOptions = struct {
    window: ?*anyopaque = null,
    selection: ?struct {
        display: Bytes,
        ctx: *anyopaque,
        retain: *const fn (*anyopaque, Bytes, Bytes) anyerror!Copy,
    } = null,
};

fn validateText(text: Bytes) !void {
    try limits.check(0, text.len, limits.max.frame);
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return error.InvalidClipboardText;
}

/// Explicit host action only. Never substitute an empty write for a failed read.
pub fn copyText(a: Allocator, text: Bytes, options: CopyOptions) !Copy {
    try validateText(text);
    switch (builtin.os.tag) {
        .macos => if (Darwin.rho_clipboard_copy(text.ptr, text.len) != 1) return error.ClipboardTransfer,
        .windows => try Windows.copy(a, options.window orelse return .unsupported, text),
        .linux => {
            const owner = options.selection orelse return .unsupported;
            if (owner.display.len == 0) return .unsupported;
            return owner.retain(owner.ctx, owner.display, text);
        },
        else => return .unsupported,
    }
    return .written;
}

/// Call from a host worker, never the terminal input loop. The result belongs to the request arena.
pub fn read(a: Allocator, kind: Kind) !Result {
    return switch (builtin.os.tag) {
        .macos => Darwin.read(a, kind),
        .windows => Windows.read(a, kind),
        else => .unsupported,
    };
}

/// Nonblocking X11 owner. The host supplies XCB events, never a blocking property wait.
pub const X11 = struct {
    pub const Event = union(enum) { pending, empty, data: Bytes, incr, chunk: Bytes };
    pub const Connection = struct {
        ctx: *anyopaque,
        poll: *const fn (*anyopaque) anyerror!Event,
        close: *const fn (*anyopaque) void,
    };
    pub const Backend = struct {
        ctx: *anyopaque,
        open: *const fn (*anyopaque, Bytes, Kind) anyerror!?Connection,
    };
    gpa: Allocator,
    kind: Kind,
    deadline: i64,
    connection: ?Connection,
    incremental: bool = false,
    buffer: std.ArrayList(u8) = .empty,
    closed: bool = false,

    pub fn begin(gpa: Allocator, backend: Backend, display: ?Bytes, kind: Kind, now_ms: i64) !X11 {
        const address = display orelse "";
        return .{
            .gpa = gpa,
            .kind = kind,
            .deadline = now_ms +| 2000,
            .connection = if (address.len == 0 or kind == .files) null else try backend.open(backend.ctx, address, kind),
        };
    }
    pub fn deinit(self: *X11) void {
        if (self.closed) return;
        self.closed = true;
        if (self.connection) |c| c.close(c.ctx);
        self.connection = null;
        self.buffer.deinit(self.gpa);
        self.buffer = .empty;
    }
    /// One event per call. Wake at deadline even when the display stops sending events.
    pub fn poll(self: *X11, a: Allocator, now_ms: i64) !?Result {
        if (self.closed) return error.ClipboardClosed;
        var pending = false;
        defer if (!pending) self.deinit();
        const c = self.connection orelse return .unsupported;
        if (now_ms >= self.deadline) return error.ClipboardTimeout;
        switch (try c.poll(c.ctx)) {
            .pending => {},
            .empty => return if (self.incremental) error.ClipboardTransfer else .empty,
            .data => |bytes| return if (self.incremental) error.ClipboardTransfer else try payload(a, self.kind, bytes),
            .incr => {
                if (self.incremental) return error.ClipboardTransfer;
                self.incremental = true;
            },
            .chunk => |bytes| {
                if (!self.incremental) return error.ClipboardTransfer;
                if (bytes.len == 0) return try payload(a, self.kind, self.buffer.items);
                try limits.append(self.gpa, &self.buffer, bytes, limits.max.frame);
            },
        }
        pending = true;
        return null;
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "copy validates before opening a clipboard and bounds the Windows NUL-terminated payload" {
    const t = std.testing;
    for ([_]Bytes{ "", "a\x00b", "\xff" }) |bad| try t.expectError(error.InvalidClipboardText, copyText(t.allocator, bad, .{}));
    const source = "\n中🌍\r\nline\n\n";
    const units = try windowsBuffer(t.allocator, source);
    defer t.allocator.free(units);
    const result = try windowsText(t.allocator, units[0 .. units.len + 1]);
    defer t.allocator.free(result.text);
    try t.expectEqualStrings("\r\n中🌍\r\nline\r\n\r\n", result.text);
}

test "native file URLs preserve list boundaries and Windows text ends at UTF-16 NUL" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var mac = Darwin{ .arena = a, .kind = .files };
    try mac.append("file:///tmp/a%20b");
    try mac.append("file://localhost/tmp/c%0Ad");
    try t.expectEqualStrings("/tmp/a b", mac.result.files[0]);
    try t.expectEqualStrings("/tmp/c\nd", mac.result.files[1]);
    try t.expectError(error.ClipboardTransfer, mac.append("file:///tmp/a%00b"));
    var png = Darwin{ .arena = a, .kind = .png };
    try t.expectError(error.ClipboardTransfer, png.append(""));
    try t.expect((try payload(a, .text, "")) == .empty);
    const text = try windowsText(a, &.{ 'A', 0xd83c, 0xdf0d, 0, 'z' });
    try t.expectEqualStrings("A🌍", text.text);
    try t.expectError(error.ClipboardTransfer, windowsText(a, &.{ 0xd800, 0 }));
    try t.expect((try windowsText(a, &.{0})) == .empty);
}

test "missing display, disconnect, empty selection, INCR timeout and recovery are distinct" {
    const t = std.testing;
    const Fake = struct {
        opens: usize = 0,
        closes: usize = 0,
        event: X11.Event = .empty,
        fn open(ctx: *anyopaque, _: Bytes, _: Kind) !?X11.Connection {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.opens += 1;
            if (self.opens == 1) return null;
            return .{ .ctx = ctx, .poll = poll, .close = close };
        }
        fn poll(ctx: *anyopaque) !X11.Event {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.event;
        }
        fn close(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.closes += 1;
        }
    };
    var f = Fake{};
    const backend = X11.Backend{ .ctx = &f, .open = Fake.open };
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]?Bytes{ null, ":0", ":0" }, 0..) |display, i| {
        var x = try X11.begin(t.allocator, backend, display, .text, 0);
        defer x.deinit();
        const r = (try x.poll(a, 0)).?;
        try t.expect(if (i < 2) r == .unsupported else r == .empty);
    }
    try t.expectEqual(2, f.opens);
    var x = try X11.begin(t.allocator, backend, ":0", .text, 0);
    defer x.deinit();
    f.event = .incr;
    try t.expect(try x.poll(a, 0) == null);
    f.event = .{ .chunk = "partial" };
    try t.expect(try x.poll(a, 10) == null);
    try t.expectError(error.ClipboardTimeout, x.poll(a, 2000));
    try t.expect(x.buffer.capacity == 0 and f.closes == 2);
    var broken = try X11.begin(t.allocator, backend, ":0", .text, 2500);
    defer broken.deinit();
    f.event = .{ .data = "\xff" };
    try t.expectError(error.ClipboardTransfer, broken.poll(a, 2501));
    try t.expectEqual(3, f.closes);
    var png = try X11.begin(t.allocator, backend, ":0", .png, 2600);
    defer png.deinit();
    f.event = .incr;
    try t.expect(try png.poll(a, 2601) == null);
    f.event = .{ .chunk = "" };
    try t.expectError(error.ClipboardTransfer, png.poll(a, 2602));
    try t.expectEqual(4, f.closes);
    var recovered = try X11.begin(t.allocator, backend, ":0", .text, 3000);
    defer recovered.deinit();
    f.event = .{ .data = "ok" };
    try t.expectEqualStrings("ok", (try recovered.poll(a, 3001)).?.text);
}
