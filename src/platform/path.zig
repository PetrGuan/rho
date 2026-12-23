//! Model paths, not user-supplied @attachments. Pi core/tools/path-utils.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const unicode = @import("unicode.zig");
const os = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn fileUrl(a: Allocator, url: Bytes) !Bytes {
    const slash = std.mem.findScalar(u8, url, '/') orelse return error.BadPathName;
    if (slash != 0 and !std.ascii.eqlIgnoreCase(url[0..slash], "localhost")) return error.OutsideWorktree;
    if (std.mem.findAny(u8, url, "?#") != null) return error.BadPathName;
    const out = try a.alloc(u8, url.len - slash);
    var n: usize = 0;
    var i = slash;
    while (i < url.len) : (i += 1) {
        if (url[i] == '%') {
            if (i + 2 >= url.len or !std.ascii.isHex(url[i + 1]) or !std.ascii.isHex(url[i + 2])) return error.BadPathName;
            out[n] = try std.fmt.parseInt(u8, url[i + 1 .. i + 3], 16);
            if (out[n] == '/') return error.BadPathName;
            i += 2;
        } else out[n] = url[i];
        n += 1;
    }
    if (!std.unicode.utf8ValidateSlice(out[0..n])) return error.InvalidUtf8;
    return out[0..n];
}

/// Validate *all* components before write is allowed to create even the first directory.
pub fn relative(cwd: Bytes, path: Bytes) !Bytes {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    const name = if (path[0] != '/') path else blk: {
        const tail = std.mem.cutPrefix(u8, path, cwd) orelse return error.OutsideWorktree;
        if (cwd.len != 1 and !std.mem.startsWith(u8, tail, "/")) return error.OutsideWorktree;
        break :blk std.mem.trimStart(u8, tail, "/");
    };
    try validate(name);
    return name;
}

fn validate(name: Bytes) !void {
    if (name.len == 0 or name[0] == '/' or std.mem.findScalar(u8, name, 0) != null) return error.BadPathName;
    if (name.len >= std.posix.PATH_MAX) return error.NameTooLong;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.OutsideWorktree;
        if (part.len > std.posix.NAME_MAX) return error.NameTooLong;
        if (it.index == null and (part.len == 0 or std.mem.eql(u8, part, "."))) return error.NotRegularFile;
    }
}

pub const Path = struct {
    input: Bytes,
    name: Bytes,
    fixed: usize = 0,

    pub fn parse(a: Allocator, cwd: Bytes, input: Bytes) !Path {
        if (input.len > 3 * std.posix.PATH_MAX + 16) return error.NameTooLong;
        if (std.mem.cutPrefix(u8, input, "file://")) |url| return .{ .input = input, .name = try relative(cwd, try fileUrl(a, url)) };
        if (std.mem.cutPrefix(u8, input, "~/")) |suffix| {
            const home = std.mem.span(c.getenv("HOME") orelse return error.NoHome);
            if (!std.mem.startsWith(u8, home, "/") or !std.unicode.utf8ValidateSlice(home)) return error.BadPathName;
            const name = try relative(cwd, try std.mem.concat(a, u8, &.{ home, "/", suffix }));
            return .{ .input = input, .name = name, .fixed = name.len -| suffix.len };
        }
        if (std.mem.eql(u8, input, "~")) return error.NotRegularFile;
        return .{ .input = input, .name = try relative(cwd, input) };
    }

    /// A forbidden existing target invalidates sibling effects. Missing names may be
    /// created by an earlier call. No path selected here is trusted at execution time.
    pub fn preflight(self: Path, a: Allocator, root: Root, access: enum { read, edit, write }, credentials: CredentialFiles, cancel: *const os.Cancel) !void {
        if (access == .write) try credentials.checkWrite(a, root, self.name, cancel);
        const names: []const Bytes = if (access == .write) &.{self.name} else try self.candidates(a);
        for (names) |name| {
            const parent = Parent.walk(root.fd, name, if (access == .write) .preflight else .existing, cancel) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            defer parent.close();
            const z = try std.posix.toPosixPath(parent.leaf);
            if (access != .read) _ = try os.requireWriteDirectory(parent.dir);
            const info = try lookup(parent.dir, &z) orelse continue;
            if (!c.S.ISREG(info.mode)) return error.NotRegularFile;
            if (access == .edit) try credentials.checkWrite(a, root, name, cancel);
            try credentials.check(parent.dir, parent.leaf, info);
            if (access != .read) try checkReplaceable(info);
            const mode: c_uint = if (access == .read) c.R_OK else c.R_OK | c.W_OK;
            if (c.faccessat(parent.dir, &z, mode, c.AT.SYMLINK_NOFOLLOW) != 0) return error.AccessDenied;
            return;
        }
    }

    pub fn display(self: Path, a: Allocator, cwd: Bytes, found: Bytes) !Bytes {
        if (std.mem.eql(u8, self.name, found)) return self.input;
        if (std.mem.cutPrefix(u8, self.input, "file://")) |url| {
            const host = url[0..std.mem.findScalar(u8, url, '/').?];
            const part: std.Uri.Component = .{ .raw = try std.fs.path.join(a, &.{ cwd, found }) };
            return std.fmt.allocPrint(a, "file://{s}{f}", .{ host, std.fmt.alt(part, .formatPath) });
        }
        const prefix = self.input[0 .. self.input.len - (self.name.len - self.fixed)];
        return std.mem.concat(a, u8, &.{ prefix, found[self.fixed..] });
    }

    pub fn candidates(self: Path, a: Allocator) ![]const Bytes {
        var list: std.ArrayList(Bytes) = .empty;
        const given = self.name[self.fixed..];
        const plain = try vary(a, given, .space);
        for ([_]Bytes{ given, plain }, 0..) |s, pass| {
            if (pass == 1 and std.mem.eql(u8, given, plain)) break;
            const nfd = try unicode.normalize(a, s, .nfd);
            for ([_]Bytes{ s, try vary(a, s, .clock), nfd, try vary(a, s, .quote), try vary(a, nfd, .quote) }) |form| {
                for (list.items) |old| {
                    if (std.mem.eql(u8, old[self.fixed..], form)) break;
                } else try list.append(a, if (self.fixed == 0) form else try std.mem.concat(a, u8, &.{ self.name[0..self.fixed], form }));
            }
        }
        return list.items;
    }
};

fn vary(a: Allocator, input: Bytes, kind: enum { space, clock, quote }) !Bytes {
    var it = (try std.unicode.Utf8View.init(input)).iterator();
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    while (it.i < input.len) {
        const start = it.i;
        const ch = it.nextCodepoint().?;
        const to: Bytes = switch (kind) {
            .space => switch (ch) {
                0xa0, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => " ",
                else => continue,
            },
            .clock => if (ch == ' ' and it.i + 3 <= input.len and (std.ascii.eqlIgnoreCase(input[it.i..][0..3], "AM.") or std.ascii.eqlIgnoreCase(input[it.i..][0..3], "PM."))) "\u{202f}" else continue,
            .quote => if (ch == '\'') "’" else continue,
        };
        try out.appendSlice(a, input[from..start]);
        try out.appendSlice(a, to);
        from = it.i;
    }
    if (from == 0) return input;
    try out.appendSlice(a, input[from..]);
    return out.items;
}

pub fn stat(fd: c_int) !c.Stat {
    var info: c.Stat = undefined;
    if (c.fstat(fd, &info) != 0) return error.StatFailed;
    return info;
}

pub fn lookup(dir: c_int, name: [*:0]const u8) !?c.Stat {
    var info: c.Stat = undefined;
    if (c.fstatat(dir, name, &info, c.AT.SYMLINK_NOFOLLOW) == 0) return info;
    return switch (c.errno(-1)) {
        .NOENT => null,
        .ACCES, .PERM => error.AccessDenied,
        else => error.StatFailed,
    };
}

pub const account_prefix = ".rho-account-";
fn accountDirectory(part: Bytes) bool {
    if (part.len != account_prefix.len + 64 or !std.ascii.startsWithIgnoreCase(part, account_prefix)) return false;
    for (part[account_prefix.len..]) |c1| if (!std.ascii.isHex(c1)) return false;
    return true;
}

/// These components remain reserved even with an overridden or missing HOME.
pub fn checkModelWrite(name: Bytes) !void {
    var parts = std.mem.tokenizeScalar(u8, name, '/');
    var rho = false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.ascii.eqlIgnoreCase(part, ".pi")) return error.PiStateIsReadOnly;
        if (accountDirectory(part)) return error.ProtectedCredential;
        if (rho and std.ascii.eqlIgnoreCase(part, "agent")) return error.AgentDirInProject;
        rho = std.ascii.eqlIgnoreCase(part, ".rho");
    }
}

/// Resolve the longest existing ancestor before creating anything. Missing suffixes
/// may denote the same future directory even when their parents use different aliases.
pub fn canonical(a: Allocator, dir: Bytes) !Bytes {
    var name = dir;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    for (0..16) |_| {
        var prefix = name;
        while (prefix.len > 1) {
            // A final slash forces even AT_SYMLINK_NOFOLLOW to dereference a directory link.
            prefix = std.mem.trimEnd(u8, prefix, "/");
            if (prefix.len == 0) return "/";
            const z = try std.posix.toPosixPath(prefix);
            if (c.realpath(&z, &buf)) |resolved| {
                const joined = try std.mem.concat(a, u8, &.{ std.mem.span(resolved), name[prefix.len..] });
                return std.fs.path.resolveAlloc(a, &.{joined});
            }
            if (c.errno(-1) != .NOENT) return error.InvalidAgentDir;
            const parent = std.fs.path.dirname(prefix) orelse return error.InvalidAgentDir;
            if (try lookup(c.AT.FDCWD, &z)) |entry| {
                if (!c.S.ISLNK(entry.mode)) return error.InvalidAgentDir;
                const n = c.readlink(&z, &buf, buf.len);
                if (n <= 0 or n >= buf.len) return error.InvalidAgentDir;
                const dest = buf[0..@intCast(n)];
                if (!std.unicode.utf8ValidateSlice(dest)) return error.InvalidAgentDir;
                const redirected = if (std.fs.path.isAbsolute(dest)) dest else try std.fs.path.join(a, &.{ parent, dest });
                const stem = std.mem.trimEnd(u8, redirected, "/");
                name = try std.mem.concat(a, u8, &.{ stem, name[prefix.len..] });
                if (name.len == 0) return "/";
                break;
            }
            prefix = parent;
        } else return std.fs.path.resolveAlloc(a, &.{name});
    }
    return error.InvalidAgentDir;
}

pub fn identity(name: Bytes, alternate: bool) !?c.Stat {
    const z = try std.posix.toPosixPath(name);
    var current: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, &z, &current, 0) == 0) return current;
    return switch (c.errno(-1)) {
        .NOENT, .NOTDIR => null,
        .ACCES, .PERM, .NAMETOOLONG, .LOOP => if (alternate) null else error.StatFailed,
        else => error.StatFailed,
    };
}

/// Creating a/b may create the directory a. Sibling names still run independently.
pub fn componentsOverlap(a: Bytes, b: Bytes) bool {
    const short, const long = if (a.len < b.len) .{ a, b } else .{ b, a };
    const tail = std.mem.cutPrefix(u8, long, short) orelse return false;
    return tail.len == 0 or tail[0] == '/';
}

/// Resolve identities at use, not when the tools were registered.
pub const CredentialFiles = struct {
    pub const Policy = struct { roots: []const Name, sidecars: []const [:0]const u8 };
    policy: ?*const Policy = null,

    fn asciiName(name: Bytes) bool {
        for (name) |ch| if (!std.ascii.isAscii(ch)) return false;
        return true;
    }

    pub const Name = struct {
        directory: Bytes,
        overridden: bool = false,

        // The same policy applies whether a denial occurs at the root, the file or a later link.
        fn failure(self: Name, err: anyerror) anyerror {
            return switch (err) {
                error.NotDir, error.SymLinkLoop => error.NoCredentialTarget,
                error.AccessDenied, error.PermissionDenied => if (self.overridden) error.NoCredentialTarget else error.CredentialLookupFailed,
                else => err,
            };
        }

        fn open(self: Name) !?c_int {
            // A valid directory name may leave no room for /auth.json in a PATH_MAX buffer.
            var flags = os.search_dir;
            flags.NOFOLLOW = false;
            return std.posix.openat(c.AT.FDCWD, self.directory, flags, 0) catch |err| switch (err) {
                error.FileNotFound => return null,
                error.NameTooLong => return if (self.overridden) error.NoCredentialTarget else error.CredentialLookupFailed,
                else => return self.failure(err),
            };
        }
        fn resolveFile(self: Name, dir: c_int, leaf: [*:0]const u8) !?c.Stat {
            var file: c.Stat = undefined;
            if (c.fstatat(dir, leaf, &file, 0) == 0) return file;
            return switch (c.errno(-1)) {
                .NOENT => null,
                .NOTDIR, .LOOP => error.NoCredentialTarget,
                .ACCES, .PERM => self.failure(error.AccessDenied),
                else => error.CredentialLookupFailed,
            };
        }

        pub fn protects(self: Name, a: Allocator, file: Bytes) !bool {
            return self.overlaps(a, try Future.resolve(a, file), &.{});
        }

        fn overlaps(self: Name, arena: ?Allocator, ours: Future, sidecars: []const [:0]const u8) !bool {
            const dir = try self.open();
            defer if (dir) |fd| {
                _ = c.close(fd);
            };
            if (dir == null) {
                const a = arena orelse return false;
                const parent = Future.resolve(a, self.directory) catch |err| return self.failure(err);
                if (parent.tail.len != 0 and !parent.overlaps(ours)) return false;
            }
            for (0..sidecars.len + 2) |index| {
                const leaf: [:0]const u8 = switch (index) {
                    0 => "auth.json",
                    1 => "mcp-auth.json",
                    else => sidecars[index - 2],
                };
                const matched = self.matches(dir, leaf, arena, ours) catch |err| {
                    const problem = self.failure(err);
                    if (sidecars.len != 0 and problem == error.NoCredentialTarget) continue;
                    return problem;
                };
                if (matched) return true;
            }
            return false;
        }
        fn matches(self: Name, dir: ?c_int, leaf: [:0]const u8, arena: ?Allocator, ours: Future) !bool {
            if (dir) |fd| if (try self.resolveFile(fd, leaf.ptr)) |target| return ours.tail.len == 0 and sameFile(target, ours.base);
            const a = arena orelse return false;
            if (dir) |fd| if (try lookup(fd, leaf.ptr) == null) {
                if (ours.tail.len == 0 or !sameFile(ours.base, try stat(fd))) return false;
                return (try Future.missing(a, fd, leaf)).overlaps(ours);
            };
            // The file itself or an ancestor may be a dangling link into the project.
            const file = try std.fs.path.join(a, &.{ self.directory, leaf });
            return (try Future.resolve(a, file)).overlaps(ours);
        }
    };
    const Future = struct {
        base: c.Stat,
        tail: Bytes,

        fn overlaps(self: Future, other: Future) bool {
            return sameFile(self.base, other.base) and componentsOverlap(self.tail, other.tail);
        }

        fn inTree(a: Allocator, root: Root, name: Bytes, cancel: *const os.Cancel) !Future {
            // cwd + name can exceed PATH_MAX even when both are individually valid.
            const parent = try Parent.walk(root.fd, name, .nearest, cancel);
            defer parent.close();
            if (std.mem.findScalar(u8, parent.leaf, '/') == null) {
                const z = try std.posix.toPosixPath(parent.leaf);
                if (try lookup(parent.dir, &z)) |info| return .{ .base = info, .tail = "" };
            }
            return missing(a, parent.dir, try std.fs.path.resolveAlloc(a, &.{parent.leaf}));
        }

        fn missing(a: Allocator, dir: c_int, tail: Bytes) !Future {
            const fold = sys.fpathconf(dir, sys._PC_CASE_SENSITIVE) != 1;
            return .{ .base = try stat(dir), .tail = try unicode.normalize(a, tail, if (fold) .path_key else .nfd) };
        }

        // Only credential aliases follow links. Keep relative targets relative to the containing fd.
        fn resolve(a: Allocator, file: Bytes) !Future {
            var base = std.fs.path.dirname(file) orelse return error.CredentialLookupFailed;
            var flags = os.search_dir;
            flags.NOFOLLOW = false;
            var dir = while (true) {
                break std.posix.openat(c.AT.FDCWD, base, flags, 0) catch |err| {
                    if (err != error.FileNotFound) return err;
                    base = std.fs.path.dirname(base) orelse return error.CredentialLookupFailed;
                    continue;
                };
            };
            defer _ = c.close(dir);
            var rest = file[base.len..];
            var links: usize = 0;
            walk: while (true) {
                rest = std.mem.trimStart(u8, rest, "/");
                if (rest.len == 0) return .{ .base = try stat(dir), .tail = "" };
                const part = std.mem.sliceTo(rest, '/');
                const z = try std.posix.toPosixPath(part);
                const info = try lookup(dir, &z) orelse {
                    // Once '..' cancels the missing suffix, the next component can be a real link.
                    var depth: usize = 1;
                    var parts = std.mem.tokenizeScalar(u8, rest[part.len..], '/');
                    while (parts.next()) |component| {
                        if (std.mem.eql(u8, component, ".")) continue;
                        if (!std.mem.eql(u8, component, "..")) {
                            depth += 1;
                            continue;
                        }
                        depth -= 1;
                        if (depth == 0) {
                            rest = parts.rest();
                            continue :walk;
                        }
                    }
                    return missing(a, dir, try std.fs.path.resolveAlloc(a, &.{rest}));
                };
                if (c.S.ISLNK(info.mode)) {
                    if (links == 32) return error.SymLinkLoop;
                    links += 1;
                    var buf: [std.posix.PATH_MAX]u8 = undefined;
                    const n = c.readlinkat(dir, &z, &buf, buf.len);
                    if (n < 0) return switch (c.errno(-1)) {
                        .ACCES, .PERM => error.AccessDenied,
                        else => error.CredentialLookupFailed,
                    };
                    if (n == 0 or n >= buf.len) return error.CredentialLookupFailed;
                    const dest = buf[0..@intCast(n)];
                    if (!std.unicode.utf8ValidateSlice(dest)) return error.CredentialLookupFailed;
                    if (std.fs.path.isAbsolute(dest)) {
                        const root = try std.posix.openat(c.AT.FDCWD, "/", os.search_dir, 0);
                        _ = c.close(dir);
                        dir = root;
                    }
                    rest = try std.mem.concat(a, u8, &.{ dest, rest[part.len..] });
                    continue;
                }
                if (part.len == rest.len) return .{ .base = info, .tail = "" };
                const next = try std.posix.openatZ(dir, &z, os.search_dir, 0);
                _ = c.close(dir);
                dir = next;
                if (!sameFile(info, try stat(dir))) return error.FileChanged;
                rest = rest[part.len..];
            }
        }
    };

    pub fn checkWrite(self: CredentialFiles, a: Allocator, root: Root, name: Bytes, cancel: *const os.Cancel) !void {
        if (self.policy == null) return;
        try self.reject(a, try Future.inTree(a, root, name, cancel));
    }
    /// Use the caller's observation of a single leaf, including a future destination.
    pub fn checkLeaf(self: CredentialFiles, a: Allocator, dir: c_int, leaf: Bytes, info: ?c.Stat) !void {
        try self.reject(a, if (info) |entry| .{ .base = entry, .tail = "" } else try Future.missing(a, dir, leaf));
    }
    fn reject(self: CredentialFiles, arena: ?Allocator, file: Future) !void {
        const policy = self.policy orelse return;
        for (policy.roots) |entry| {
            const match = entry.overlaps(arena, file, policy.sidecars) catch |err| switch (err) {
                error.NoCredentialTarget => continue,
                else => return err,
            };
            if (match) return error.ProtectedCredential;
        }
    }

    pub fn exclude(self: CredentialFiles, info: c.Stat) !void {
        // A link *from* a credential path does not change the destination's name or link count.
        try self.reject(null, .{ .base = info, .tail = "" });
    }

    pub fn check(self: CredentialFiles, dir: c_int, leaf: Bytes, info: c.Stat) !void {
        const ascii = asciiName(leaf);
        const sidecar = std.ascii.startsWithIgnoreCase(leaf, ".auth-") and std.ascii.endsWithIgnoreCase(leaf, ".lock");
        try self.exclude(info);
        const auth = if (ascii) sidecar or std.ascii.eqlIgnoreCase(leaf, "auth.json") or std.ascii.eqlIgnoreCase(leaf, "mcp-auth.json") else blk: {
            // A backup outside the configured roots can use a volume-equivalent spelling.
            if (try lookup(dir, "auth.json")) |f| if (sameFile(info, f)) break :blk true;
            if (try lookup(dir, "mcp-auth.json")) |f| if (sameFile(info, f)) break :blk true;
            if (self.policy) |policy| for (policy.sidecars) |name| {
                if (try lookup(dir, name.ptr)) |f| if (sameFile(info, f)) break :blk true;
            };
            break :blk false;
        };
        const data = if (ascii) std.ascii.eqlIgnoreCase(leaf, "data") else if (try lookup(dir, "data")) |f| sameFile(info, f) else false;
        if (auth or data) {
            var buf: os.DirectoryName = undefined;
            const parent = try buf.get(dir);
            if (auth and accountDirectory(parent)) return error.ProtectedCredential;
            // The displaced copy can survive an interrupted cleanup after RENAME_SWAP.
            if (data and parent.len == ".rho-".len + 32 and std.ascii.startsWithIgnoreCase(parent, ".rho-")) return error.ProtectedCredential;
            if (auth and std.ascii.eqlIgnoreCase(parent, "agent")) {
                const up = try std.posix.openat(dir, "..", os.search_dir, 0);
                defer _ = c.close(up);
                const base = try buf.get(up);
                if (std.ascii.eqlIgnoreCase(base, ".rho") or std.ascii.eqlIgnoreCase(base, ".pi")) return error.ProtectedCredential;
            }
        }
        // Don't let an exchange between open and the identity checks expose the old descriptor.
        const name = try std.posix.toPosixPath(leaf);
        if (!sameFile(info, try lookup(dir, &name) orelse return error.FileChanged)) return error.FileChanged;
    }
};

pub fn checkReplaceable(info: c.Stat) !void {
    if (!c.S.ISREG(info.mode)) return error.NotRegularFile;
    if (info.nlink != 1) return error.MultipleHardLinks;
    if (info.uid != c.geteuid() or info.mode & 0o200 == 0) return error.AccessDenied;
    if (info.flags != 0 or info.mode & 0o7000 != 0) return error.UnsupportedFileMetadata;
}

pub fn sameFile(a: c.Stat, b: c.Stat) bool {
    return a.dev == b.dev and a.ino == b.ino;
}

pub const Root = struct {
    fd: c_int,
    cwd: Bytes,

    pub fn launch(cwd: Bytes) !Root {
        // Open the actual launch directory, not a possible replacement at getcwd()'s path.
        const root: Root = .{ .cwd = cwd, .fd = try std.posix.openat(c.AT.FDCWD, ".", os.search_dir, 0) };
        errdefer root.close();
        try root.verify();
        return root;
    }

    pub fn close(self: Root) void {
        _ = c.close(self.fd);
    }

    pub fn verify(self: Root) !void {
        if (!std.fs.path.isAbsolute(self.cwd) or std.mem.findScalar(u8, self.cwd, 0) != null) return error.BadPathName;
        const z = try std.posix.toPosixPath(self.cwd);
        const now = try lookup(c.AT.FDCWD, &z) orelse return error.ProjectChanged;
        if (!sameFile(try stat(self.fd), now)) return error.ProjectChanged;
    }
};

/// Holds the parent directory open across stat, open and rename. Never follows a symlink.
pub const Parent = struct {
    dir: c_int,
    owned: bool,
    leaf: Bytes,

    pub fn open(root: c_int, name: Bytes, create: bool, cancel: ?*const os.Cancel) !Parent {
        return walk(root, name, if (create) .create else .existing, cancel);
    }

    fn walk(root: c_int, name: Bytes, mode: enum { existing, preflight, create, nearest }, cancel: ?*const os.Cancel) !Parent {
        try validate(name);
        var dir = root;
        errdefer if (dir != root) {
            _ = c.close(dir);
        };
        var it = std.mem.splitScalar(u8, name, '/');
        while (it.next()) |part| {
            if (cancel) |token| try token.check();
            if (it.index == null) return .{ .dir = dir, .owned = dir != root, .leaf = part };
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            const child = std.posix.openat(dir, part, os.search_dir, 0) catch |err| blk: {
                if (mode == .existing or err != error.FileNotFound) return err;
                // For identity comparisons keep the entire missing suffix, including this component.
                if (mode == .nearest) return .{ .dir = dir, .owned = dir != root, .leaf = name[it.index.? - 1 - part.len ..] };
                _ = try os.requireWriteDirectory(dir);
                if (mode == .preflight) return err;
                const z = try std.posix.toPosixPath(part);
                if (cancel) |token| try token.check();
                if (c.mkdirat(dir, &z, 0o700) != 0 and c.errno(-1) != .EXIST) return error.CreateDirectoryFailed;
                break :blk try std.posix.openatZ(dir, &z, os.search_dir, 0);
            };
            if (dir != root) _ = c.close(dir);
            dir = child;
        }
        return error.BadPathName;
    }

    pub fn close(self: Parent) void {
        if (self.owned) _ = c.close(self.dir);
    }
};

test "candidate order, deduplication and file URL component boundaries" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const target = try Path.parse(a, "/tmp/a’b", "file:///tmp/a%E2%80%99b/caf%C3%A9%2010%20AM.%23%25");
    const set = try target.candidates(a);
    try t.expectEqualDeep(@as([]const Bytes, &.{ "café 10 AM.#%", "café 10\u{202f}AM.#%", "cafe\u{301} 10 AM.#%" }), set);
    try t.expectEqualStrings("file:///tmp/a%E2%80%99b/caf%C3%A9%2010%E2%80%AFAM.%23%25", try target.display(a, "/tmp/a’b", set[1]));
    const quoted = try Path.parse(a, "/tmp/a'b", "a'b\u{3000}x");
    try t.expectEqualDeep(@as([]const Bytes, &.{ "a'b\u{3000}x", "a’b\u{3000}x", "a'b x", "a’b x" }), try quoted.candidates(a));
    try t.expectError(error.OutsideWorktree, Path.parse(a, "/tmp", "file:///tmp/%2e%2e/file"));
    try t.expectError(error.OutsideWorktree, Path.parse(a, "/tmp", "file://host/tmp/file"));
    for ([_]Bytes{ "a%2fb", "a%", "%00file", "a%gg" }) |bad| try t.expectError(error.BadPathName, Path.parse(a, "/tmp", try std.mem.concat(a, u8, &.{ "file:///tmp/", bad })));
}
