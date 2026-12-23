//! Load named instruction files only after project trust. Do not run Git or follow a
//! .git pointer to read metadata outside the authorized ancestor chain.
// Pi coding-agent/src/core/{resource-loader.ts:214-309,system-prompt.ts:92-101}
// and footer-data-provider.ts:17-51. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const c = std.c;
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const limits = @import("limits.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const names = [_][:0]const u8{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" };
const budget = 1024 * 1024;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub const Directory = struct {
    root: tree.Root,
    markdown: bool,
    selected: ?File = null,
};

const File = struct {
    name: [:0]const u8,
    target: [:0]const u8,
    link: ?Bytes = null,
    fd: c_int,
    info: c.Stat,
    meter: ?*usize = null,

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
            if (self.meter) |used| used.* += n;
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

pub fn readMarkdown(a: Allocator, fd: c_int, name: [:0]const u8, info: c.Stat, max: usize) !Bytes {
    return readMetered(a, fd, name, info, max, null);
}
pub fn readMetered(a: Allocator, fd: c_int, name: [:0]const u8, info: c.Stat, max: usize, meter: ?*usize) !Bytes {
    const f = File{ .name = name, .target = name, .fd = fd, .info = info, .meter = meter };
    const text = try f.read(a, max);
    if (!tree.sameFile(info, try tree.lookup(fd, name.ptr) orelse return error.FileChanged)) return error.FileChanged;
    return text;
}

pub fn trustedDirectory(fd: c_int, info: c.Stat) bool {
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
    try list.append(a, .{ .root = root, .markdown = markdown });
    return true;
}

pub fn ancestors(a: Allocator, list: *std.ArrayList(Directory), cwd: Bytes, bound: Bytes) !void {
    var root = try tree.Root.launch(cwd);
    while (try addDirectory(a, list, root, bound.len > 1 or eq(root.cwd, cwd))) {
        if (eq(root.cwd, bound)) break;
        const parent = std.fs.path.dirname(root.cwd) orelse break;
        root = .{ .cwd = parent, .fd = try std.posix.openat(root.fd, "..", os.search_dir, 0) };
    }
}

fn readLink(fd: c_int, name: [:0]const u8, buf: []u8) !Bytes {
    const n = c.readlinkat(fd, name.ptr, buf.ptr, buf.len);
    if (n <= 0 or n >= buf.len) return error.InvalidContextFile;
    const text = buf[0..@intCast(n)];
    const leaf = std.fs.path.basename(text);
    if (!std.unicode.utf8ValidateSlice(text) or text[text.len - 1] == '/' or eq(leaf, ".") or eq(leaf, "..")) return error.InvalidContextFile;
    return text;
}

fn pinnedDirectory(scopes: []const Directory, name: Bytes) !Directory {
    for (scopes) |scope| if (eq(scope.root.cwd, name)) return scope;
    // A different case spelling is an alias only if the pinned parent resolves
    // that single non-link component to a directory we already hold.
    const parent = std.fs.path.dirname(name) orelse return error.InvalidContextFile;
    const leaf = try std.posix.toPosixPath(std.fs.path.basename(name));
    for (scopes) |scope| {
        if (!eq(scope.root.cwd, parent)) continue;
        const info = try tree.lookup(scope.root.fd, &leaf) orelse break;
        if (!c.S.ISDIR(info.mode)) break;
        for (scopes) |held| if (tree.sameFile(info, try tree.stat(held.root.fd))) return held;
        break;
    }
    return error.InvalidContextFile;
}

fn candidate(a: Allocator, scope: Directory, scopes: []const Directory, user_fd: ?c_int) !?File {
    for (names) |name| {
        const info = try tree.lookup(scope.root.fd, name) orelse continue;
        if (c.S.ISREG(info.mode)) return .{ .name = name, .target = name, .fd = scope.root.fd, .info = info };
        if (!c.S.ISLNK(info.mode)) continue;
        // Resolve exactly one link against pinned names. Never traverse an unverified intermediate.
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const raw = try readLink(scope.root.fd, name, &buf);
        const dest = try localPath(a, scope.root.cwd, raw);
        const directory = std.fs.path.dirname(dest) orelse return error.InvalidContextFile;
        const parent = try pinnedDirectory(scopes, directory);
        // A project link cannot select a different file in the private agent directory.
        if (parent.root.fd == user_fd and scope.root.fd != user_fd) return error.InvalidContextFile;
        const base = std.fs.path.basename(dest);
        if (base.len == 0 or base[0] == '.' or !std.ascii.endsWithIgnoreCase(base, ".md")) return error.InvalidContextFile;
        const target = try a.dupeSentinel(u8, base, 0);
        const found = try tree.lookup(parent.root.fd, target) orelse continue;
        if (c.S.ISLNK(found.mode)) return error.InvalidContextFile;
        if (!c.S.ISREG(found.mode)) continue;
        if (!parent.markdown) {
            for (names) |allowed| {
                const named = try tree.lookup(parent.root.fd, allowed) orelse continue;
                if (tree.sameFile(named, found)) break;
            } else return error.InvalidContextFile;
        }
        return .{ .name = name, .target = target, .link = try a.dupe(u8, raw), .fd = parent.root.fd, .info = found };
    }
    return null;
}

fn metadata(a: Allocator, fd: c_int, name: [:0]const u8) !?Bytes {
    const info = try tree.lookup(fd, name) orelse return null;
    const file = File{ .name = name, .target = name, .fd = fd, .info = info };
    return std.mem.trim(u8, try file.read(a, 4096), " \t\r\n");
}

pub fn localPath(a: Allocator, base: Bytes, raw: Bytes) !Bytes {
    // A lexical x/.. is not equivalent to the actual parent when x is a link.
    var parts = std.mem.tokenizeScalar(u8, raw, '/');
    var descending = false;
    while (parts.next()) |part| {
        if (eq(part, ".")) continue;
        if (eq(part, "..")) {
            if (descending) return error.InvalidContextFile;
        } else descending = true;
    }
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
        const gitdir = try localPath(a, scope.root.cwd, std.mem.trim(u8, raw, " \t"));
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
        if (!eq(common, try localPath(a, gitdir, back))) return null;
        return main;
    }
    return null;
}

fn render(a: Allocator, out: *std.ArrayList(u8), scope: Directory, source: File, left: *usize) !void {
    const path = try std.fs.path.join(a, &.{ scope.root.cwd, source.name });
    const body = try source.read(a, left.*);
    left.* -= @intCast(source.info.size);
    const current = try tree.lookup(source.fd, source.target.ptr) orelse return error.FileChanged;
    if (!tree.sameFile(source.info, current)) return error.FileChanged;
    if (source.link) |link| {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        if (!eq(link, try readLink(scope.root.fd, source.name, &buf))) return error.FileChanged;
    }
    try limits.append(a, out, "\n\n<project_instructions path=\"", limits.max.frame);
    try escape(a, out, path);
    try out.appendSlice(a, "\">\n");
    try limits.append(a, out, body, limits.max.frame);
    try limits.append(a, out, "\n</project_instructions>", limits.max.frame);
}

pub fn escape(a: Allocator, out: *std.ArrayList(u8), text: Bytes) !void {
    for (text) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        '\r' => try out.appendSlice(a, "&#13;"),
        '\n' => try out.appendSlice(a, "&#10;"),
        else => try out.append(a, ch),
    };
}

pub fn append(owned: Allocator, gpa: Allocator, system: *std.ArrayList(u8), cwd: Bytes, user: ?tree.Root, bound: ?Bytes, credentials: tree.CredentialFiles) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var list: std.ArrayList(Directory) = .empty;
    defer for (list.items) |scope| scope.root.close();
    if (user) |root| {
        const fd = try std.posix.openat(root.fd, ".", os.search_dir, 0);
        _ = try addDirectory(a, &list, .{ .fd = fd, .cwd = root.cwd }, true);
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
    for (list.items) |scope| if (scope.selected) |file| {
        try credentials.exclude(file.info);
        try render(a, &section, scope, file, &left);
    };
    try limits.append(a, &section, "\n</project_context>", limits.max.frame);
    for (list.items) |scope| {
        try scope.root.verify();
        if (!trustedDirectory(scope.root.fd, try tree.stat(scope.root.fd))) return error.InvalidContextFile;
    }
    try limits.append(owned, system, section.items, limits.max.frame);
}
