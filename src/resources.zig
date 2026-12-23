//! A bounded Markdown snapshot. Neither names nor model output are ever resolved as paths.
// Pi coding-agent/src/core/{skills,prompt-templates,source-info,resource-loader}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const cli = @import("cli.zig");
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const instructions = @import("instructions.zig");
const templates = @import("templates.zig");
const frontmatter = @import("frontmatter.zig");
const limits = @import("limits.zig");
const Reserved = @import("store/directory.zig").Reserved;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const rules = @import("resource_rules.zig");
const packages = @import("packages.zig");
const unicode = @import("platform/unicode.zig");
const Kind = rules.Kind;
const Scope = enum { user, project, temporary };
const Source = struct { path: Bytes, source: enum { local } = .local, scope: Scope, origin: enum { @"top-level", package } = .@"top-level", baseDir: Bytes };
const skill_prefix = "skill:";
const themes = @import("tui/theme_file.zig");

fn eq(left: Bytes, right: Bytes) bool {
    return std.mem.eql(u8, left, right);
}

pub const Command = struct {
    name: Bytes,
    description: Bytes,
    source: Kind,
    sourceInfo: Source,
    file: c.Stat,
    document: frontmatter.Document,
    pub fn jsonStringify(self: Command, w: *std.json.Stringify) !void {
        try w.write(.{ .name = self.name, .description = self.description, .source = self.source, .sourceInfo = self.sourceInfo });
    }
};

pub const Catalog = struct {
    commands: []const Command = &.{},
    themes: []const themes.File = &.{},
    warnings: Bytes = "",
    skill_commands: bool = true,

    pub fn invocations(self: Catalog) []const Command {
        if (!self.skill_commands) for (self.commands, 0..) |cmd, i| {
            if (cmd.source == .skill) return self.commands[0..i];
        };
        return self.commands;
    }

    pub fn lookup(self: Catalog, text: Bytes) !?struct { command: *const Command, args: Bytes } {
        if (self.commands.len == 0 or text.len < 2 or text[0] != '/') return null;
        const invocation = text[1..];
        if (std.mem.startsWith(u8, invocation, skill_prefix)) {
            if (!self.skill_commands) return null;
            const space = std.mem.findScalar(u8, invocation, ' ') orelse invocation.len;
            for (self.commands) |*cmd| {
                if (cmd.source == .skill and eq(cmd.name, invocation[0..space])) return .{ .command = cmd, .args = invocation[space..] };
            }
            return null;
        }
        const call = try templates.split(invocation);
        for (self.commands) |*cmd| {
            if (cmd.source == .prompt and eq(cmd.name, call.name)) return .{ .command = cmd, .args = call.args };
        }
        return null;
    }

    pub fn expand(self: Catalog, a: Allocator, text: Bytes) !Bytes {
        const call = try self.lookup(text) orelse return text;
        const cmd = call.command;
        if (cmd.source == .prompt) return templates.expand(a, cmd.document.body, call.args);
        const args = try cli.trimPipe(call.args);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "<skill name=\"");
        try instructions.escape(a, &out, cmd.name[skill_prefix.len..]);
        try out.appendSlice(a, "\" location=\"");
        try instructions.escape(a, &out, cmd.sourceInfo.path);
        try out.appendSlice(a, "\">\nReferences are relative to ");
        try out.appendSlice(a, cmd.sourceInfo.baseDir);
        try out.appendSlice(a, ".\n\n");
        try out.appendSlice(a, try cli.trimPipe(cmd.document.body));
        try out.appendSlice(a, "\n</skill>");
        if (args.len != 0) {
            try out.appendSlice(a, "\n\n");
            try limits.append(a, &out, args, limits.max.frame);
        }
        return out.items;
    }

    pub fn appendSkills(self: Catalog, a: Allocator, system: *std.ArrayList(u8)) !void {
        var started = false;
        for (self.commands) |cmd| {
            if (cmd.source != .skill or cmd.document.manual) continue;
            if (!started) {
                try system.appendSlice(a, "\n\n<skills>\nThe following skills provide specialized instructions for specific tasks.\nUse the read tool with the exact absolute location to read the registered Markdown snapshot. This does not grant access to sibling files.\n\n<available_skills>");
                started = true;
            }
            try system.appendSlice(a, "\n  <skill>\n    <name>");
            try instructions.escape(a, system, cmd.name[skill_prefix.len..]);
            try system.appendSlice(a, "</name>\n    <description>");
            try instructions.escape(a, system, cmd.description);
            try system.appendSlice(a, "</description>\n    <location>");
            try instructions.escape(a, system, cmd.sourceInfo.path);
            try system.appendSlice(a, "</location>\n  </skill>");
            try limits.check(0, system.items.len, limits.max.frame);
        }
        if (started) try limits.append(a, system, "\n</available_skills>\n</skills>", limits.max.frame);
    }
};

fn validName(name: Bytes) bool {
    if (name.len == 0 or name.len > 256 or name[0] == '.' or std.mem.findAny(u8, name, "/\\") != null) return false;
    var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
    while (it.nextCodepoint()) |cp| if (cli.whitespace(cp) or cp < 32 or (cp >= 127 and cp <= 159)) return false;
    return true;
}
fn regularSkillName(name: Bytes) bool {
    if (name.len > 64 or name[0] == '-' or name[name.len - 1] == '-' or std.mem.find(u8, name, "--") != null) return false;
    for (name) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return true;
}

const Scan = struct {
    a: Allocator,
    scratch: Allocator,
    cwd: Bytes,
    reserved: *const Reserved,
    credential_files: tree.CredentialFiles,
    commands: std.ArrayList(Command) = .empty,
    theme_files: std.ArrayList(themes.File) = .empty,
    theme_bytes: usize = 0,
    theme_count: usize = 0,
    theme_visited: usize = 0,
    warnings: std.ArrayList(u8) = .empty,
    muted: bool = false,
    visited: usize = 0,
    bytes: usize = 0,
    base: Bytes = "",
    filters: []const Bytes = &.{},
    package_root: ?Bytes = null,
    package_filters: ?[]const Bytes = null,
    package_dirs: std.ArrayList(c.Stat) = .empty,
    package_visits: usize = 0,
    package_bytes: usize = 0,
    fold: bool = false,
    shared: bool = false,

    fn warn(self: *Scan, err: anyerror, path: Bytes) !void {
        // stderr can be an undrained pipe at startup. Do not print resource contents.
        if (self.muted) return;
        const quoted = try std.json.Stringify.valueAlloc(self.scratch, path, .{ .escape_unicode = true });
        const line = try self.scratch.print("rho: {s}: {s}\n", .{ @errorName(err), quoted });
        if (line.len <= 4096 - self.warnings.items.len) try self.warnings.appendSlice(self.a, line) else self.muted = true;
    }

    fn selected(self: *Scan, path: Bytes, directory: bool) !bool {
        if (self.package_root) |root| if (!directory) {
            const relative = try tree.relative(root, path);
            const key = try unicode.normalize(self.scratch, relative, if (self.fold) .path_key else .nfd);
            if (!packages.enabled(self.package_filters, key)) return false;
        };
        if (self.filters.len == 0) return true;
        const relative = try tree.relative(self.base, path);
        const key = try unicode.normalize(self.scratch, relative, if (self.fold) .path_key else .nfd);
        return rules.enabled(self.filters, key, directory);
    }

    fn readResource(self: *Scan, a: Allocator, dir: tree.Root, name: [:0]const u8, info: c.Stat, max: usize) !Bytes {
        if (self.package_root != null and info.size > limits.max.record - self.package_bytes) return error.PackageWorkLimit;
        return instructions.readMetered(a, dir.fd, name, info, max, if (self.package_root != null) &self.package_bytes else null);
    }

    fn addTheme(self: *Scan, dir: tree.Root, name: [:0]const u8, info: c.Stat) !void {
        if (@import("features").headless) unreachable;
        if (self.theme_count >= 128 or info.size < 0 or info.size > 64 * 1024) return error.ThemeLimitExceeded;
        const previous = .{ self.theme_count, self.theme_bytes };
        errdefer if (self.package_root != null) {
            self.theme_count, self.theme_bytes = previous;
        };
        self.theme_count += 1;
        try limits.check(self.theme_bytes, @intCast(info.size), 1024 * 1024);
        self.theme_bytes += @intCast(info.size);
        try self.credential_files.exclude(info);
        var temp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer temp.deinit();
        const tmp = temp.allocator();
        const raw = try self.readResource(tmp, dir, name, info, 64 * 1024);
        const file = try themes.parse(tmp, raw);
        for (self.theme_files.items) |existing| if (eq(existing.name, file.name)) return error.ResourceCollision;
        try self.theme_files.append(self.a, .{ .name = try self.a.dupe(u8, file.name), .accent = file.accent });
    }

    fn add(self: *Scan, kind: Kind, scope: Scope, dir: tree.Root, name: [:0]const u8, info: c.Stat) !void {
        const path = try std.fs.path.join(self.scratch, &.{ dir.cwd, name });
        if (!try self.selected(path, false)) return;
        if (!c.S.ISREG(info.mode)) return self.warn(error.UnsafeResource, path);
        if (kind == .theme) return self.addTheme(dir, name, info) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory, error.PackageWorkLimit => return err,
            else => return self.warn(err, path),
        };
        for (self.commands.items) |cmd| if (cmd.source == kind and tree.sameFile(cmd.file, info)) return;
        if (info.size < 0 or info.size > 1024 * 1024) return error.ResourceTooLarge;
        const n: usize = @intCast(info.size);
        try limits.check(self.bytes, n, limits.max.frame);
        self.bytes += n;
        const count = self.commands.items.len;
        defer if (self.package_root != null and self.commands.items.len == count) {
            self.bytes -= n;
        };
        var temp = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer temp.deinit();
        const tmp = temp.allocator();
        try self.credential_files.exclude(info);
        const raw = self.readResource(tmp, dir, name, info, 1024 * 1024) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory, error.PackageWorkLimit => return err,
            else => {
                // A fatal path is more useful than a full buffer of previous warnings.
                self.warnings.clearRetainingCapacity();
                self.muted = false;
                try self.warn(err, path);
                if (self.muted) {
                    self.muted = false;
                    try self.warn(err, name);
                }
                return if (kind == .skill) error.InvalidSkillFile else error.InvalidTemplateFile;
            },
        };
        const doc = frontmatter.parse(tmp, raw) catch |err| switch (err) {
            error.InvalidFrontmatter, error.UnsupportedFrontmatter => return self.warn(err, path),
            else => return err,
        };
        const declared = eq(name, "SKILL.md");
        const folder = std.fs.path.basename(dir.cwd);
        const short = if (kind == .prompt) name[0 .. name.len - 3] else if (doc.name != null and doc.name.?.len != 0) doc.name.? else folder;
        if (!validName(short) or (kind == .prompt and std.mem.startsWith(u8, short, skill_prefix))) return self.warn(error.InvalidResourceName, path);
        const description = if (kind == .prompt) try doc.hint(tmp) else doc.description orelse "";
        if (description.len > 4096 or std.mem.findScalar(u8, description, 0) != null) return self.warn(error.InvalidDescription, path);
        if (kind == .skill) {
            if ((try cli.trimPipe(description)).len == 0) {
                if (declared or scope == .temporary) try self.warn(error.MissingSkillDescription, path);
                return;
            }
            if (declared and !eq(short, folder)) try self.warn(error.SkillDirectoryNameMismatch, path);
            if (!regularSkillName(short)) try self.warn(error.NonstandardSkillName, path);
        }
        const command = if (kind == .prompt) short else try std.mem.concat(tmp, u8, &.{ skill_prefix, short });
        for (self.commands.items) |existing| if (eq(existing.name, command)) return self.warn(error.ResourceCollision, path);
        try limits.check(self.commands.items.len, 1, limits.max.events);
        const file = try self.a.dupe(u8, path);
        const content = try self.a.dupe(u8, doc.raw);
        const start = if (doc.body.len == 0) 0 else @intFromPtr(doc.body.ptr) - @intFromPtr(doc.raw.ptr);
        try self.commands.append(self.a, .{ .name = try self.a.dupe(u8, command), .description = try self.a.dupe(u8, description), .source = kind, .sourceInfo = .{ .path = file, .baseDir = std.fs.path.dirname(file).?, .scope = scope }, .file = info, .document = .{ .raw = content, .body = content[start..][0..doc.body.len], .manual = doc.manual } });
        if (self.package_root != null) self.commands.items[self.commands.items.len - 1].sourceInfo.origin = .package;
    }

    fn less(_: void, l: [:0]const u8, r: [:0]const u8) bool {
        return std.mem.lessThan(u8, l, r);
    }

    fn ignored(self: *Scan, kind: Kind, dir: tree.Root) !bool {
        if (kind == .skill) for ([_][:0]const u8{ ".gitignore", ".ignore", ".fdignore" }) |rule| {
            if (try tree.lookup(dir.fd, rule) != null) {
                try self.warn(error.UnsupportedResourceIgnore, dir.cwd);
                return true;
            }
        };
        return false;
    }

    fn scan(self: *Scan, kind: Kind, scope: Scope, dir: tree.Root, depth: usize) anyerror!void {
        if (depth > 24) return error.ResourceDepthExceeded;
        try dir.verify();
        if (!instructions.trustedDirectory(dir.fd, try tree.stat(dir.fd))) return error.UnsafeResourceDirectory;
        if (try self.ignored(kind, dir)) return;
        const copy = try std.posix.openat(dir.fd, ".", .{ .CLOEXEC = true, .NOFOLLOW = true, .DIRECTORY = true }, 0);
        const handle = c.fdopendir(copy) orelse {
            _ = c.close(copy);
            return error.DirectoryReadFailed;
        };
        var entries: std.ArrayList([:0]const u8) = .empty;
        {
            defer _ = c.closedir(handle);
            while (true) {
                if (os.signalStatus() != 0) return error.Aborted;
                c._errno().* = 0;
                const row = c.readdir(handle) orelse {
                    if (c._errno().* != 0) return error.DirectoryReadFailed;
                    break;
                };
                if (row.namlen == 0 or row.namlen >= row.name.len or row.name[row.namlen] != 0) return error.InvalidDirectoryEntry;
                const name = row.name[0..row.namlen];
                const visited = if (kind == .theme) &self.theme_visited else &self.visited;
                if (self.package_root != null) {
                    try limits.check(self.package_visits, 1, 32768);
                    self.package_visits += 1;
                }
                try limits.check(visited.*, 1, 8192);
                visited.* += 1;
                if (name[0] == '.' or eq(name, "node_modules")) continue;
                if (!std.unicode.utf8ValidateSlice(name)) continue;
                try entries.append(self.scratch, try self.scratch.dupeSentinel(u8, name, 0));
            }
        }
        std.mem.sortUnstable([:0]const u8, entries.items, {}, less);
        if (kind == .skill and (!self.shared or depth != 0)) for (entries.items) |name| {
            if (!eq(name, "SKILL.md")) continue;
            const marker = try tree.lookup(dir.fd, name.ptr) orelse return error.FileChanged;
            try self.add(kind, scope, dir, name, marker);
            if (c.S.ISREG(marker.mode)) return dir.verify();
        };
        for (entries.items) |name| {
            if (kind == .skill and eq(name, "SKILL.md")) continue;
            const info = try tree.lookup(dir.fd, name.ptr) orelse return error.FileChanged;
            if (kind == .skill and c.S.ISDIR(info.mode)) {
                try self.subdir(kind, scope, dir, name, info, depth + 1);
            } else if (kind == .theme) {
                if (std.mem.endsWith(u8, name, ".json")) try self.add(kind, scope, dir, name, info);
            } else if ((kind == .prompt or (if (self.shared) depth == 1 else depth == 0)) and std.mem.endsWith(u8, name, ".md")) try self.add(kind, scope, dir, name, info);
        }
        try dir.verify();
    }

    fn subdir(self: *Scan, kind: Kind, scope: Scope, dir: tree.Root, name: [:0]const u8, info: c.Stat, depth: usize) !void {
        const path = try std.fs.path.join(self.scratch, &.{ dir.cwd, name });
        if (!try self.selected(path, true) or (scope != .temporary and try self.reserved.excluded(path, info))) return;
        if (!c.S.ISDIR(info.mode)) return error.UnsafeResourceDirectory;
        if (path.len >= std.posix.PATH_MAX) return error.NameTooLong;
        const fd = try std.posix.openatZ(dir.fd, name.ptr, os.search_dir, 0);
        defer _ = c.close(fd);
        if (!tree.sameFile(try tree.stat(fd), info)) return error.FileChanged;
        try self.scan(kind, scope, .{ .cwd = path, .fd = fd }, depth);
    }

    fn extra(self: *Scan, kind: Kind, scope: Scope, root: tree.Root, relative: Bytes) anyerror!void {
        var dir = root;
        defer if (dir.fd != root.fd) dir.close();
        var it = std.mem.splitScalar(u8, relative, '/');
        while (it.next()) |part| {
            if (try self.ignored(kind, dir)) return;
            const name = try self.scratch.dupeSentinel(u8, part, 0);
            const info = try tree.lookup(dir.fd, name) orelse return;
            const path = try std.fs.path.join(self.scratch, &.{ dir.cwd, part });
            if (try self.reserved.excluded(path, info)) return;
            if (it.index == null) {
                if (c.S.ISDIR(info.mode)) return self.subdir(kind, scope, dir, name, info, 0);
                if (!std.mem.endsWith(u8, part, if (kind == .theme) ".json" else ".md")) return error.InvalidResourcePath;
                try self.add(kind, scope, dir, name, info);
                return dir.verify();
            }
            if (!try self.selected(path, true)) return;
            const next = try std.posix.openatZ(dir.fd, name, os.search_dir, 0);
            if (dir.fd != root.fd) dir.close();
            dir = .{ .cwd = path, .fd = next };
            const actual = try tree.stat(next);
            if (!tree.sameFile(info, actual) or !instructions.trustedDirectory(next, actual)) return error.UnsafeResourceDirectory;
            try dir.verify();
        }
    }

    fn layer(self: *Scan, dir: tree.Root, scope: Scope, kind: Kind, paths: []const Bytes) !void {
        const before = self.theme_files.items.len;
        errdefer self.theme_files.shrinkRetainingCapacity(before);
        if (scope == .project and try self.reserved.excluded(dir.cwd, try tree.stat(dir.fd))) return;
        const name: [:0]const u8 = switch (kind) {
            .skill => "skills",
            .prompt => "prompts",
            .theme => "themes",
        };
        const info = try tree.lookup(dir.fd, name);
        if (info == null and paths.len == 0) return;
        if (!instructions.trustedDirectory(dir.fd, try tree.stat(dir.fd))) return error.UnsafeResourceDirectory;
        try rules.validate(paths);
        self.base = dir.cwd;
        const sys = @import("system");
        self.fold = sys.fpathconf(dir.fd, sys._PC_CASE_SENSITIVE) != 1;
        var filters: std.ArrayList(Bytes) = .empty;
        for (paths) |entry| if (rules.pattern(entry)) {
            try filters.append(self.scratch, try unicode.normalize(self.scratch, entry, if (self.fold) .path_key else .nfd));
        };
        self.filters = filters.items;
        defer self.filters = &.{};
        if (info) |existing| try self.subdir(kind, scope, dir, name, existing, 0);
        if (!self.shared) for (paths) |entry| {
            if (rules.pattern(entry)) continue;
            try self.extra(kind, scope, dir, entry);
        };
        try dir.verify();
    }

    fn package(self: *Scan, root: tree.Root, scope: Scope, options: *const cli.Options, spec: packages.Spec) !void {
        const a = self.scratch;
        const before = self.commands.items.len;
        const themes_before = self.theme_files.items.len;
        const retained = .{ self.bytes, self.visited, self.theme_bytes, self.theme_count, self.theme_visited };
        errdefer {
            self.commands.shrinkRetainingCapacity(before);
            self.theme_files.shrinkRetainingCapacity(themes_before);
            self.bytes, self.visited, self.theme_bytes, self.theme_count, self.theme_visited = retained;
        }
        const path = if (spec.source.kind == .local) spec.source.identity else try a.print("packages/{s}", .{spec.source.cacheKey()});
        var dir = root;
        defer if (dir.fd != root.fd) dir.close();
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            try dir.verify();
            if (!instructions.trustedDirectory(dir.fd, try tree.stat(dir.fd))) return error.UnsafeResourceDirectory;
            const name = try a.dupeSentinel(u8, part, 0);
            const info = try tree.lookup(dir.fd, name) orelse return error.PackageNotInstalled;
            const full = try std.fs.path.join(a, &.{ dir.cwd, part });
            if (!c.S.ISDIR(info.mode) or try self.reserved.excluded(full, info)) return error.UnsafeResourceDirectory;
            const fd = try std.posix.openatZ(dir.fd, name, os.search_dir, 0);
            if (dir.fd != root.fd) dir.close();
            dir = .{ .cwd = full, .fd = fd };
            if (!tree.sameFile(info, try tree.stat(fd))) return error.FileChanged;
        }
        try dir.verify();
        const actual = try tree.stat(dir.fd);
        if (!instructions.trustedDirectory(dir.fd, actual)) return error.UnsafeResourceDirectory;
        for (self.package_dirs.items) |prior| if (tree.sameFile(actual, prior)) return;
        self.package_root = dir.cwd;
        defer {
            self.package_root = null;
            self.package_filters = null;
        }
        const manifest = if (try tree.lookup(dir.fd, "package.json")) |info| blk: {
            try self.credential_files.exclude(info);
            const data = try self.readResource(a, dir, "package.json", info, 64 * 1024);
            break :blk try packages.manifest(try @import("store/document.zig").object(a, data));
        } else null;
        const sys = @import("system");
        self.fold = sys.fpathconf(dir.fd, sys._PC_CASE_SENSITIVE) != 1;
        for ([_]Kind{ .skill, .prompt, .theme }, [_]Bytes{ "skills", "prompts", "themes" }) |kind, field| {
            if ((kind == .skill and options.no_skills) or (kind == .prompt and options.no_templates) or (kind == .theme and (!options.load_themes or options.no_themes))) continue;
            self.package_filters = try packages.entries(a, spec.filters, field);
            if (self.package_filters) |values| {
                if (values.len == 0) continue;
                const normalized = try a.alloc(Bytes, values.len);
                for (normalized, values) |*key, value| key.* = try unicode.normalize(a, value, if (self.fold) .path_key else .nfd);
                self.package_filters = normalized;
            }
            if (manifest) |doc| {
                const paths = try packages.entries(a, doc, field) orelse continue;
                for (paths) |entry| {
                    if (rules.pattern(entry)) return error.InvalidPackageManifest;
                    try self.extra(kind, scope, dir, entry);
                }
            } else try self.layer(dir, scope, kind, &.{});
        }
        try dir.verify();
        try self.package_dirs.append(a, actual);
    }

    const Package = struct { dir: tree.Root, scope: Scope, spec: packages.Spec, label: Bytes };
    fn packageLayer(self: *Scan, dir: tree.Root, scope: Scope, specs: []const Bytes, chosen: *std.ArrayList(Package)) !void {
        if (specs.len == 0) return;
        if (scope == .project and try self.reserved.excluded(dir.cwd, try tree.stat(dir.fd))) return;
        sources: for (specs, 0..) |raw, index| {
            const label = try self.scratch.print("{s} settings.json packages[{d}]", .{ @tagName(scope), index });
            const spec = packages.Spec.parse(try @import("protocol/wire.zig").parse(self.scratch, raw)) catch |err| {
                try self.warn(err, label);
                continue;
            };
            for (chosen.items) |prior| {
                if (spec.source.kind == .local and !eq(prior.dir.cwd, dir.cwd)) continue;
                if (eq(spec.source.identity, prior.spec.source.identity)) continue :sources;
            }
            try chosen.append(self.scratch, .{ .dir = dir, .scope = scope, .spec = spec, .label = label });
        }
    }

    fn defaults(self: *Scan, dir: tree.Root, scope: Scope, options: *const cli.Options, paths: rules.Layer) !void {
        try dir.verify();
        if (!options.no_templates) try self.layer(dir, scope, .prompt, paths.prompts);
        if (!options.no_skills) try self.layer(dir, scope, .skill, paths.skills);
        if (options.load_themes and !options.no_themes) self.layer(dir, scope, .theme, &.{}) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory, error.ResourceRootsChanged, error.FileChanged => return err,
            else => try self.warn(err, try std.fs.path.join(self.scratch, &.{ dir.cwd, "themes" })),
        };
    }

    fn ancestors(self: *Scan, bound: Bytes, paths: rules.Layer) !void {
        var chain: std.ArrayList(instructions.Directory) = .empty;
        defer for (chain.items) |item| item.root.close();
        try instructions.ancestors(self.scratch, &chain, self.cwd, bound);
        // An ordinary repo bounds shared skills, not AGENTS.md. A one-shot grant
        // with no repo marker covers the launch directory only for shared skills.
        var end = if (bound.len == 1) @min(chain.items.len, 1) else chain.items.len;
        for (chain.items, 0..) |item, i| {
            if (try tree.lookup(item.root.fd, ".git") != null) {
                end = i + 1;
                break;
            }
        }
        self.shared = true;
        defer self.shared = false;
        var it = std.mem.reverseIterator(chain.items[0..end]);
        while (it.next()) |item| {
            const root = item.root;
            const info = try tree.lookup(root.fd, ".agents") orelse continue;
            if (c.getenv("HOME")) |home| {
                var stat: c.Stat = undefined;
                if (c.fstatat(c.AT.FDCWD, home, &stat, 0) == 0 and tree.sameFile(stat, try tree.stat(root.fd))) continue;
            }
            if (!c.S.ISDIR(info.mode)) continue;
            const path = try std.fs.path.join(self.scratch, &.{ root.cwd, ".agents" });
            if (try self.reserved.excluded(path, info)) continue;
            const dir = tree.Root{ .cwd = path, .fd = try std.posix.openat(root.fd, ".agents", os.search_dir, 0) };
            defer dir.close();
            if (!tree.sameFile(info, try tree.stat(dir.fd))) return error.FileChanged;
            try dir.verify();
            try self.layer(dir, .project, .skill, paths.skills);
            try root.verify();
        }
    }

    fn explicit(self: *Scan, kind: Kind, raw: Bytes) !void {
        const before = self.theme_files.items.len;
        errdefer self.theme_files.shrinkRetainingCapacity(before);
        const a = self.scratch;
        const tail = std.mem.cutPrefix(u8, raw, "~/");
        const base = if (tail != null) std.mem.span(c.getenv("HOME") orelse return error.NoHome) else self.cwd;
        if (!std.fs.path.isAbsolute(base)) return error.NoHome;
        const path = instructions.localPath(a, base, if (tail) |s| std.mem.trimStart(u8, s, "/") else raw) catch |err| {
            if (err != error.InvalidContextFile) return err;
            if (kind == .theme) return error.InvalidResourcePath;
            try self.warn(error.InvalidResourcePath, raw);
            return if (kind == .skill) error.InvalidSkillFile else error.InvalidTemplateFile;
        };
        if (path.len <= 1 or path.len >= std.posix.PATH_MAX or !std.unicode.utf8ValidateSlice(path)) return error.InvalidResourcePath;
        const root = try std.posix.openat(c.AT.FDCWD, "/", os.search_dir, 0);
        defer _ = c.close(root);
        const parent = try tree.Parent.open(root, path[1..], false, null);
        defer parent.close();
        const dir = tree.Root{ .cwd = std.fs.path.dirname(path).?, .fd = parent.dir };
        try dir.verify();
        const name = try a.dupeSentinel(u8, parent.leaf, 0);
        const info = try tree.lookup(dir.fd, name) orelse return error.ResourceNotFound;
        if (kind == .theme and !c.S.ISREG(info.mode)) return error.InvalidResourcePath;
        if (c.S.ISDIR(info.mode)) return self.subdir(kind, .temporary, dir, name, info, 0);
        if (!c.S.ISREG(info.mode) or !std.mem.endsWith(u8, name, if (kind == .theme) ".json" else ".md")) return error.InvalidResourcePath;
        if (!instructions.trustedDirectory(dir.fd, try tree.stat(dir.fd))) return error.UnsafeResourceDirectory;
        try self.add(kind, .temporary, dir, name, info);
        try dir.verify();
    }
};

/// Explicit files win over default files; user commands cannot be replaced by project data.
pub fn load(out: *Catalog, a: Allocator, gpa: Allocator, cwd: Bytes, options: *const cli.Options, startup: *const @import("config.zig").Startup, bound: ?Bytes, reserved: *const Reserved) !void {
    const paths = startup.resources;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const tmp = pool.allocator();
    var scan = Scan{ .a = a, .scratch = tmp, .cwd = cwd, .reserved = reserved, .credential_files = startup.credential_files };
    errdefer out.warnings = scan.warnings.items;
    for (options.prompt_paths.items) |path| try scan.explicit(.prompt, path);
    for (options.skill_paths.items) |path| try scan.explicit(.skill, path);
    if (options.load_themes) for (options.theme_paths.items) |path| {
        scan.explicit(.theme, path) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory => return err,
            else => try scan.warn(err, path),
        };
    };
    if (!options.no_templates or !options.no_skills or (options.load_themes and !options.no_themes)) {
        if (@hasDecl(@import("root"), "resourceScanStarted")) @import("root").resourceScanStarted();
        if (startup.global.root()) |dir| try scan.defaults(dir, .user, options, paths.user);
        if (@hasDecl(@import("root"), "userResourcesLoaded")) @import("root").userResourcesLoaded();
        if (bound) |root| {
            defer if (@hasDecl(@import("root"), "projectResourcesLoaded")) @import("root").projectResourcesLoaded();
            if (reserved.hasOverrides()) try reserved.verify(tmp, cwd, startup.user);
            if (@hasDecl(@import("root"), "projectScanStarted")) @import("root").projectScanStarted();
            if (!options.no_skills) try scan.ancestors(root, paths.project);
            if (startup.local.root()) |dir| try scan.defaults(dir, .project, options, paths.project);
        }
        // Select identities project-first, but do not let unrelated packages shadow user commands.
        var chosen: std.ArrayList(Scan.Package) = .empty;
        if (bound != null) if (startup.local.root()) |dir| try scan.packageLayer(dir, .project, paths.project.packages, &chosen);
        if (startup.global.root()) |dir| try scan.packageLayer(dir, .user, paths.user.packages, &chosen);
        for ([_]Scope{ .user, .project }) |scope| for (chosen.items) |item| {
            if (item.scope != scope) continue;
            scan.package(item.dir, scope, options, item.spec) catch |err| switch (err) {
                error.Aborted, error.OutOfMemory, error.ResourceRootsChanged => return err,
                else => try scan.warn(err, item.label),
            };
        };
    }
    std.mem.sort(Command, scan.commands.items, {}, struct {
        fn before(_: void, l: Command, r: Command) bool {
            return l.source == .prompt and r.source == .skill;
        }
    }.before);
    out.* = .{ .commands = scan.commands.items, .themes = scan.theme_files.items, .warnings = scan.warnings.items, .skill_commands = options.skill_commands };
}

test "project package identities win and a missing checkout does not hide a local metadata-only package" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = tree.Root{ .fd = tmp.dir.handle, .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    try tmp.dir.createDirPath(t.io, "example/prompts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "example/package.json", .data = "{\"pi\":{\"changelogPath\":\"docs/news\"}}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "example/prompts/demo.md", .data = "present" });
    var scan = Scan{ .a = a, .scratch = a, .cwd = root.cwd, .reserved = &.{}, .credential_files = .{} };
    var chosen: std.ArrayList(Scan.Package) = .empty;
    try scan.packageLayer(root, .project, &.{"\"npm:missing@2\""}, &chosen);
    try scan.packageLayer(root, .user, &.{ "\"npm:missing@1\"", "\"./example\"" }, &chosen);
    try t.expectEqual(2, chosen.items.len);
    try t.expectEqual(Scope.project, chosen.items[0].scope);
    try tmp.dir.createDirPath(t.io, "broken/prompts");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "broken/package.json", .data = "{\"pi\":{\"prompts\":[\"prompts\",\"wrong.txt\"]}}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "broken/prompts/test.md", .data = "rollback" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "broken/wrong.txt", .data = "not a prompt" });
    try t.expectError(error.InvalidResourcePath, scan.package(root, .user, &.{}, try packages.Spec.parse(.{ .string = "broken" })));
    try t.expect(scan.bytes == 0 and scan.visited == 0 and scan.commands.items.len == 0);
    try t.expectEqual(0, scan.package_dirs.items.len);
    try t.expect(scan.package_bytes != 0 and scan.package_visits != 0);
    try scan.package(root, .user, &.{}, try packages.Spec.parse(.{ .string = "example" }));
    try t.expectEqual(1, scan.commands.items.len);
    const startup = @import("config.zig").Startup{
        .user = null,
        .global = .{ .dir = .{ .private = true, .root = root } },
        .resources = .{ .user = .{ .packages = &.{ "\"npm:missing@1\"", "\"./example\"" } } },
    };
    var catalog: Catalog = .{};
    try load(&catalog, a, t.allocator, root.cwd, &.{ .no_skills = true }, &startup, null, &.{});
    try t.expect(std.mem.find(u8, catalog.warnings, "packages[0]") != null);
    try t.expectEqualStrings("present", try catalog.expand(a, "/demo"));
}

test "only bytes actually read count towards package work even on a bad theme" {
    if (@import("features").headless) return;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "invalid.json", .data = "ab\x00c" });
    const dir: tree.Root = .{ .fd = tmp.dir.handle, .cwd = "." };
    var scan = Scan{ .a = t.allocator, .scratch = t.allocator, .cwd = ".", .package_root = ".", .reserved = &.{}, .credential_files = .{} };
    var info = (try tree.lookup(dir.fd, "invalid.json")).?;
    try t.expectError(error.InvalidContextFile, scan.addTheme(dir, "invalid.json", info));
    try t.expect(scan.package_bytes == 4 and scan.theme_bytes == 0 and scan.theme_count == 0);
    info.size = 65537;
    try t.expectError(error.ThemeLimitExceeded, scan.addTheme(dir, "invalid.json", info));
    try t.expectEqual(4, scan.package_bytes);
}
