//! Explicit read-only search. No shell, project executables, downloads or config arguments.
// Pi core/tools/{grep,find,ls}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const child = @import("../platform/child.zig");
const rt = @import("../runtime.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const tree = @import("../platform/path.zig");
const output = @import("search_output.zig");
const limits = @import("../limits.zig");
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
    if (!std.math.isFinite(n) or n > output.max_limit) return error.InvalidLimit;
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

fn checkedInput(dir: c_int, leaf: [*:0]const u8, entry: c.Stat, credentials: tree.CredentialFiles) !c_int {
    if (!c.S.ISREG(entry.mode)) return error.NotRegularFile;
    const fd = try std.posix.openatZ(dir, leaf, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
    errdefer _ = c.close(fd);
    const actual = try tree.stat(fd);
    if (!tree.sameFile(entry, actual)) return error.FileChanged;
    try credentials.check(dir, std.mem.span(leaf), actual);
    return fd;
}

test "a candidate replaced after listing cannot redirect grep through a symlink" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "found", .data = "old" });
    const listed = (try tree.lookup(tmp.dir.handle, "found")).?;
    try tmp.dir.rename("found", tmp.dir, "other", t.io);
    try tmp.dir.symLink(t.io, "other", "found", .{});
    try t.expectError(error.SymLinkLoop, checkedInput(tmp.dir.handle, "found", listed, .{}));
    try tmp.dir.deleteFile(t.io, "found");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "found", .data = "new" });
    try t.expectError(error.FileChanged, checkedInput(tmp.dir.handle, "found", listed, .{}));
}

const Target = struct {
    dir: c_int,
    credentials: tree.CredentialFiles = .{},
    input: ?c_int = null,
    file: ?Bytes = null,

    fn close(self: Target) void {
        if (self.input) |fd| _ = c.close(fd);
        _ = c.close(self.dir);
    }

    fn open(a: Allocator, root: tree.Root, kind: Kind, path: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !Target {
        try cancel.check();
        const flags: c.O = .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
        const raw = if (std.mem.cutPrefix(u8, path, "file://")) |url| try tree.fileUrl(a, url) else path;
        var cleaned = std.mem.trimEnd(u8, raw, "/");
        while (std.mem.cutSuffix(u8, cleaned, "/.")) |tail| cleaned = std.mem.trimEnd(u8, tail, "/");
        if (raw.len == 0 or std.mem.eql(u8, cleaned, ".") or std.mem.eql(u8, cleaned, root.cwd) or (cleaned.len == 0 and root.cwd.len == 1)) {
            return .{ .dir = try std.posix.openat(root.fd, ".", flags, 0), .credentials = credentials };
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
                return .{ .dir = fd, .credentials = credentials };
            }
            if (kind != .grep or !c.S.ISREG(entry.mode) or std.mem.endsWith(u8, raw, "/")) return error.NotDir;
            const input = try checkedInput(parent.dir, &z, entry, credentials);
            errdefer _ = c.close(input);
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
        try rows.addName(if (c.S.ISDIR(file.mode)) try std.fmt.bufPrint(&buf, "{s}/", .{name}) else name);
    }
}

const Binary = struct {
    path: [:0]const u8,
    info: c.Stat,
    ripgrep: bool = false,

    fn inspect(path: [:0]const u8, root: c.Stat) !c.Stat {
        const file = try tree.lookup(c.AT.FDCWD, path.ptr) orelse return error.MissingExecutable;
        if (!c.S.ISREG(file.mode) or file.nlink != 1 or file.mode & 0o022 != 0 or (file.uid != 0 and file.uid != c.geteuid()) or c.access(path.ptr, c.X_OK) != 0) return error.UntrustedExecutable;
        try checkDirs(std.fs.path.dirname(path).?, root, false);
        return file;
    }

    fn checkDirs(path: Bytes, root: c.Stat, allow_links: bool) anyerror!void {
        var current: ?Bytes = path;
        while (current) |parent| : (current = std.fs.path.dirname(parent)) {
            const z = try std.posix.toPosixPath(parent);
            const dir = try tree.lookup(c.AT.FDCWD, &z) orelse return error.MissingExecutable;
            if (allow_links and c.S.ISLNK(dir.mode)) {
                var buf: [std.posix.PATH_MAX]u8 = undefined;
                const target = c.realpath(&z, &buf) orelse return error.MissingExecutable;
                try checkDirs(std.mem.span(target), root, false);
                continue;
            }
            if (!c.S.ISDIR(dir.mode) or tree.sameFile(root, dir) or dir.mode & 0o002 != 0 or (dir.uid != 0 and dir.uid != c.geteuid())) return error.UntrustedExecutable;
        }
    }

    fn locate(a: Allocator, root: c.Stat, name: Bytes) !Binary {
        var dirs = std.mem.splitScalar(u8, std.mem.span(c.getenv("PATH") orelse return error.MissingExecutable), ':');
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        var resolved: [std.posix.PATH_MAX]u8 = undefined;
        while (dirs.next()) |raw| {
            if (!std.fs.path.isAbsolute(raw)) continue;
            const trimmed = std.mem.trimEnd(u8, raw, "/");
            const dir: Bytes = if (trimmed.len == 0) "/" else trimmed;
            // A link in the directory and a link in the executable can cross different roots.
            checkDirs(dir, root, true) catch continue;
            const z = std.posix.toPosixPath(dir) catch continue;
            const real_dir = std.mem.span(c.realpath(&z, &resolved) orelse continue);
            checkDirs(real_dir, root, false) catch continue;
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ real_dir, name }, 0) catch continue;
            const canonical = std.mem.span(c.realpath(path.ptr, &resolved) orelse continue);
            const info = inspect(canonical, root) catch continue;
            return .{ .info = info, .path = try a.dupeSentinel(u8, canonical, 0), .ripgrep = std.mem.eql(u8, name, "rg") };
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
        if (query.glob) |glob| {
            const pattern = if (std.mem.cutPrefix(u8, glob, "!")) |tail| try a.print("!{s}", .{stripDot(tail)}) else stripDot(glob);
            try args.append(a, (try a.printSentinel("--glob={s}", .{pattern}, 0)).ptr);
        }
        if (target.input != null) {
            try grepArgs(a, &args, query);
            try args.append(a, "-");
            return args.toOwnedSliceSentinel(a, null);
        }
        try args.appendSlice(a, &.{ "--files", "--null", "--no-config", "--no-ignore-global", "--no-follow", "--", "." });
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

fn grepArgs(a: Allocator, args: *Args, query: Query) !void {
    try args.appendSlice(a, &.{ "--json", "--no-config", "--no-ignore-global", "--no-follow", "--no-mmap", "--line-number" });
    if (query.ignore_case) try args.append(a, "--ignore-case");
    if (query.literal) try args.append(a, "--fixed-strings");
    if (query.context != 0) try args.append(a, (try a.printSentinel("--context={d}", .{query.context}, 0)).ptr);
    try args.appendSlice(a, &.{ "--", (try a.dupeSentinel(u8, query.pattern, 0)).ptr });
}

const batch_size = 32;
const Candidates = struct {
    root: tree.Root,
    binary: Binary,
    target: Target,
    query: Query,
    deadline: i64,
    stream: *output.Stream,
    names: std.ArrayList(u8) = .empty,
    count: usize = 0,
    ran: bool = false,

    pub fn push(self: *Candidates, bytes: Bytes) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            try self.stream.cancel.check();
            const end = std.mem.findScalarPos(u8, bytes, pos, 0) orelse bytes.len;
            const next = if (end == bytes.len) end else end + 1;
            try limits.append(self.stream.gpa, &self.names, bytes[pos..next], batch_size * std.posix.PATH_MAX);
            if (end == bytes.len) return;
            pos = next;
            self.count += 1;
            // The producer sees pipe backpressure while this fixed-size batch is searched.
            if (self.count == batch_size) try self.flush();
        }
    }

    fn flush(self: *Candidates) !void {
        if (self.names.getLastOrNull()) |last| if (last != 0) return error.IncompleteSearchRecord;
        if (self.ran and self.count == 0) return;
        try grepBatch(self.stream.gpa, self.root, self.binary, self.target, self.query, self.names.items, self.deadline, self.stream);
        self.ran = true;
        self.names.clearRetainingCapacity();
        self.count = 0;
        if (self.stream.rows.more) return error.SearchComplete;
    }
};

fn runChild(a: Allocator, root: tree.Root, binary: Binary, spec: child.Spec, deadline: i64, cancel: *const os.Cancel, sink: anytype) !void {
    const now = try Binary.inspect(binary.path, try tree.stat(root.fd));
    if (!tree.sameFile(binary.info, now) or !std.meta.eql(binary.info.ctime(), now.ctime())) return error.ExecutableChanged;
    try root.verify();
    try cancel.check();
    var launch = spec;
    const left = deadline - os.nowMs(.MONOTONIC);
    if (left <= 0) return error.SearchTimedOut;
    launch.timeout_ms = left;
    const result = try child.run(a, launch, cancel, sink);
    if (result.cleanup_unknown) return error.ProcessOutcomeUnknown;
    try cancel.check();
    if (result.reason != .exited) return error.SearchTimedOut;
    if (result.exit_code != 0 and !(result.exit_code == 1 and binary.ripgrep)) return error.SearchFailed;
}

/// Never give rg a tree to open for content. Its --files pass supplies names only;
/// re-open each beneath the pinned search root and pass the checked FD, not its name.
fn directoryGrep(gpa: Allocator, root: tree.Root, binary: Binary, target: Target, query: Query, listing: child.Spec, deadline: i64, stream: *output.Stream) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var candidates: Candidates = .{ .root = root, .binary = binary, .target = target, .query = query, .deadline = deadline, .stream = stream };
    defer candidates.names.deinit(gpa);
    try runChild(pool.allocator(), root, binary, listing, deadline, stream.cancel, &candidates);
    try candidates.flush();
}

fn grepBatch(gpa: Allocator, root: tree.Root, binary: Binary, target: Target, query: Query, data: Bytes, deadline: i64, stream: *output.Stream) !void {
    var names = std.mem.tokenizeScalar(u8, data, 0);
    var batch = std.heap.ArenaAllocator.init(gpa);
    defer batch.deinit();
    const scratch = batch.allocator();
    var descriptors: [batch_size]c_int = undefined;
    var inputs: [descriptors.len]output.Input = undefined;
    var n: usize = 0;
    defer for (descriptors[0..n]) |fd| {
        _ = c.close(fd);
    };
    var args: Args = .empty;
    try args.appendSlice(scratch, &.{ binary.path.ptr, "--threads=1", "--color=never" });
    try grepArgs(scratch, &args, query);
    while (n < descriptors.len) {
        try stream.cancel.check();
        const raw = names.next() orelse break;
        const path = std.mem.cutPrefix(u8, raw, "./") orelse raw;
        if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
        const parent = try tree.Parent.open(target.dir, path, false, stream.cancel);
        defer parent.close();
        const z = try std.posix.toPosixPath(parent.leaf);
        const item = try tree.lookup(parent.dir, &z) orelse return error.FileChanged;
        const fd = checkedInput(parent.dir, &z, item, target.credentials) catch |err| {
            if (err == error.ProtectedCredential) continue;
            return err;
        };
        descriptors[n] = fd;
        n += 1;
        const label = try scratch.printSentinel("/dev/fd/{d}", .{fd}, 0);
        inputs[n - 1] = .{ .path = path, .label = label };
        try args.append(scratch, label.ptr);
    }
    // Parse the regex against /dev/null even if the listing was empty.
    if (n == 0) try args.append(scratch, "-");
    stream.inputs = inputs[0..n];
    defer stream.inputs = &.{};
    try runChild(scratch, root, binary, .{ .dir = target.dir, .search = true, .inherit = descriptors[0..n], .argv = (try args.toOwnedSliceSentinel(scratch, null)).ptr }, deadline, stream.cancel, stream);
    if (stream.frame.items.len != 0) return error.IncompleteSearchRecord;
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

    pub fn preflight(self: Program, a: Allocator, args: Value, cwd: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !void {
        const query = try Query.parse(self.kind, args);
        const root = try tree.Root.launch(cwd);
        defer root.close();
        const target = Target.open(a, root, self.kind, query.path, credentials, cancel) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        target.close();
    }

    pub fn run(self: Program, a: Allocator, gpa: Allocator, args: Value, cwd: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) !rt.Result {
        const query = try Query.parse(self.kind, args);
        try cancel.check();
        const root = try tree.Root.launch(cwd);
        defer root.close();
        const target = try Target.open(a, root, self.kind, query.path, credentials, cancel);
        defer target.close();
        var rows: output.Rows = .{ .a = a, .kind = self.kind, .limit = query.limit };
        if (self.kind == .ls) {
            try list(gpa, target.dir, &rows, cancel);
        } else {
            const binary = self.binary orelse return error.MissingExecutable;
            const argv = try arguments(a, self.kind, binary, target, query, cancel);
            const deadline = os.nowMs(.MONOTONIC) + 60000;
            _ = os.live_children.fetchAdd(1, .seq_cst);
            defer os.childFinished();
            var stream: output.Stream = .{ .rows = &rows, .gpa = gpa, .cancel = cancel, .single_file = target.file, .context = query.context };
            defer stream.deinit();
            const spec: child.Spec = .{ .dir = target.dir, .argv = argv.ptr, .input = target.input, .search = true };
            const result = if (self.kind == .grep and target.input == null)
                directoryGrep(gpa, root, binary, target, query, spec, deadline, &stream)
            else
                runChild(a, root, binary, spec, deadline, cancel, &stream);
            result catch |err| {
                if (err != error.SearchComplete) return err;
                try cancel.check();
                return rows.finish();
            };
            try cancel.check();
            if (stream.frame.items.len != 0) return error.IncompleteSearchRecord;
        }
        return rows.finish();
    }
};
