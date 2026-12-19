//! Load named instruction files only after project trust. Do not run Git or follow a
//! .git pointer to read metadata outside the authorized ancestor chain.
// Pi coding-agent/src/core/{resource-loader.ts:214-309,system-prompt.ts:92-101}
// and footer-data-provider.ts:17-51. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const c = std.c;
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const dirs = @import("store/directory.zig");
const limits = @import("limits.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const names = [_][:0]const u8{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" };
const budget = 1024 * 1024;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

const Directory = struct {
    root: tree.Root,
    info: c.Stat,
    markdown: bool,
    selected: ?File = null,
};

const File = struct {
    name: [:0]const u8,
    target: [:0]const u8,
    fd: c_int,
    info: c.Stat,

    fn read(self: File, a: Allocator, max: usize) !Bytes {
        const info = self.info;
        if (!c.S.ISREG(info.mode) or info.nlink != 1 or info.size < 0 or info.size > max or
            (info.uid != c.geteuid() and info.uid != 0) or info.mode & 0o022 != 0) return error.InvalidContextFile;
        const fd = try std.posix.openatZ(self.fd, self.target.ptr, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
        defer _ = c.close(fd);
        try self.verify(fd);
        try os.requireOwnedVolume(fd);
        try os.requireNoAcl(fd);
        const bytes = try a.alloc(u8, @intCast(info.size));
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = try os.read(fd, bytes[pos..]);
            if (n == 0) return error.FileChanged;
            pos += n;
        }
        try self.verify(fd);
        if (std.mem.findScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidContextFile;
        return std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    }
    fn verify(self: File, fd: c_int) !void {
        const now = try tree.stat(fd);
        if (!tree.sameFile(now, self.info) or !c.S.ISREG(now.mode) or now.nlink != 1 or now.size != self.info.size or
            !std.meta.eql(now.mtime(), self.info.mtime()) or !std.meta.eql(now.ctime(), self.info.ctime())) return error.FileChanged;
    }
};

fn trustedDirectory(fd: c_int, info: c.Stat) bool {
    if ((info.uid != c.geteuid() and info.uid != 0) or info.mode & 0o022 != 0) return false;
    os.requireOwnedVolume(fd) catch return false;
    os.requireNoAcl(fd) catch return false;
    return true;
}

fn addDirectory(a: Allocator, list: *std.ArrayList(Directory), root: tree.Root, markdown: bool) !bool {
    errdefer root.close();
    const info = try tree.stat(root.fd);
    // A shared scratch directory is not an authority over projects below it.
    if (!trustedDirectory(root.fd, info)) {
        root.close();
        return false;
    }
    try limits.check(list.items.len, 1, 128);
    try root.verify();
    try list.append(a, .{ .root = root, .info = info, .markdown = markdown });
    return true;
}

fn ancestors(a: Allocator, list: *std.ArrayList(Directory), cwd: Bytes, bound: Bytes) !void {
    var root = try tree.Root.launch(cwd);
    while (try addDirectory(a, list, root, bound.len > 1 or eq(root.cwd, cwd))) {
        if (eq(root.cwd, bound)) break;
        const parent = std.fs.path.dirname(root.cwd) orelse break;
        root = .{ .cwd = parent, .fd = try std.posix.openat(root.fd, "..", os.search_dir, 0) };
    }
}

fn directoryAt(path: Bytes, scopes: []const Directory) !?usize {
    const z = try std.posix.toPosixPath(path);
    const info = try tree.lookup(c.AT.FDCWD, &z) orelse return null;
    for (scopes, 0..) |scope, i| if (tree.sameFile(scope.info, info)) return i;
    return null;
}

fn candidate(a: Allocator, scope: Directory, scopes: []const Directory, user_fd: ?c_int) !?File {
    for (names) |name| {
        const info = try tree.lookup(scope.root.fd, name) orelse continue;
        if (c.S.ISREG(info.mode)) return .{ .name = name, .target = name, .fd = scope.root.fd, .info = info };
        if (!c.S.ISLNK(info.mode)) continue;
        // Resolve only for selection. The eventual read is relative to an already pinned
        // directory, with NOFOLLOW on the final name, never through the project link.
        const source = try std.posix.toPosixPath(try std.fs.path.join(a, &.{ scope.root.cwd, name }));
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const dest = std.mem.span(c.realpath(&source, &buf) orelse {
            if (c.errno(-1) == .NOENT) continue;
            return error.InvalidContextFile;
        });
        if (!std.unicode.utf8ValidateSlice(dest)) return error.InvalidContextFile;
        const index = try directoryAt(std.fs.path.dirname(dest) orelse return error.InvalidContextFile, scopes) orelse return error.InvalidContextFile;
        const parent = scopes[index];
        // A project link cannot select a different file in the private agent directory.
        if (parent.root.fd == user_fd and scope.root.fd != user_fd) return error.InvalidContextFile;
        const base = std.fs.path.basename(dest);
        for (names) |allowed| {
            if (eq(base, allowed)) break;
        } else if (!parent.markdown or base.len == 0 or base[0] == '.' or !std.ascii.endsWithIgnoreCase(base, ".md")) return error.InvalidContextFile;
        const target = try a.dupeSentinel(u8, base, 0);
        const found = try tree.lookup(parent.root.fd, target) orelse return error.FileChanged;
        if (!c.S.ISREG(found.mode)) continue;
        return .{ .name = name, .target = target, .fd = parent.root.fd, .info = found };
    }
    return null;
}

fn metadata(a: Allocator, fd: c_int, name: [:0]const u8) !?Bytes {
    const info = try tree.lookup(fd, name) orelse return null;
    const file = File{ .name = name, .target = name, .fd = fd, .info = info };
    return std.mem.trim(u8, try file.read(a, 4096), " \t\r\n");
}

fn gitPath(a: Allocator, base: Bytes, raw: Bytes) !Bytes {
    const full = try std.fs.path.resolveAlloc(a, &.{ base, raw });
    if (std.mem.startsWith(u8, full, "/tmp/") or std.mem.startsWith(u8, full, "/var/")) return std.mem.concat(a, u8, &.{ "/private", full });
    return full;
}

/// Only a nested worktree's own selected filename shadows the main checkout.
/// The two logical parents must not be confused with a shared real file target.
fn shadow(a: Allocator, chain: []const Directory) !?usize {
    for (chain, 0..) |scope, i| {
        const info = try tree.lookup(scope.root.fd, ".git") orelse continue;
        const own = scope.selected orelse return null;
        if (!c.S.ISREG(info.mode)) return null;
        const pointer = (try metadata(a, scope.root.fd, ".git")) orelse return null;
        const raw = std.mem.cutPrefix(u8, pointer, "gitdir: ") orelse return null;
        const gitdir = try gitPath(a, scope.root.cwd, std.mem.trim(u8, raw, " \t"));
        const containers = std.fs.path.dirname(gitdir) orelse return null;
        const common = std.fs.path.dirname(containers) orelse return null;
        if (!eq(std.fs.path.basename(containers), "worktrees") or !eq(std.fs.path.basename(common), ".git")) return null;
        const base = std.fs.path.dirname(common) orelse return null;
        // Never stat an arbitrary gitdir or commondir supplied by a checkout.
        const main = for (chain[i + 1 ..], i + 1..) |ancestor, n| {
            if (eq(ancestor.root.cwd, base)) break n;
        } else return null;
        if (!eq((chain[main].selected orelse return null).name, own.name)) return null;
        const repo = chain[main].root.fd;
        const expected = try tree.lookup(repo, ".git") orelse return null;
        if (!c.S.ISDIR(expected.mode)) return null;
        const head = try tree.Parent.open(repo, try std.fs.path.join(a, &.{ ".git/worktrees", std.fs.path.basename(gitdir), "HEAD" }), false, null);
        defer head.close();
        if (!c.S.ISREG((try tree.lookup(head.dir, "HEAD") orelse return null).mode)) return null;
        const back = try metadata(a, head.dir, "commondir") orelse return null;
        if (!eq(common, try gitPath(a, gitdir, back))) return null;
        return main;
    }
    return null;
}

fn render(a: Allocator, out: *std.ArrayList(u8), scope: Directory, source: File, left: *usize) !void {
    const path = try std.fs.path.join(a, &.{ scope.root.cwd, source.name });
    const body = try source.read(a, left.*);
    left.* -= @intCast(source.info.size);
    var selected: c.Stat = undefined;
    if (c.fstatat(scope.root.fd, source.name.ptr, &selected, 0) != 0 or !tree.sameFile(source.info, selected)) return error.FileChanged;
    try limits.append(a, out, "\n\n<project_instructions path=\"", limits.max.frame);
    for (path) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\r' => try out.appendSlice(a, "&#13;"),
        '\n' => try out.appendSlice(a, "&#10;"),
        else => try out.append(a, ch),
    };
    try out.appendSlice(a, "\">\n");
    try limits.append(a, out, body, limits.max.frame);
    try limits.append(a, out, "\n</project_instructions>", limits.max.frame);
}

pub fn append(owned: Allocator, gpa: Allocator, system: *std.ArrayList(u8), cwd: Bytes, user: ?dirs.Location, bound: ?Bytes) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var list: std.ArrayList(Directory) = .empty;
    defer for (list.items) |scope| scope.root.close();
    if (user) |location| {
        const name = try std.posix.toPosixPath(location.name);
        if (try tree.lookup(c.AT.FDCWD, &name) != null) if (try location.open(false)) |dir| {
            _ = try addDirectory(a, &list, dir.root, true);
        };
    }
    const global = list.items.len;
    if (bound) |root| try ancestors(a, &list, cwd, root);
    const chain = list.items[global..];
    const user_fd = if (global != 0) list.items[0].root.fd else null;
    for (list.items) |*scope| scope.selected = try candidate(a, scope.*, list.items, user_fd);
    if (shadow(a, chain) catch |err| switch (err) {
        error.OutOfMemory, error.Aborted => return err,
        else => null,
    }) |main| chain[main].selected = null;
    // Global wins, then the nearest alias. Reverse only the remaining project entries.
    var seen: std.ArrayList(c.Stat) = .empty;
    for (list.items) |*scope| if (scope.selected) |file| {
        for (seen.items) |prior| {
            if (tree.sameFile(prior, file.info)) {
                scope.selected = null;
                break;
            }
        } else try seen.append(a, file.info);
    };
    if (seen.items.len == 0) return;
    std.mem.reverse(Directory, chain);
    var section: std.ArrayList(u8) = .empty;
    try section.appendSlice(a, "\n\n<project_context>\nProject-specific instructions and guidelines:");
    var left: usize = budget;
    for (list.items) |scope| if (scope.selected) |file| try render(a, &section, scope, file, &left);
    try limits.append(a, &section, "\n</project_context>", limits.max.frame);
    for (list.items) |scope| try scope.root.verify();
    try limits.append(owned, system, section.items, limits.max.frame);
}
