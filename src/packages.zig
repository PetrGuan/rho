//! Data packages only. Pi core/{package-manager,pi-manifest}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("protocol/wire.zig");
const rules = @import("resource_rules.zig");
const instructions = @import("instructions.zig");
const limits = @import("limits.zig");
const tree = @import("platform/path.zig");
const os = @import("platform.zig");
const c = std.c;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Source = struct {
    raw: Bytes,
    kind: enum { local, git, npm },
    identity: Bytes,
    ref: ?Bytes = null,

    pub fn parse(raw: Bytes) !Source {
        if (raw.len == 0 or raw.len > 1024 or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidPackageSource;
        for (raw) |b| if (b < 32 or b == 127) return error.InvalidPackageSource;
        const git = std.mem.startsWith(u8, raw, "git:");
        if (!git and !std.mem.startsWith(u8, raw, "npm:")) {
            const path = std.mem.cutPrefix(u8, raw, "./") orelse raw;
            if (path.len == 0 or rules.pattern(path) or std.mem.findScalar(u8, path, ':') != null) return error.InvalidPackageSource;
            try rules.validate(&.{path});
            return .{ .kind = .local, .raw = raw, .identity = path };
        }
        const spec = raw[4..];
        if (spec.len == 0 or std.mem.findAny(u8, spec, " \t?#\\") != null) return error.InvalidPackageSource;
        const start = if (git) try repositoryStart(spec) else @as(usize, @intFromBool(spec[0] == '@'));
        const version = std.mem.findScalarPos(u8, spec, start, '@') orelse spec.len;
        const name = spec[0..version];
        if (!git and std.mem.countScalar(u8, name, '/') != start) return error.InvalidPackageSource;
        // Repeated or trailing Git separators are transport spelling, not local path traversal.
        const path = name[start..];
        if (path.len == 0 or std.mem.trim(u8, path, "/").len == 0) return error.InvalidPackageSource;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.findScalar(u8, part, ':') != null) return error.InvalidPackageSource;
            if (git) {
                if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPackageSource;
            } else if (part.len == 0 or part[0] == '-' or part[0] == '.') return error.InvalidPackageSource;
        }
        const ref = if (version == spec.len) null else spec[version + 1 ..];
        if (ref) |value| {
            if (value.len == 0 or value[0] == '-' or std.mem.findAny(u8, value, "@:") != null or (!git and std.mem.findScalar(u8, value, '/') != null)) return error.InvalidPackageSource;
        }
        return .{ .raw = raw, .kind = if (git) .git else .npm, .identity = raw[0 .. 4 + version], .ref = ref };
    }

    fn repositoryStart(spec: Bytes) !usize {
        // The SSH user separator belongs to the authority, not the revision.
        const ssh = std.mem.cutPrefix(u8, spec, "ssh://");
        const https = std.mem.cutPrefix(u8, spec, "https://");
        const rest = ssh orelse https orelse spec;
        const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        const scp = if (ssh == null and https == null) blk: {
            const prefix = rest[0..slash];
            const offset = if (std.mem.findScalar(u8, prefix, ']')) |end| end + 1 else 0;
            break :blk std.mem.findScalarPos(u8, prefix, offset, ':');
        } else null;
        const separator = scp orelse slash;
        var authority = rest[0..separator];
        if (std.mem.findScalar(u8, authority, '@')) |at| {
            if ((ssh == null and scp == null) or at == 0 or authority[0] == '-' or std.mem.findScalar(u8, authority[0..at], ':') != null) return error.InvalidPackageSource;
            authority = authority[at + 1 ..];
        }
        if (separator == rest.len or authority.len == 0) return error.InvalidPackageSource;
        const host_len = if (authority[0] == '[') blk: {
            const end = std.mem.findScalar(u8, authority, ']') orelse return error.InvalidPackageSource;
            _ = std.Io.net.Ip6Address.parse(authority[1..end], 0) catch return error.InvalidPackageSource;
            break :blk end + 1;
        } else blk: {
            const host = std.mem.sliceTo(authority, ':');
            if (host.len == 0 or host[0] == '-' or host[0] == '.') return error.InvalidPackageSource;
            for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.' and ch != '_') return error.InvalidPackageSource;
            break :blk host.len;
        };
        if (host_len < authority.len) {
            if (authority[host_len] != ':') return error.InvalidPackageSource;
            const port = std.fmt.parseInt(u16, authority[host_len + 1 ..], 10) catch return error.InvalidPackageSource;
            if (port == 0) return error.InvalidPackageSource;
        }
        const absolute = scp != null and separator + 1 < rest.len and rest[separator + 1] == '/';
        return spec.len - rest.len + separator + 1 + @as(usize, @intFromBool(absolute));
    }

    pub const Mode = enum { ensure, temporary, update };
    pub const Action = enum { local, cached, install, refresh };

    pub fn plan(self: Source, mode: Mode, cached: bool) Action {
        if (self.kind == .local) return .local;
        if (!cached) return .install;
        return switch (mode) {
            .ensure => .cached,
            .temporary => if (self.ref != null) .cached else .refresh,
            .update => .refresh,
        };
    }

    pub fn cacheKey(self: Source) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.raw, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }
};

pub const Spec = struct {
    source: Source,
    filters: Value,

    pub fn parse(v: Value) !Spec {
        if (v == .string) return .{ .source = try Source.parse(v.string), .filters = .null };
        const raw = try wire.str(v, "source") orelse return error.InvalidPackageSource;
        for (v.object.keys()) |key| _ = std.meta.stringToEnum(enum { source, skills, prompts, themes, extensions }, key) orelse return error.UnknownPackageField;
        return .{ .source = try Source.parse(raw), .filters = v };
    }

    /// Update a ref in place without replacing the owner's filter arrays.
    pub fn replace(a: Allocator, v: *Value, raw: Bytes) !void {
        const old = try parse(v.*);
        const next = try Source.parse(raw);
        if (!std.mem.eql(u8, old.source.identity, next.identity)) return error.PackageIdentityChanged;
        const value: Value = .{ .string = try a.dupe(u8, raw) };
        if (v.* == .string) v.* = value else try v.object.put(a, "source", value);
    }
};

pub fn manifest(doc: Value) !?Value {
    if (doc != .object) return error.InvalidPackageManifest;
    const pi = wire.field(doc, "pi") orelse return null;
    if (pi != .object) return error.InvalidPackageManifest;
    var listed = false;
    for ([_]Bytes{ "skills", "prompts", "themes", "extensions" }) |field| {
        const list = wire.field(pi, field) orelse continue;
        if (list != .array) return error.InvalidPackageManifest;
        listed = true;
    }
    return if (listed) pi else null;
}

pub fn preserveFilters(a: Allocator, old: Value, next: Value) !void {
    const previous = wire.field(old, "packages") orelse return;
    const updated = wire.field(next, "packages") orelse return;
    if (previous != .array or updated != .array) return error.InvalidPackageSource;
    for (updated.array.items) |*item| {
        if (item.* != .string) continue;
        const source = Source.parse(item.string) catch continue;
        for (previous.array.items) |prior| {
            if (prior != .object) continue;
            const spec = Spec.parse(prior) catch continue;
            if (!std.mem.eql(u8, spec.source.identity, source.identity)) continue;
            const copy = try wire.parse(a, try wire.encode(a, prior));
            item.* = copy;
            try Spec.replace(a, item, source.raw);
            break;
        }
    }
}

pub fn entries(a: Allocator, obj: Value, field: Bytes) !?[]const Bytes {
    const items = wire.field(obj, field) orelse return null;
    if (items != .array or items.array.items.len > 128) return error.InvalidPackageFilter;
    const result = try a.alloc(Bytes, items.array.items.len);
    for (items.array.items, result) |v, *path| {
        if (v != .string or v.string.len == 0 or v.string.len >= std.posix.PATH_MAX) return error.InvalidPackageFilter;
        for (v.string) |ch| if (ch < 32 or ch == 127) return error.InvalidPackageFilter;
        path.* = std.mem.cutPrefix(u8, v.string, "./") orelse v.string;
        if (path.len == 0) return error.InvalidPackageFilter;
    }
    try rules.validate(result);
    return result;
}

pub fn enabled(filters: ?[]const Bytes, path: Bytes) bool {
    const values = filters orelse return true;
    if (values.len == 0) return false;
    var includes = false;
    var included = false;
    var excluded = false;
    var force = false;
    for (values) |value| {
        const special = rules.pattern(value);
        const raw = if (special) value[1..] else value;
        const name = std.mem.cutSuffix(u8, raw, "/**") orelse std.mem.cutSuffix(u8, raw, "/*") orelse raw;
        if (!special) includes = true;
        const exact = std.mem.eql(u8, name, path);
        if (!exact and !(path.len > name.len and path[name.len] == '/' and std.mem.startsWith(u8, path, name))) continue;
        switch (value[0]) {
            '-' => if (exact) return false,
            '+' => if (exact) {
                force = true;
            },
            '!' => excluded = true,
            else => included = true,
        }
    }
    return force or ((!includes or included) and !excluded);
}

/// A host supplies an explicit data-only installer. Never invoke a package script at startup.
pub const Installer = struct {
    ctx: *anyopaque,
    populate: *const fn (*anyopaque, Source, std.Io.Dir) anyerror!void,
    pub const Outcome = enum { cached, stale, published };

    pub fn install(self: Installer, io: std.Io, parent: std.Io.Dir, source: Source) !void {
        _ = try self.resolve(io, parent, source, .update);
    }

    /// Only a temporary, floating source may fall back on an explicit transport outage.
    pub fn resolve(self: Installer, io: std.Io, parent: std.Io.Dir, source: Source, mode: Source.Mode) !Outcome {
        if (source.kind == .local) return error.LocalPackage;
        const meta = try os.requireWriteDirectory(parent.handle);
        if (meta.mode & 0o077 != 0) return error.UnsafeStateDirectory;
        try @import("store/directory.zig").Directory.lockFd(parent.handle, &.{});
        defer _ = c.flock(parent.handle, c.LOCK.UN);
        const key = try std.posix.toPosixPath(&source.cacheKey());
        const previous = try tree.lookup(parent.handle, &key);
        if (previous) |info| if (!c.S.ISDIR(info.mode) or info.uid != c.geteuid() or info.mode & 0o077 != 0) return error.UnsafePackageCache;
        const action = source.plan(mode, previous != null);
        if (action == .cached) {
            try checkCache(parent, &key, previous.?);
            return .cached;
        }
        var salt: [16]u8 = undefined;
        c.arc4random_buf(&salt, salt.len);
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, ".install-{s}", .{std.fmt.bytesToHex(salt, .lower)}, 0);
        if (c.mkdirat(parent.handle, name, 0o700) != 0) return error.PackageStageFailed;
        const fd = std.posix.openatZ(parent.handle, name, os.search_dir, 0) catch |err| {
            _ = c.unlinkat(parent.handle, name, c.AT.REMOVEDIR);
            return err;
        };
        defer _ = c.close(fd);
        const stage = try tree.stat(fd);
        self.populate(self.ctx, source, .{ .handle = fd }) catch |err| {
            try clean(io, parent, name, stage);
            if (err == error.PackageUnavailable and mode == .temporary and action == .refresh) {
                try checkCache(parent, &key, previous.?);
                return .stale;
            }
            return err;
        };
        checkData(fd) catch |err| {
            try clean(io, parent, name, stage);
            return err;
        };
        if (!tree.sameFile(stage, try tree.lookup(parent.handle, name) orelse return error.PackageStageChanged)) return error.PackageStageChanged;
        const now = try tree.lookup(parent.handle, &key);
        if ((now == null) != (previous == null) or (now != null and !tree.sameFile(previous.?, now.?))) {
            try clean(io, parent, name, stage);
            return error.PackageCacheChanged;
        }
        if (c.renameatx_np(parent.handle, name, parent.handle, &key, .{ .SWAP = previous != null, .EXCL = previous == null, .NOFOLLOW_ANY = true }) != 0) {
            try clean(io, parent, name, stage);
            return error.PackagePublishFailed;
        }
        if (previous) |old| clean(io, parent, name, old) catch return error.AppliedButCleanupFailed;
        return .published;
    }

    fn checkCache(parent: std.Io.Dir, key: [*:0]const u8, expected: c.Stat) !void {
        const fd = try std.posix.openatZ(parent.handle, key, os.search_dir, 0);
        defer _ = c.close(fd);
        if (!tree.sameFile(expected, try tree.stat(fd))) return error.PackageCacheChanged;
        try checkData(fd);
        if (!tree.sameFile(expected, try tree.lookup(parent.handle, key) orelse return error.PackageCacheChanged)) return error.PackageCacheChanged;
    }

    fn checkData(fd: c_int) !void {
        const dir = try os.requireWriteDirectory(fd);
        if (dir.mode & 0o077 != 0) return error.UnsafePackageCache;
        const info = try tree.lookup(fd, "package.json") orelse return;
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var bytes: usize = 0;
        const data = try instructions.readMetered(a, fd, "package.json", info, 64 * 1024, &bytes);
        const pi = try manifest(try @import("store/document.zig").object(a, data)) orelse return;
        for ([_]Bytes{ "skills", "prompts", "themes" }) |field| {
            const paths = try entries(a, pi, field) orelse continue;
            for (paths) |path| {
                if (rules.pattern(path)) return error.InvalidPackageManifest;
                try checkEntry(fd, path, std.mem.eql(u8, field, "themes"), &bytes);
            }
        }
    }

    fn checkEntry(root: c_int, path: Bytes, theme: bool, bytes: *usize) !void {
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var fd = root;
        defer if (fd != root) {
            _ = c.close(fd);
        };
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            const name = try a.dupeSentinel(u8, part, 0);
            const info = try tree.lookup(fd, name) orelse return error.MissingPackageResource;
            if (it.index == null and c.S.ISREG(info.mode)) {
                if (!std.mem.endsWith(u8, part, if (theme) ".json" else ".md")) return error.InvalidPackageManifest;
                if (info.size > limits.max.record - bytes.*) return error.PackageWorkLimit;
                _ = try instructions.readMetered(a, fd, name, info, if (theme) 64 * 1024 else 1024 * 1024, bytes);
                return;
            }
            if (!c.S.ISDIR(info.mode)) return error.InvalidPackageManifest;
            const flags: c.O = if (it.index == null) .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true } else os.search_dir;
            const next = try std.posix.openatZ(fd, name, flags, 0);
            if (fd != root) _ = c.close(fd);
            fd = next;
            if (!tree.sameFile(info, try tree.stat(fd)) or !instructions.trustedDirectory(fd, info)) return error.UnsafePackageCache;
        }
    }

    fn clean(io: std.Io, parent: std.Io.Dir, name: [:0]const u8, expected: c.Stat) !void {
        const found = try tree.lookup(parent.handle, name) orelse return;
        if (!tree.sameFile(expected, found)) return error.PackageStageChanged;
        try parent.deleteTree(io, name);
    }
};

test "local paths, npm scopes and SSH users stay distinct from revision separators" {
    const t = std.testing;
    const local = try Source.parse("./my kit@home");
    try t.expectEqualStrings("my kit@home", local.identity);
    try t.expectEqual(.local, local.plan(.temporary, false));
    for ([_]Bytes{
        "git:forge.example:team/repo.git",
        "git:forge.example:/srv/team/repo.git",
        "git:forge.example:/srv/project/.git",
        "git:forge.example:/srv/project/.git/",
        "git:git@host:org/repo",
        "git:ssh://git@host:2222/org/repo",
        "git:https://host/org/repo",
        "git:https://[2001:db8::1]:2222/team/repo.git",
        "npm:@org/pkg",
    }) |raw| {
        const floating = try Source.parse(raw);
        try t.expectEqualStrings(raw, floating.identity);
        const pinned = try t.allocator.print("{s}@v1", .{raw});
        defer t.allocator.free(pinned);
        const src = try Source.parse(pinned);
        try t.expectEqualStrings(raw, src.identity);
        try t.expectEqualStrings("v1", src.ref.?);
        try t.expectEqual(.cached, src.plan(.temporary, true));
        try t.expectEqual(.refresh, floating.plan(.temporary, true));
    }
    try t.expectEqualStrings("release/next", (try Source.parse("git:git@host:repo@release/next")).ref.?);
    for ([_]Bytes{ "npm:@org/", "npm:@/pkg", "npm:pkg@1@2", "git:host/org/../repo", "git:ssh://git@:22/repo", "git:https://user@host/org/repo", "git:host/repo@" }) |bad| try t.expectError(error.InvalidPackageSource, Source.parse(bad));
}

test "temporary outage can use a verified cache; missing, explicit and malformed updates fail" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try t.expectEqual(0, c.fchmod(tmp.dir.handle, 0o700));
    const Fake = struct {
        data: ?Bytes = null,
        resource: ?Bytes = null,
        calls: usize = 0,
        fn populate(ctx: *anyopaque, source: Source, stage: std.Io.Dir) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            try t.expectEqualStrings("npm:@org/pkg", source.raw);
            const data = self.data orelse return error.PackageUnavailable;
            try stage.writeFile(t.io, .{ .sub_path = "package.json", .data = data });
            if (self.resource) |text| try stage.writeFile(t.io, .{ .sub_path = "missing.md", .data = text });
        }
    };
    var fake: Fake = .{};
    const host = Installer{ .ctx = &fake, .populate = Fake.populate };
    const src = try Source.parse("npm:@org/pkg");
    try t.expectError(error.PackageUnavailable, host.resolve(t.io, tmp.dir, src, .temporary));
    fake.data = "{\"pi\":{\"prompts\":[]}}";
    try t.expectEqual(.published, try host.resolve(t.io, tmp.dir, src, .ensure));
    fake.data = null;
    try t.expectEqual(.cached, try host.resolve(t.io, tmp.dir, src, .ensure));
    try t.expectEqual(2, fake.calls);
    try t.expectEqual(.stale, try host.resolve(t.io, tmp.dir, src, .temporary));
    try t.expectError(error.PackageUnavailable, host.resolve(t.io, tmp.dir, src, .update));
    fake.data = "{\"pi\":{\"prompts\":[\"missing.md\"]}}";
    try t.expectError(error.MissingPackageResource, host.resolve(t.io, tmp.dir, src, .update));
    fake.resource = "\xff";
    try t.expectError(error.InvalidContextFile, host.resolve(t.io, tmp.dir, src, .update));
    try t.expectEqual(.cached, try host.resolve(t.io, tmp.dir, src, .ensure));
    fake.resource = "valid";
    try t.expectEqual(.published, try host.resolve(t.io, tmp.dir, src, .update));
}

test "metadata discovers defaults; source ref updates preserve explicit empties and forced filters" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expect(try manifest(try wire.parse(a, "{\"pi\":{\"changelogPath\":\"changes\"}}")) == null);
    try t.expect(try manifest(try wire.parse(a, "{\"pi\":{\"skills\":[]}}")) != null);
    const old = try wire.parse(a, "{\"packages\":[{\"source\":\"git:host/org/repo@v1\",\"skills\":[],\"prompts\":[\"!prompts/**\",\"+prompts/a.md\",\"-prompts/a.md\"]}]}");
    const next = try wire.parse(a, "{\"packages\":[\"git:host/org/repo@v2\"]}");
    try preserveFilters(a, old, next);
    const spec = try Spec.parse(next.object.get("packages").?.array.items[0]);
    try t.expectEqualStrings("git:host/org/repo@v2", spec.source.raw);
    try t.expect(!enabled(try entries(a, spec.filters, "skills"), "skills/a/SKILL.md"));
    try t.expect(!enabled(try entries(a, spec.filters, "prompts"), "prompts/a.md"));
    try t.expect(enabled(try entries(a, spec.filters, "themes"), "themes/a.json"));
}

test "failed first checkout is removed and failed refresh preserves the published directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try t.expectEqual(0, c.fchmod(tmp.dir.handle, 0o700));
    const Fake = struct {
        fail: bool = true,
        fn populate(ctx: *anyopaque, _: Source, stage: std.Io.Dir) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try stage.writeFile(t.io, .{ .sub_path = "package.json", .data = if (self.fail) "partial" else "{}" });
            if (self.fail) return error.InstallFailed;
        }
    };
    var fake: Fake = .{};
    const installer = Installer{ .ctx = &fake, .populate = Fake.populate };
    const src = try Source.parse("git:host/org/repo@v1");
    try t.expectError(error.InstallFailed, installer.install(t.io, tmp.dir, src));
    var it = tmp.dir.iterate();
    try t.expect(try it.next(t.io) == null);
    fake.fail = false;
    try installer.install(t.io, tmp.dir, src);
    fake.fail = true;
    try t.expectError(error.InstallFailed, installer.install(t.io, tmp.dir, src));
    const path = try t.allocator.print("{s}/package.json", .{src.cacheKey()});
    defer t.allocator.free(path);
    const kept = try tmp.dir.readFileAlloc(t.io, path, t.allocator, .limited(64));
    defer t.allocator.free(kept);
    try t.expectEqualStrings("{}", kept);
}
