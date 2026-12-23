//! Layer-relative resource paths and deterministic exclusions. No package or shell interpretation.
// Pi core/package-manager.ts:815-840 and suite/regressions/2753 (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Kind = enum { prompt, skill, theme };
pub const Layer = struct {
    prompts: []const Bytes = &.{},
    skills: []const Bytes = &.{},
    packages: []const Bytes = &.{},

    pub fn from(a: Allocator, data: std.json.Value) !Layer {
        var layer: Layer = .{ .prompts = try read(a, data, "prompts"), .skills = try read(a, data, "skills") };
        if (wire.field(data, "packages")) |items| {
            if (items != .array or items.array.items.len > 64) return error.InvalidSetting;
            const specs = try a.alloc(Bytes, items.array.items.len);
            for (specs, items.array.items) |*spec, item| spec.* = try wire.encode(a, item);
            layer.packages = specs;
        }
        return layer;
    }
    pub fn check(self: Layer) !void {
        try validate(self.prompts);
        try validate(self.skills);
    }
    pub fn own(self: Layer, a: Allocator) !Layer {
        var result: Layer = .{};
        inline for (.{ "prompts", "skills", "packages" }) |key| {
            const input = @field(self, key);
            const copy = try a.alloc(Bytes, input.len);
            for (input, copy) |item, *dest| dest.* = try a.dupe(u8, item);
            @field(result, key) = copy;
        }
        return result;
    }
};
pub const Settings = struct { user: Layer = .{}, project: Layer = .{} };

fn read(a: Allocator, data: std.json.Value, key: Bytes) ![]const Bytes {
    var values = wire.field(data, key) orelse return &.{};
    if (std.mem.eql(u8, key, "skills") and values == .object) values = wire.field(values, "customDirectories") orelse return &.{};
    if (values != .array or values.array.items.len > limits.max.events) return error.InvalidSetting;
    const paths = try a.alloc(Bytes, values.array.items.len);
    for (values.array.items, paths) |value, *dest| {
        if (value != .string or value.string.len == 0 or value.string.len >= std.posix.PATH_MAX) return error.InvalidSetting;
        for (value.string) |ch| if (ch < 32 or ch == 127) return error.InvalidSetting;
        dest.* = value.string;
    }
    return paths;
}

pub fn pattern(value: Bytes) bool {
    return value[0] == '!' or value[0] == '-' or value[0] == '+';
}

/// Exact paths, directories and trailing /* or /**. Reject other patterns rather than
/// silently publishing files the user meant to exclude.
pub fn validate(paths: []const Bytes) !void {
    for (paths) |entry| {
        var name = if (pattern(entry)) entry[1..] else entry;
        if (pattern(entry)) name = std.mem.cutSuffix(u8, name, "/**") orelse std.mem.cutSuffix(u8, name, "/*") orelse name;
        if (name.len == 0 or name[0] == '~' or std.mem.findAny(u8, name, "*?[]\\") != null) return error.InvalidResourcePath;
        const first = std.mem.sliceTo(name, '/');
        if (!pattern(entry) and (std.ascii.eqlIgnoreCase(first, "agent") or std.ascii.eqlIgnoreCase(first, "sessions"))) return error.InvalidResourcePath;
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| if (part.len == 0 or part[0] == '.' or part.len > std.posix.NAME_MAX or std.ascii.eqlIgnoreCase(part, "node_modules")) return error.InvalidResourcePath;
    }
}

pub fn enabled(paths: []const Bytes, path: Bytes, directory: bool) bool {
    var excluded = false;
    var included = false;
    for (paths) |entry| {
        if (!pattern(entry)) continue;
        const name = std.mem.cutSuffix(u8, entry[1..], "/**") orelse std.mem.cutSuffix(u8, entry[1..], "/*") orelse entry[1..];
        if (path.len < name.len) {
            if (directory and entry[0] == '+' and name[path.len] == '/' and std.mem.startsWith(u8, name, path)) included = true;
            continue;
        }
        if (path.len != name.len and path[name.len] != '/') continue;
        if (!std.mem.eql(u8, name, path[0..name.len])) continue;
        switch (entry[0]) {
            '-' => return false,
            '+' => included = true,
            '!' => excluded = true,
            else => unreachable,
        }
    }
    return !excluded or included;
}

test "resource exclusions stay in their layer, forced exclusion wins regardless of order" {
    const t = std.testing;
    const rules = &[_]Bytes{ "!skills/**", "+skills/read", "-skills/read/private" };
    try validate(rules);
    try t.expect(enabled(rules, "skills", true));
    try t.expect(!enabled(rules, "skills/reader", true));
    try t.expect(enabled(rules, "skills/read/SKILL.md", false));
    try t.expect(!enabled(rules, "skills/read/private/SKILL.md", false));
    try t.expect(!enabled(rules, "skills/reader/SKILL.md", false));
    try t.expect(enabled(&.{"-prompts/test.md"}, "prompts/Test.md", false));
    for ([_]Bytes{ "!../other", "~/outside", "x/../y", "-prompts/a*.md", ".hidden", "/outside" }) |v| try t.expectError(error.InvalidResourcePath, validate(&.{v}));
}
