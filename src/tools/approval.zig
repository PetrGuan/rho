//! An approval belongs to one checked operation, not a tool name or a session.
const std = @import("std");
const Bytes = []const u8;
pub const max_bytes = 16 * 1024;

pub const Question = struct {
    operation: Bytes,
    shell: bool,
    allow: bool = false,
};

pub const Host = struct {
    ctx: *anyopaque,
    ask: *const fn (*anyopaque, *Question) anyerror!void,
    alive: *const fn (*anyopaque) bool,

    pub fn check(self: Host) !void {
        if (!self.alive(self.ctx)) return error.ApprovalUnavailable;
    }
};

pub const Policy = struct {
    files: bool = false,
    shell: bool = false,
    host: ?Host = null,

    pub fn require(self: Policy, current: Policy, command: bool) !?Host {
        const needed = if (command) self.shell else self.files;
        const live = if (command) current.shell else current.files;
        if (needed != live) return error.ApprovalPolicyChanged;
        if (!needed) return null;
        const host = self.host orelse return error.ApprovalUnavailable;
        if (!std.meta.eql(self.host, current.host)) return error.ApprovalUnavailable;
        try host.check();
        return host;
    }
};

pub fn encode(a: std.mem.Allocator, value: anytype, escape: bool) !Bytes {
    var buf: [max_bytes]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false, .escape_unicode = escape }, &w) catch return error.ApprovalTooLarge;
    return a.dupe(u8, w.buffered());
}

/// Escape control, direction and invisible characters; never approve a clipped proposal.
pub fn describe(a: std.mem.Allocator, tool: Bytes, cwd: Bytes, name: ?Bytes, args: std.json.Value, parent: ?Bytes) !Bytes {
    const target = if (name) |leaf| try std.fs.path.join(a, &.{ cwd, leaf }) else null;
    if (parent) |id| if (!std.unicode.utf8ValidateSlice(id)) return error.InvalidUtf8;
    const encoded = try encode(a, .{ .tool = tool, .cwd = cwd, .target = target, .arguments = args, .parentToolCallId = parent }, true);
    for (encoded) |byte| if (byte < 32 or byte >= 127) return error.UnprintableApproval;
    return encoded;
}
