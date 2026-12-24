//! The command shown during paste review must follow the same dispatch rules as Enter.
const std = @import("std");
const Catalog = @import("../resources.zig").Catalog;
const Bytes = []const u8;

pub const Builtin = enum { help, new, quit, exit, bug, share, @"export", reload, model, session, sessions, settings, theme, compact, tree, @"tree-all", @"tree-summary" };

/// Built-ins use trimmed text. Tree IDs and summary instructions require a literal space.
pub fn builtin(command: Bytes) !?Builtin {
    if (!std.mem.startsWith(u8, command, "/")) return null;
    const name = (try @import("../templates.zig").split(command[1..])).name;
    const action = std.meta.stringToEnum(Builtin, name) orelse return null;
    if (name.len + 1 == command.len or acceptsArguments(action, command[name.len + 1])) return action;
    return null;
}

pub fn acceptsArguments(action: Builtin, separator: u8) bool {
    return switch (action) {
        .bug, .share, .@"export", .theme, .sessions, .model, .settings => true,
        .compact, .tree, .@"tree-summary" => separator == ' ',
        else => false,
    };
}

/// Call only after recognizing /model. Consume one delimiter, not whitespace in an opaque ID.
pub fn modelId(text: Bytes) Bytes {
    const tail = text[std.mem.findScalar(u8, text, '/').? + "/model".len ..];
    if (tail.len == 0) return "";
    var it = std.unicode.Utf8View.initUnchecked(tail).iterator();
    _ = it.nextCodepoint();
    return tail[it.i..];
}

test "built-in command separators and exact names take precedence over resource expansion" {
    const t = std.testing;
    try t.expectEqual(Builtin.@"export", (try builtin("/export　report")).?);
    try t.expectEqual(Builtin.bug, (try builtin("/bug\targ")).?);
    try t.expectEqual(Builtin.tree, (try builtin("/tree  opaque id")).?);
    try t.expectEqual(Builtin.@"tree-summary", (try builtin("/tree-summary id")).?);
    try t.expectEqualStrings(" team/chat ", modelId("  /model  team/chat "));
    try t.expectEqualStrings("team/chat ", modelId("/model　team/chat "));
    for ([_]Bytes{ "/new extra", "/tree\tid", "/compact\nfocus", "/share-other", "/help!", "/" }) |text| try t.expect(try builtin(text) == null);
}

pub fn offline(action: ?Builtin) bool {
    return switch (action orelse return false) {
        .quit, .exit, .bug, .share, .reload, .@"export" => true,
        else => false,
    };
}

pub const Setting = enum {
    @"steer one",
    @"steer all",
    @"follow-up one",
    @"follow-up all",
    @"retry on",
    @"retry off",
    @"compaction on",
    @"compaction off",

    const Session = @import("../session.zig").Session;

    pub fn selected(self: Setting, s: *const Session) bool {
        return switch (self) {
            .@"steer one" => s.steering.mode == .one,
            .@"steer all" => s.steering.mode == .all,
            .@"follow-up one" => s.follow_up.mode == .one,
            .@"follow-up all" => s.follow_up.mode == .all,
            .@"retry on" => s.retry_policy.enabled,
            .@"retry off" => !s.retry_policy.enabled,
            .@"compaction on" => s.compaction.enabled,
            .@"compaction off" => !s.compaction.enabled,
        };
    }

    pub fn apply(self: Setting, s: *Session) !void {
        if (s.busy() or s.pendingCount() != 0) return error.Busy;
        switch (self) {
            .@"steer one", .@"steer all" => s.setQueueMode(.steer, self == .@"steer all"),
            .@"follow-up one", .@"follow-up all" => s.setQueueMode(.follow_up, self == .@"follow-up all"),
            .@"retry on", .@"retry off" => s.retry_policy.enabled = self == .@"retry on",
            .@"compaction on", .@"compaction off" => {
                if (self == .@"compaction on") try s.compaction.validate();
                if (s.warming) |w| w.plan = null;
                s.compaction.enabled = self == .@"compaction on";
            },
        }
    }
};

test "settings reject invalid compaction before changing the running selection" {
    const t = std.testing;
    var s = @import("../session.zig").Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined };
    defer s.deinit();
    s.compaction.contextWindow = 1;
    try t.expectError(error.InvalidCompactionSettings, Setting.@"compaction on".apply(&s));
    try t.expect(Setting.@"compaction off".selected(&s));
    try Setting.@"steer all".apply(&s);
    try t.expect(Setting.@"steer all".selected(&s) and Setting.@"follow-up one".selected(&s));
}

pub const Intent = enum {
    builtin_command,
    summary,
    template,
    skill,
    leading,
    raw,
    unavailable,

    pub fn resolve(action: ?Builtin, catalog: ?Catalog, text: Bytes) !Intent {
        if (catalog == null and !offline(action)) return .unavailable;
        if (action) |cmd| return switch (cmd) {
            .compact, .@"tree-summary" => .summary,
            else => .builtin_command,
        };
        if (try catalog.?.lookup(text)) |call| return if (call.command.source == .skill) .skill else .template;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        return if (@import("../cli.zig").whitespace(it.nextCodepoint() orelse return .raw)) .leading else .raw;
    }
    pub fn notice(self: Intent) Bytes {
        return switch (self) {
            .builtin_command => "built-in command",
            .summary => "summary may send history to the model",
            .template => "send expanded template to the model",
            .skill => "send expanded skill to the model",
            .leading => "leading whitespace: send original text, not a template or skill, to the model",
            .raw => "send original text to the model",
            .unavailable => "resources unavailable",
        };
    }
};
