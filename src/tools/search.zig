//! Explicit read-only search. No shell, project executables, downloads or config arguments.
// Pi core/tools/{grep,find,ls}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const child = @import("../platform/child.zig");
const rt = @import("../runtime.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const tree = @import("path.zig");
const output = @import("search_output.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
pub const Kind = output.Kind;

pub fn declaration(kind: Kind) msg.Declaration {
    return switch (kind) {
        .ls => .{ .name = "ls", .description = "List a project directory including hidden entries. Directories end in /. Default limit 500, maximum output 50 KiB.", .parameters = .{ .bytes =
        \\{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"number"}},"additionalProperties":false}
        } },
        .find => .{ .name = "find", .description = "Find project files using a glob relative to path. Basenames match at any depth. Default limit 1000, maximum output 50 KiB.", .parameters = .{ .bytes =
        \\{"type":"object","required":["pattern"],"properties":{"path":{"type":"string"},"pattern":{"type":"string"},"limit":{"type":"number"}},"additionalProperties":false}
        } },
        .grep => .{ .name = "grep", .description = "Search a project directory or file with ripgrep. Optional glob, ignoreCase, literal and context. Default 100 matches or 50 KiB.", .parameters = .{ .bytes =
        \\{"type":"object","required":["pattern"],"properties":{"path":{"type":"string"},"pattern":{"type":"string"},"glob":{"type":"string"},"ignoreCase":{"type":"boolean"},"literal":{"type":"boolean"},"context":{"type":"number"},"limit":{"type":"number"}},"additionalProperties":false}
        } },
    };
}

fn count(args: Value, key: Bytes, default: usize, min: usize) !usize {
    const raw = wire.field(args, key) orelse return default;
    const n: f64 = switch (raw) {
        .float => raw.float,
        .integer => @floatFromInt(raw.integer),
        else => return error.InvalidLimit,
    };
    if (!std.math.isFinite(n) or n > 10000) return error.InvalidLimit;
    return if (n < 1) min else @intFromFloat(n);
}

fn argument(args: Value, name: Bytes) !?Bytes {
    const s = try wire.str(args, name) orelse return null;
    if (s.len > 32768 or std.mem.findScalar(u8, s, 0) != null) return error.InvalidSearchArgument;
    return s;
}

fn stripDot(s: Bytes) Bytes {
    var rest = s;
    while (std.mem.cutPrefix(u8, rest, "./")) |tail| rest = tail;
    return rest;
}

const Query = struct {
    path: Bytes,
    pattern: Bytes,
    glob: ?Bytes,
    ignore_case: bool,
    literal: bool,
    limit: usize,
    context: usize,

    fn parse(kind: Kind, args: Value) !Query {
        const pattern = try argument(args, "pattern");
        if (kind != .ls and pattern == null) return error.MissingPattern;
        return .{
            .path = try argument(args, "path") orelse ".",
            .pattern = pattern orelse "",
            .glob = try argument(args, "glob"),
            .ignore_case = if (wire.field(args, "ignoreCase")) |v| v.bool else false,
            .literal = if (wire.field(args, "literal")) |v| v.bool else false,
            .limit = try count(args, "limit", switch (kind) {
                .ls => 500,
                .find => 1000,
                .grep => 100,
            }, 1),
            .context = try count(args, "context", 0, 0),
        };
    }
};

const Target = struct {
    dir: c_int,
    input: ?c_int = null,
    file: ?Bytes = null,

    fn close(self: Target) void {
        if (self.input) |fd| _ = c.close(fd);
        _ = c.close(self.dir);
    }

    fn open(a: Allocator, root: tree.Root, kind: Kind, path: Bytes, cancel: *const os.Cancel) !Target {
        try cancel.check();
        const flags: c.O = .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
        const raw = if (std.mem.cutPrefix(u8, path, "file://")) |url| try tree.fileUrl(a, url) else path;
        var cleaned = std.mem.trimEnd(u8, raw, "/");
        while (std.mem.cutSuffix(u8, cleaned, "/.")) |tail| cleaned = std.mem.trimEnd(u8, tail, "/");
        if (raw.len == 0 or std.mem.eql(u8, cleaned, ".") or std.mem.eql(u8, cleaned, root.cwd) or (cleaned.len == 0 and root.cwd.len == 1)) {
            return .{ .dir = try std.posix.openat(root.fd, ".", flags, 0) };
        }
        if (cleaned.len == 0) return error.OutsideWorktree;
        const target = try tree.Path.parse(a, root.cwd, cleaned);
        for (try target.candidates(a)) |name| {
            try cancel.check();
            const parent = tree.Parent.open(root.fd, name, false, cancel) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            defer parent.close();
            const z = try std.posix.toPosixPath(parent.leaf);
            const entry = try tree.lookup(parent.dir, &z) orelse continue;
            if (c.S.ISDIR(entry.mode)) {
                const fd = try std.posix.openatZ(parent.dir, &z, flags, 0);
                errdefer _ = c.close(fd);
                if (!tree.sameFile(entry, try tree.stat(fd))) return error.FileChanged;
                return .{ .dir = fd };
            }
            if (kind != .grep or !c.S.ISREG(entry.mode) or std.mem.endsWith(u8, raw, "/")) return error.NotDir;
            const input = try std.posix.openatZ(parent.dir, &z, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
            errdefer _ = c.close(input);
            if (!tree.sameFile(entry, try tree.stat(input))) return error.FileChanged;
            return .{ .dir = try std.posix.openat(parent.dir, ".", os.search_dir, 0), .input = input, .file = parent.leaf };
        }
        return error.FileNotFound;
    }
};

fn order(_: void, a: Bytes, b: Bytes) std.math.Order {
    const cmp = std.ascii.orderIgnoreCase(b, a);
    return if (cmp == .eq) std.mem.order(u8, b, a) else cmp;
}
fn earlier(_: void, a: Bytes, b: Bytes) bool {
    return order({}, a, b) == .gt;
}

fn list(gpa: Allocator, fd: c_int, rows: *output.Rows, cancel: *const os.Cancel) !void {
    const copy = c.dup(fd);
    if (copy < 0) return error.DirectoryReadFailed;
    const dir = c.fdopendir(copy) orelse {
        _ = c.close(copy);
        return error.DirectoryReadFailed;
    };
    defer _ = c.closedir(dir);
    // Keep only the first N names in sort order even in a directory with millions of entries.
    var heap: std.PriorityQueue(Bytes, void, order) = .empty;
    defer {
        for (heap.items) |entry| gpa.free(entry);
        heap.deinit(gpa);
    }
    while (true) {
        try cancel.check();
        c._errno().* = 0;
        const entry = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.DirectoryReadFailed;
            break;
        };
        if (entry.namlen >= entry.name.len) return error.InvalidDirectoryEntry;
        const name = entry.name[0..entry.namlen];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (heap.count() == rows.limit) {
            rows.more = true;
            if (!earlier({}, name, heap.peek().?)) continue;
            gpa.free(heap.pop().?);
        }
        const saved = try gpa.dupe(u8, name);
        errdefer gpa.free(saved);
        try heap.push(gpa, saved);
    }
    std.mem.sortUnstable(Bytes, heap.items, {}, earlier);
    var buf: [std.posix.PATH_MAX + 1]u8 = undefined;
    for (heap.items) |name| {
        try cancel.check();
        const z = try std.posix.toPosixPath(name);
        const file = try tree.lookup(fd, &z) orelse continue;
        try rows.add(if (c.S.ISDIR(file.mode)) try std.fmt.bufPrint(&buf, "{s}/", .{name}) else name);
    }
}

const Binary = struct {
    path: [:0]const u8,
    info: c.Stat,

    fn inspect(path: [:0]const u8, root: c.Stat) !c.Stat {
        const file = try tree.lookup(c.AT.FDCWD, path.ptr) orelse return error.MissingExecutable;
        if (!c.S.ISREG(file.mode) or file.nlink != 1 or file.mode & 0o022 != 0 or (file.uid != 0 and file.uid != c.geteuid()) or c.access(path.ptr, c.X_OK) != 0) return error.UntrustedExecutable;
        var current: Bytes = path;
        while (std.fs.path.dirname(current)) |parent| {
            const z = try std.posix.toPosixPath(parent);
            const dir = try tree.lookup(c.AT.FDCWD, &z) orelse return error.MissingExecutable;
            if (!c.S.ISDIR(dir.mode) or tree.sameFile(root, dir) or dir.mode & 0o002 != 0 or (dir.uid != 0 and dir.uid != c.geteuid())) return error.UntrustedExecutable;
            current = parent;
        }
        return file;
    }

    fn locate(a: Allocator, root: c.Stat, name: Bytes) !Binary {
        var dirs = std.mem.splitScalar(u8, std.mem.span(c.getenv("PATH") orelse return error.MissingExecutable), ':');
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        var resolved: [std.posix.PATH_MAX]u8 = undefined;
        while (dirs.next()) |dir| {
            if (!std.fs.path.isAbsolute(dir)) continue;
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
            const canonical = std.mem.span(c.realpath(path.ptr, &resolved) orelse continue);
            const info = inspect(canonical, root) catch continue;
            return .{ .info = info, .path = try a.dupeSentinel(u8, canonical, 0) };
        }
        return error.MissingExecutable;
    }
};

const Args = std.ArrayList(?[*:0]const u8);
fn arguments(a: Allocator, kind: Kind, binary: Binary, target: Target, query: Query, cancel: *const os.Cancel) ![:null]const ?[*:0]const u8 {
    var args: Args = .empty;
    try args.appendSlice(a, &.{ binary.path.ptr, "--color=never", "--threads=1", "--hidden", "--no-ignore-parent" });
    try cancel.check();
    if (try tree.lookup(target.dir, ".git") == null) try args.append(a, "--no-require-git");
    try cancel.check();
    if (kind == .grep) {
        try args.appendSlice(a, &.{ "--json", "--no-config", "--no-ignore-global", "--no-follow", "--no-mmap", "--line-number" });
        if (query.ignore_case) try args.append(a, "--ignore-case");
        if (query.literal) try args.append(a, "--fixed-strings");
        if (query.glob) |glob| {
            const pattern = if (std.mem.cutPrefix(u8, glob, "!")) |tail| try a.print("!{s}", .{stripDot(tail)}) else stripDot(glob);
            try args.append(a, (try a.printSentinel("--glob={s}", .{pattern}, 0)).ptr);
        }
        if (query.context != 0) try args.append(a, (try a.printSentinel("--context={d}", .{query.context}, 0)).ptr);
        try args.appendSlice(a, &.{ "--", (try a.dupeSentinel(u8, query.pattern, 0)).ptr, if (target.input != null) "-" else "." });
    } else {
        try args.appendSlice(a, &.{ "--print0", "--type=f", "--type=d", "--glob", "--max-results", (try a.printSentinel("{d}", .{query.limit + 1}, 0)).ptr });
        var pattern = stripDot(query.pattern);
        if (std.mem.findScalar(u8, pattern, '/') != null) {
            try args.append(a, "--full-path");
            if (!std.fs.path.isAbsolute(pattern)) {
                // fd matches the absolute name. Anchor only the user pattern, never an ancestor.
                var buf: [std.posix.PATH_MAX]u8 = undefined;
                if (c.fcntl(target.dir, c.F.GETPATH, &buf) < 0) return error.WorkingDirectoryUnavailable;
                var anchored: std.ArrayList(u8) = .empty;
                for (std.mem.trimEnd(u8, std.mem.sliceTo(&buf, 0), "/")) |ch| {
                    if (std.mem.findScalar(u8, "\\*?[]{}", ch) != null) try anchored.append(a, '\\');
                    try anchored.append(a, ch);
                }
                try anchored.append(a, '/');
                try anchored.appendSlice(a, pattern);
                for (pattern) |ch| {
                    if (std.ascii.isUpper(ch)) break;
                } else try args.append(a, "--ignore-case");
                pattern = anchored.items;
            }
        }
        try args.appendSlice(a, &.{ "--", (try a.dupeSentinel(u8, pattern, 0)).ptr, "." });
    }
    return args.toOwnedSliceSentinel(a, null);
}

test "cancellation before lookup and immediately after building search argv never spawns" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target: Target = .{ .dir = temp.dir.handle };
    const binary: Binary = .{ .path = "/usr/bin/false", .info = try tree.stat(target.dir) };
    const before = child.test_spawns.load(.monotonic);
    for ([_]Kind{ .grep, .find }) |kind| {
        var cancel: os.Cancel = .{};
        const q = try Query.parse(kind, try wire.parse(a, "{\"pattern\":\"*\"}"));
        const argv = try arguments(a, kind, binary, target, q, &cancel);
        cancel.stop();
        var rows: output.Rows = .{ .a = a, .kind = kind, .limit = q.limit };
        var stream: output.Stream = .{ .gpa = t.allocator, .rows = &rows, .cancel = &cancel };
        defer stream.deinit();
        try t.expectError(error.Aborted, child.run(a, .{ .dir = target.dir, .argv = argv.ptr, .search = true }, &cancel, &stream));
        try t.expectError(error.Aborted, arguments(a, kind, binary, target, q, &cancel));
    }
    try t.expectEqual(before, child.test_spawns.load(.monotonic));
}

pub const Program = struct {
    kind: Kind,
    binary: ?Binary = null,

    pub fn init(a: Allocator, kind: Kind, cwd: Bytes) !Program {
        if (kind == .ls) return .{ .kind = kind };
        const root = try tree.Root.launch(cwd);
        defer root.close();
        const file = Binary.locate(a, try tree.stat(root.fd), if (kind == .grep) "rg" else "fd") catch |err| switch (err) {
            error.MissingExecutable => return if (kind == .grep) error.RipgrepUnavailable else error.FdUnavailable,
            else => return err,
        };
        return .{ .kind = kind, .binary = file };
    }

    pub fn preflight(self: Program, a: Allocator, args: Value, cwd: Bytes, cancel: *const os.Cancel) !void {
        const query = try Query.parse(self.kind, args);
        const root = try tree.Root.launch(cwd);
        defer root.close();
        const target = Target.open(a, root, self.kind, query.path, cancel) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        target.close();
    }

    pub fn run(self: Program, a: Allocator, gpa: Allocator, args: Value, cwd: Bytes, cancel: *const os.Cancel) !rt.Result {
        const query = try Query.parse(self.kind, args);
        try cancel.check();
        const root = try tree.Root.launch(cwd);
        defer root.close();
        const target = try Target.open(a, root, self.kind, query.path, cancel);
        defer target.close();
        var rows: output.Rows = .{ .a = a, .kind = self.kind, .limit = query.limit };
        if (self.kind == .ls) {
            try list(gpa, target.dir, &rows, cancel);
        } else {
            const binary = self.binary orelse return error.MissingExecutable;
            const argv = try arguments(a, self.kind, binary, target, query, cancel);
            const now = try Binary.inspect(binary.path, try tree.stat(root.fd));
            if (!tree.sameFile(binary.info, now) or !std.meta.eql(binary.info.ctime(), now.ctime())) return error.ExecutableChanged;
            try root.verify();
            try cancel.check();
            _ = os.live_children.fetchAdd(1, .seq_cst);
            defer os.childFinished();
            var stream: output.Stream = .{ .rows = &rows, .gpa = gpa, .cancel = cancel, .single_file = target.file, .context = query.context };
            defer stream.deinit();
            const result = child.run(a, .{ .dir = target.dir, .argv = argv.ptr, .input = target.input, .search = true, .timeout_ms = 60000 }, cancel, &stream) catch |err| {
                if (err != error.SearchComplete) return err;
                try cancel.check();
                return rows.finish();
            };
            if (result.cleanup_unknown) return error.ProcessOutcomeUnknown;
            try cancel.check();
            if (result.reason != .exited) return error.SearchTimedOut;
            if (result.exit_code != 0 and !(self.kind == .grep and result.exit_code == 1 and stream.matches == 0)) return error.SearchFailed;
            if (stream.frame.items.len != 0) return error.IncompleteSearchRecord;
        }
        return rows.finish();
    }
};
