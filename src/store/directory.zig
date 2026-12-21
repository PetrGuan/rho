//! Rho-owned state. Never follow a project-provided link into a user data directory.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const path = @import("../platform/path.zig");
const limits = @import("../limits.zig");
const unicode = @import("../platform/unicode.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn unsafeParent(info: c.Stat) bool {
    return (info.uid != 0 and info.uid != c.geteuid()) or (info.mode & 0o022 != 0 and info.mode & 0o1000 == 0);
}

pub const Location = struct {
    name: Bytes,
    project: bool = false,
    pi: ?c.Stat = null,

    pub fn agent(a: Allocator, cwd: Bytes, option: ?Bytes) !?Location {
        const home = if (c.getenv("HOME")) |p| std.mem.span(p) else null;
        const base = option orelse if (c.getenv("RHO_CODING_AGENT_DIR")) |p| std.mem.span(p) else null;
        if (base == null and (home == null or !std.fs.path.isAbsolute(home.?))) return null;
        const full = try resolve(a, cwd, base orelse "~/.rho/agent");
        const pi = try protectPi(a, cwd, full);
        if (try under(a, full, cwd)) {
            if (base != null) return error.AgentDirInProject;
            return null;
        }
        return .{ .name = full, .pi = pi };
    }

    pub fn local(a: Allocator, cwd: Bytes) !Location {
        const name = try std.fs.path.join(a, &.{ cwd, ".rho" });
        return .{ .name = name, .project = true, .pi = try protectPi(a, cwd, name) };
    }

    pub fn exports(self: Location, a: Allocator, cwd: Bytes, leaf: Bytes) !Location {
        if (@hasDecl(@import("root"), "exportPrepared")) @import("root").exportPrepared();
        if (self.project) return error.InvalidAgentDir;
        const name = try std.fs.path.join(a, &.{ self.name, "exports" });
        const file = try std.fs.path.join(a, &.{ name, leaf });
        if (file.len >= std.posix.PATH_MAX) return error.NameTooLong;
        return .{ .name = name, .pi = try protectPi(a, cwd, file) };
    }

    pub fn sessions(self: Location, a: Allocator, cwd: Bytes) !Location {
        if (self.project) return error.InvalidAgentDir;
        // Unlike a printable encoding this is bounded for deep paths. Always verify header.cwd too.
        const bucket = try a.print("{x:0>16}", .{std.hash.Wyhash.hash(0, cwd)});
        const name = try std.fs.path.join(a, &.{ self.name, "sessions", bucket });
        if (name.len >= std.posix.PATH_MAX) return error.NameTooLong;
        return .{ .name = name, .pi = try protectPi(a, cwd, name) };
    }

    /// A long-lived cache must resolve Pi's exclusion on use, not just at process startup.
    pub fn openUserFile(self: Location, a: Allocator, cwd: Bytes, leaf: Bytes, create: bool) !?Directory {
        if (self.project) return error.InvalidAgentDir;
        const file = try std.fs.path.join(a, &.{ self.name, leaf });
        var live = self;
        live.pi = try protectPi(a, cwd, file);
        // An override need not be permanent. Don't publish into the default state either.
        const base = try resolve(a, cwd, "~/.pi/agent");
        const standard = try protectRoot(a, file, base);
        if (std.mem.eql(u8, leaf, "auth.json")) {
            try protectCredential(a, file, base);
            if (c.getenv("PI_CODING_AGENT_DIR")) |raw| if (raw[0] != 0) {
                try protectCredential(a, file, try resolve(a, cwd, std.mem.span(raw)));
            };
        }
        return live.openFor(if (create) .create else .load, if (standard) |*id| id else null);
    }

    /// Missing data never creates a directory. Only explicit stores pass create=true.
    pub fn open(self: Location, create: bool) !?Directory {
        return self.openFor(if (create) .create else .load, null);
    }
    fn openFor(self: Location, purpose: enum { create, load, compare }, standard: ?*const c.Stat) !?Directory {
        const launch = try path.lookup(c.AT.FDCWD, ".") orelse return error.ProjectChanged;
        var fd = try std.posix.openat(c.AT.FDCWD, if (self.project) "." else "/", os.search_dir, 0);
        defer _ = c.close(fd);
        var parts = std.mem.tokenizeScalar(u8, if (self.project) ".rho" else self.name, '/');
        while (parts.next()) |part| {
            const parent = try path.stat(fd);
            if (self.pi) |pi| if (path.sameFile(parent, pi)) return error.PiStateIsReadOnly;
            if (standard) |pi| if (path.sameFile(parent, pi.*)) return error.PiStateIsReadOnly;
            if (!self.project) {
                if (purpose != .compare and path.sameFile(parent, launch)) return error.AgentDirInProject;
                if (unsafeParent(parent)) return error.UnsafeStateDirectory;
            }
            const leaf = try std.posix.toPosixPath(part);
            const next = std.posix.openatZ(fd, &leaf, os.search_dir, 0) catch |err| blk: {
                if (err != error.FileNotFound) return err;
                if (purpose != .create) return null;
                if (self.project) {
                    _ = try os.requireWriteDirectory(fd);
                } else try os.requireOwnedVolume(fd);
                if (c.mkdirat(fd, &leaf, 0o700) != 0 and c.errno(-1) != .EXIST) return error.CreateDirectoryFailed;
                break :blk try std.posix.openatZ(fd, &leaf, os.search_dir, 0);
            };
            _ = c.close(fd);
            fd = next;
        }
        const final = try std.posix.openat(fd, ".", .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        errdefer _ = c.close(final);
        const root: path.Root = .{ .fd = final, .cwd = self.name };
        try root.verify();
        if (self.pi) |pi| if (path.sameFile(try path.stat(final), pi)) return error.PiStateIsReadOnly;
        if (standard) |pi| if (path.sameFile(try path.stat(final), pi.*)) return error.PiStateIsReadOnly;
        if (!self.project) {
            const info = try os.requireWriteDirectory(final);
            if (purpose != .compare and path.sameFile(info, launch)) return error.AgentDirInProject;
            if (info.mode & 0o077 != 0) return error.UnsafeStateDirectory;
        }
        return .{ .root = root, .private = !self.project };
    }
};

fn resolve(a: Allocator, cwd: Bytes, name: Bytes) !Bytes {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidAgentDir;
    const input = if (std.mem.cutPrefix(u8, name, "~/")) |tail| blk: {
        const home = std.mem.span(c.getenv("HOME") orelse return error.NoHome);
        if (!std.fs.path.isAbsolute(home) or !std.unicode.utf8ValidateSlice(home)) return error.InvalidAgentDir;
        break :blk try std.fs.path.join(a, &.{ home, tail });
    } else name;
    var full = try std.fs.path.resolveAlloc(a, &.{ cwd, input });
    if (std.mem.startsWith(u8, full, "/tmp/") or std.mem.startsWith(u8, full, "/var/")) full = try std.mem.concat(a, u8, &.{ "/private", full });
    if (full.len <= 1 or full.len >= std.posix.PATH_MAX) return error.InvalidAgentDir;
    return full;
}

fn under(a: Allocator, name: Bytes, directory: Bytes) !bool {
    const base = try unicode.normalize(a, directory, .path_key);
    const tail = std.mem.cutPrefix(u8, try unicode.normalize(a, name, .path_key), base) orelse return false;
    return tail.len == 0 or tail[0] == '/' or base.len == 1;
}

fn protectPi(a: Allocator, cwd: Bytes, name: Bytes) !?c.Stat {
    var parts = std.mem.tokenizeScalar(u8, name, '/');
    while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, ".pi")) return error.PiStateIsReadOnly;
    const raw = c.getenv("PI_CODING_AGENT_DIR") orelse return null;
    if (raw[0] == 0) return null;
    return protectRoot(a, name, try resolve(a, cwd, std.mem.span(raw)));
}

fn protectRoot(a: Allocator, name: Bytes, base: Bytes) !?c.Stat {
    if (try under(a, name, base) or try under(a, try canonical(a, name), try canonical(a, base))) return error.PiStateIsReadOnly;
    const z = try std.posix.toPosixPath(base);
    var info: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, &z, &info, 0) == 0) return info;
    if (c.errno(-1) != .NOENT) return error.PiStateIsReadOnly;
    return null;
}

/// Pi may link just its credential file outside its state directory, even to a future file.
fn protectCredential(a: Allocator, file: Bytes, pi: Bytes) !void {
    const alias = try std.fs.path.join(a, &.{ pi, "auth.json" });
    const z = try std.posix.toPosixPath(alias);
    const entry = try path.lookup(c.AT.FDCWD, &z) orelse return;
    if (try identity(alias, false)) |target| {
        if (try identity(file, false)) |ours| if (path.sameFile(ours, target)) return error.PiStateIsReadOnly;
        return;
    }
    if (!c.S.ISLNK(entry.mode)) return error.FileChanged;
    // Dangling: compare the missing tail, then the first real ancestor (including Data aliases).
    var dest = try canonical(a, alias);
    var ours = file;
    while (true) {
        const target = try identity(dest, false);
        const here = try identity(ours, false);
        if (target != null or here != null) {
            if (target != null and here != null and path.sameFile(target.?, here.?)) return error.PiStateIsReadOnly;
            return;
        }
        if (!std.mem.eql(u8, try unicode.normalize(a, std.fs.path.basename(ours), .path_key), try unicode.normalize(a, std.fs.path.basename(dest), .path_key))) return;
        dest = std.fs.path.dirname(dest) orelse return error.PiStateIsReadOnly;
        ours = std.fs.path.dirname(ours) orelse return error.PiStateIsReadOnly;
    }
}

/// Resolve the longest existing ancestor before creating anything. Missing suffixes
/// may denote the same future directory even when their parents use different aliases.
fn canonical(a: Allocator, dir: Bytes) !Bytes {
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
            if (try path.lookup(c.AT.FDCWD, &z)) |entry| {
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

fn overlaps(a: Allocator, cwd: Bytes, dir: Bytes) !bool {
    if (try under(a, dir, cwd) or try under(a, cwd, dir)) return true;
    const actual = try canonical(a, dir);
    return try under(a, actual, cwd) or try under(a, cwd, actual);
}

// An overridden, usable state directory is excluded by identity, never loaded as settings.
fn alternateState(a: Allocator, cwd: Bytes, user: ?Location, reserved: *Reserved) !?Directory {
    const value = c.getenv("RHO_CODING_AGENT_DIR") orelse return null;
    const name = resolve(a, cwd, std.mem.span(value)) catch |err| switch (err) {
        error.InvalidAgentDir, error.NoHome => return null,
        else => return err,
    };
    if (user) |active| if (std.mem.eql(u8, active.name, name)) return null;
    const absolute = canonical(a, name) catch |err| switch (err) {
        error.InvalidAgentDir, error.NameTooLong => name,
        else => return err,
    };
    // Even a missing or ineligible directory can be briefly replaced by a private restore.
    reserved.keys[1] = name;
    if (!std.mem.eql(u8, name, absolute) and absolute.len < std.posix.PATH_MAX) reserved.keys[2] = absolute;
    return privateDirectory(absolute);
}

fn privateDirectory(name: Bytes) !?Directory {
    const location = Location{ .name = name };
    return location.openFor(.compare, null) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.NameTooLong, error.BadPathName, error.SymLinkLoop, error.NotDir, error.FileNotFound, error.AgentDirInProject, error.UnsafeStateDirectory, error.SharedWriteDirectory, error.UnsupportedWriteVolume, error.DirectoryAclUnsupported => null,
        else => return err,
    };
}

fn identity(name: Bytes, alternate: bool) !?c.Stat {
    const z = try std.posix.toPosixPath(name);
    var current: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, &z, &current, 0) == 0) return current;
    return switch (c.errno(-1)) {
        .NOENT, .NOTDIR => null,
        .ACCES, .PERM, .NAMETOOLONG, .LOOP => if (alternate) null else error.StatFailed,
        else => error.StatFailed,
    };
}

pub const Reserved = struct {
    project: bool = false,
    held: [2]?Directory = .{ null, null },
    keys: [5]Bytes = @splat(""),
    agent: ?c.Stat = null,
    alternate: ?c.Stat = null,
    pi: ?c.Stat = null,
    decisions: std.ArrayList(c.Stat) = .empty,
    pub fn close(self: Reserved) void {
        for (self.held) |value| if (value) |dir| dir.close();
    }
    fn unchanged(before: ?c.Stat, after: ?c.Stat) bool {
        if (before == null or after == null) return before == null and after == null;
        return path.sameFile(before.?, after.?) and std.meta.eql(before.?.ctime(), after.?.ctime());
    }
    pub fn verify(self: *const Reserved, a: Allocator, cwd: Bytes, user: ?Location) !void {
        const latest = try resourceRoots(a, cwd, user, self.project);
        defer latest.close();
        for (self.keys, latest.keys) |old, new| if (!std.mem.eql(u8, old, new)) return error.ResourceRootsChanged;
        if (self.project != latest.project or !unchanged(self.agent, latest.agent) or !unchanged(self.alternate, latest.alternate) or !unchanged(self.pi, latest.pi)) return error.ResourceRootsChanged;
        if (self.decisions.items.len != latest.decisions.items.len) return error.ResourceRootsChanged;
        for (self.decisions.items, latest.decisions.items) |old, new| if (!unchanged(old, new)) return error.ResourceRootsChanged;
    }
    // realpath loses link retargets, missing names and temporary changes to a parent's
    // state eligibility. Observe versions only; these paths never authorize file reads.
    fn observe(self: *Reserved, a: Allocator, configured: Bytes) !void {
        var name = configured;
        for (0..32) |_| {
            if (name.len == 0 or name.len >= std.posix.PATH_MAX) return;
            var parts = std.mem.tokenizeScalar(u8, name, '/');
            while (parts.next()) |_| {
                const prefix = name[0..parts.index];
                const z = try std.posix.toPosixPath(prefix);
                var info: c.Stat = undefined;
                if (c.fstatat(c.AT.FDCWD, &z, &info, c.AT.SYMLINK_NOFOLLOW) != 0) switch (c.errno(-1)) {
                    .NOENT => {
                        // A missing entry can be created and removed even in a root-owned sticky parent.
                        const parent = std.fs.path.dirname(prefix) orelse return error.ResourceRootsChanged;
                        try self.decisions.append(a, try identity(parent, false) orelse return error.ResourceRootsChanged);
                        return;
                    },
                    .NOTDIR, .ACCES, .PERM, .NAMETOOLONG, .LOOP => return,
                    else => return error.StatFailed,
                };
                if (!c.S.ISLNK(info.mode)) {
                    if (info.uid == c.geteuid() or unsafeParent(info)) try self.decisions.append(a, info);
                    continue;
                }
                try self.decisions.append(a, info);
                var buf: [std.posix.PATH_MAX]u8 = undefined;
                const n = c.readlink(&z, &buf, buf.len);
                if (n <= 0 or n >= buf.len) return error.ResourceRootsChanged;
                const target = buf[0..@intCast(n)];
                const base = if (std.fs.path.isAbsolute(target)) "" else prefix[0 .. prefix.len - std.fs.path.basename(prefix).len];
                name = try std.mem.concat(a, u8, &.{ base, target, name[parts.index..] });
                break;
            } else return;
        }
    }
    pub fn hasOverrides(self: *const Reserved) bool {
        return self.keys[1].len != 0 or self.keys[3].len != 0;
    }
    pub fn excluded(self: *const Reserved, name: Bytes, info: c.Stat) !bool {
        if (self.contains(info)) return true;
        // Reserve both the configured name and the link destination even if absent.
        // Let the volume resolve case and Data aliases against the directory actually observed.
        for (self.keys, 0..) |private, i| {
            if (private.len == 0) continue;
            const alternate_key = i == 1 or i == 2;
            if (!std.mem.eql(u8, name, private)) {
                const current = try identity(private, alternate_key) orelse continue;
                if (!path.sameFile(info, current)) continue;
            }
            if (alternate_key and self.alternate == null) {
                // Test the observed path, including its parents, not just its leaf mode.
                const dir = try privateDirectory(name) orelse continue;
                defer dir.close();
                if (!path.sameFile(info, try path.stat(dir.root.fd))) return error.ResourceRootsChanged;
            }
            return true;
        }
        return false;
    }
    fn contains(self: *const Reserved, info: c.Stat) bool {
        for ([_]?c.Stat{ self.agent, self.alternate, self.pi }) |root| {
            if (root) |private| if (path.sameFile(info, private)) return true;
        }
        return false;
    }
};

/// Exclusions apply to user discovery as well as approved project roots.
pub fn resourceRoots(a: Allocator, cwd: Bytes, user: ?Location, approved: bool) !Reserved {
    var reserved = Reserved{};
    errdefer reserved.close();
    if (user) |location| {
        reserved.pi = try protectPi(a, cwd, location.name);
        if (!Reserved.unchanged(location.pi, reserved.pi)) return error.ResourceRootsChanged;
        reserved.keys[0] = location.name;
        reserved.held[0] = try location.open(false);
    }
    reserved.held[1] = try alternateState(a, cwd, user, &reserved);
    if (c.getenv("PI_CODING_AGENT_DIR")) |raw| if (raw[0] != 0) {
        const pi_dir = try resolve(a, cwd, std.mem.span(raw));
        reserved.keys[3] = pi_dir;
        const target = try canonical(a, pi_dir);
        if (!std.mem.eql(u8, pi_dir, target)) reserved.keys[4] = target;
    };
    if (reserved.held[0]) |dir| reserved.agent = try path.stat(dir.root.fd);
    if (reserved.held[1]) |dir| reserved.alternate = try path.stat(dir.root.fd);
    try reserved.observe(a, reserved.keys[1]);
    try reserved.observe(a, reserved.keys[3]);
    if (!approved) return reserved;
    path.checkModelWrite(cwd) catch return reserved;
    const pi = protectPi(a, cwd, cwd) catch |err| return if (err == error.PiStateIsReadOnly) reserved else err;
    if (user != null and !Reserved.unchanged(pi, reserved.pi)) return error.ResourceRootsChanged;
    reserved.pi = pi;
    // Data-volume firmlinks can give the same directory two unrelated absolute paths.
    var cur = try path.Root.launch(cwd);
    defer cur.close();
    while (true) {
        if (reserved.contains(try path.stat(cur.fd))) return reserved;
        const parent = std.fs.path.dirname(cur.cwd) orelse break;
        const fd = try std.posix.openat(cur.fd, "..", os.search_dir, 0);
        cur.close();
        cur = .{ .cwd = parent, .fd = fd };
    }
    reserved.project = true;
    return reserved;
}

fn stateNames() [4]?Bytes {
    return .{
        "~/.rho/agent",
        if (c.getenv("RHO_CODING_AGENT_DIR")) |p| std.mem.span(p) else null,
        "~/.pi/agent",
        if (c.getenv("PI_CODING_AGENT_DIR")) |p| std.mem.span(p) else null,
    };
}

/// Even a disabled or overridden user root can still contain credentials.
pub fn credentialFiles(a: Allocator, cwd: Bytes, user: ?Location) !path.CredentialFiles {
    var files: std.ArrayList(path.CredentialFiles.Name) = .empty;
    if (user) |active| try files.append(a, .{ .path = try a.printSentinel("{s}/auth.json", .{active.name}, 0) });
    for (stateNames(), 0..) |raw, i| {
        const dir = resolve(a, cwd, raw orelse continue) catch |err| switch (err) {
            error.InvalidAgentDir, error.NoHome => continue,
            else => return err,
        };
        if (user) |active| if (std.mem.eql(u8, active.name, dir)) continue;
        try files.append(a, .{ .path = try a.printSentinel("{s}/auth.json", .{dir}, 0), .overridden = i == 1 });
    }
    return .{ .names = files.items };
}

/// A fixed build output may have state directories as siblings. It must not be inside
/// one, or prevent a missing one from being created through another volume spelling.
pub fn checkBuildOutput(a: Allocator, root: path.Root, leaf: Bytes) !void {
    const file = try std.fs.path.join(a, &.{ root.cwd, leaf });
    try path.checkModelWrite(file);
    const names = stateNames();
    var protected: [names.len]?c.Stat = @splat(null);
    const here = try path.stat(root.fd);
    for (names, 0..) |raw, i| {
        const name = raw orelse continue;
        if (name.len == 0) continue;
        const dir = try resolve(a, root.cwd, name);
        const conflict = if (i < 2) error.AgentDirInProject else error.PiStateIsReadOnly;
        if (try under(a, file, dir) or try under(a, dir, file)) return conflict;
        const actual = try canonical(a, dir);
        if (try under(a, file, actual) or try under(a, actual, file)) return conflict;
        protected[i] = try identity(actual, false);
        var cursor = actual;
        while (std.fs.path.dirname(cursor)) |parent| {
            if (std.ascii.eqlIgnoreCase(std.fs.path.basename(cursor), leaf)) {
                if (try identity(parent, false)) |info| if (path.sameFile(here, info)) return conflict;
            }
            cursor = parent;
        }
    }
    var fd = try std.posix.openat(root.fd, ".", os.search_dir, 0);
    defer _ = c.close(fd);
    var current = here;
    while (true) {
        for (protected, 0..) |entry, i| if (entry) |state| {
            if (path.sameFile(current, state)) return if (i < 2) error.AgentDirInProject else error.PiStateIsReadOnly;
        };
        const up = try std.posix.openat(fd, "..", os.search_dir, 0);
        _ = c.close(fd);
        fd = up;
        const parent = try path.stat(fd);
        if (path.sameFile(current, parent)) break;
        current = parent;
    }
}

/// Even an ignored or overridden default store can become authoritative next run.
pub fn checkFileScope(a: Allocator, cwd: Bytes, user: ?Location) !void {
    try path.checkModelWrite(cwd);
    _ = try protectPi(a, cwd, cwd);
    if (user) |location| if (try overlaps(a, cwd, location.name)) return error.AgentDirInProject;
    if (c.getenv("RHO_CODING_AGENT_DIR")) |value| if (value[0] != 0) {
        if (try overlaps(a, cwd, try resolve(a, cwd, std.mem.span(value)))) return error.AgentDirInProject;
    };
    if (c.getenv("HOME")) |_| {
        for ([_]Bytes{ "~/.rho/agent", "~/.pi/agent" }) |name| {
            const dir = try resolve(a, cwd, name);
            if (try overlaps(a, cwd, dir)) return error.AgentDirInProject;
        }
    }
    if (c.getenv("PI_CODING_AGENT_DIR")) |value| if (value[0] != 0) {
        const dir = try resolve(a, cwd, std.mem.span(value));
        if (try overlaps(a, cwd, dir)) return error.PiStateIsReadOnly;
    };
}

pub const Directory = struct {
    root: path.Root,
    private: bool,

    pub fn close(self: Directory) void {
        self.root.close();
    }

    // Lock the directory inode, not the file that an atomic save will replace.
    pub fn lock(self: Directory) !void {
        return self.lockWith(&.{});
    }
    pub fn lockWith(self: Directory, cancel: *const os.Cancel) !void {
        for (0..100) |i| {
            try cancel.check();
            if (c.flock(self.root.fd, c.LOCK.EX | c.LOCK.NB) == 0) return self.root.verify();
            if (c.errno(-1) != .AGAIN) return error.StateLockFailed;
            if (i == 0 and @hasDecl(@import("root"), "storeContended")) @import("root").storeContended();
            var none: [0]c.pollfd = .{};
            _ = c.poll(&none, 0, 10);
        }
        try cancel.check();
        return error.StateBusy;
    }

    pub fn validate(self: Directory, info: c.Stat) !void {
        if (!c.S.ISREG(info.mode) or info.nlink != 1) return error.InvalidStateFile;
        if (self.private and (info.uid != c.geteuid() or info.mode & 0o077 != 0)) return error.UnsafeStateFile;
    }

    pub fn read(self: Directory, a: Allocator, name: [:0]const u8) !?Bytes {
        const info = try path.lookup(self.root.fd, name.ptr) orelse return null;
        return try self.readVersion(a, name, info);
    }

    pub fn sameVersion(info: c.Stat, actual: c.Stat) bool {
        return path.sameFile(info, actual) and info.size == actual.size and std.meta.eql(info.mtime(), actual.mtime()) and std.meta.eql(info.ctime(), actual.ctime());
    }

    pub fn readVersion(self: Directory, a: Allocator, name: [:0]const u8, info: c.Stat) !Bytes {
        try self.validate(info);
        if (info.size < 0 or info.size > limits.max.frame) return error.LimitExceeded;
        const fd = try std.posix.openatZ(self.root.fd, name.ptr, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
        defer _ = c.close(fd);
        const actual = try path.stat(fd);
        try self.validate(actual);
        if (self.private) try os.requireNoAcl(fd);
        if (!sameVersion(info, actual)) return error.FileChanged;
        const data = try a.alloc(u8, @intCast(actual.size));
        var pos: usize = 0;
        while (pos < data.len) {
            const n = try os.read(fd, data[pos..]);
            if (n == 0) return error.FileChanged;
            pos += n;
        }
        const end = try path.stat(fd);
        if (!sameVersion(info, end)) return error.FileChanged;
        return data;
    }
};
