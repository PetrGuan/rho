//! Data packages only. Pi core/{package-manager,pi-manifest}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("protocol/wire.zig");
const rules = @import("resource_rules.zig");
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

    pub fn parse(raw: Bytes) !Source {
        if (raw.len == 0 or raw.len > 1024) return error.InvalidPackageSource;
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
        const version = std.mem.findScalarPos(u8, spec, 1, '@') orelse spec.len;
        if (version + 1 == spec.len or version == 1 and spec[0] == '@') return error.InvalidPackageSource;
        const name = spec[0..version];
        if (git and std.mem.findScalar(u8, name, '/') == null) return error.InvalidPackageSource;
        if (!git and (std.mem.countScalar(u8, name, '/') != @as(usize, @intFromBool(name[0] == '@')))) return error.InvalidPackageSource;
        return .{ .raw = raw, .kind = if (git) .git else .npm, .identity = raw[0 .. 4 + version] };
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

    pub fn install(self: Installer, io: std.Io, parent: std.Io.Dir, source: Source) !void {
        if (source.kind == .local) return error.LocalPackage;
        const meta = try os.requireWriteDirectory(parent.handle);
        if (meta.mode & 0o077 != 0) return error.UnsafeStateDirectory;
        try @import("store/directory.zig").Directory.lockFd(parent.handle, &.{});
        defer _ = c.flock(parent.handle, c.LOCK.UN);
        const key = try std.posix.toPosixPath(&source.cacheKey());
        const previous = try tree.lookup(parent.handle, &key);
        if (previous) |info| if (!c.S.ISDIR(info.mode) or info.uid != c.geteuid() or info.mode & 0o077 != 0) return error.UnsafePackageCache;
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
    }

    fn clean(io: std.Io, parent: std.Io.Dir, name: [:0]const u8, expected: c.Stat) !void {
        const found = try tree.lookup(parent.handle, name) orelse return;
        if (!tree.sameFile(expected, found)) return error.PackageStageChanged;
        try parent.deleteTree(io, name);
    }
};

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
