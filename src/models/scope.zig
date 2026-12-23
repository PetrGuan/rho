//! Ordered local chat scope. Pi core/model-resolver.ts:resolveModelScopeFromModels (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const Model = @import("compose.zig").Model;
const suffix = @import("resolve.zig").suffix;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Member = struct {
    id: Bytes,
    thinking: msg.Thinking,
    images: bool = true,
    resize: msg.ImageLimits = .{},

    pub fn configure(self: Member, model: *@import("../providers/chat_context.zig").Model) void {
        if (model.images != .blocked) model.images = if (self.images) .enabled else .text_only;
        model.image_limits = self.resize;
    }
};

pub fn configureImages(items: []const Member, model: *@import("../providers/chat_context.zig").Model) void {
    for (items) |item| if (std.mem.eql(u8, item.id, model.id)) return item.configure(model);
    if (model.images != .blocked) model.images = .enabled;
    model.image_limits = .{};
}
pub const List = struct {
    members: std.ArrayList(Member) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    bytes: usize = 0,
    work: usize = 64 * 1024 * 1024,

    pub fn add(self: *List, a: Allocator, id: Bytes, level: msg.Thinking) !void {
        if ((try self.seen.getOrPut(a, id)).found_existing) return;
        if (self.members.items.len == 1024 or id.len > 1024 * 1024 - self.bytes) return error.ModelScopeLimit;
        self.bytes += id.len;
        try self.members.append(a, .{ .id = id, .thinking = level });
    }
    pub fn expand(self: *List, a: Allocator, rows: []const Model, pattern: Bytes, thinking: msg.Thinking, explicit: bool) !void {
        const level = suffix(pattern);
        const glob = if (level) |s| s.base else pattern;
        const effort = if (level != null and !explicit) level.?.level else thinking;
        try validate(glob);
        var any = false;
        for (rows) |row| {
            if (row.provider != .local or row.type != .chat or !row.adapter) continue;
            if (os.signalStatus() != 0) return error.Aborted;
            // Charge before matching. No recursion or unbounded backtracking on catalog data.
            const cost = (glob.len + 1) * (row.id.len + "local/".len + 1);
            if (cost > self.work) return error.ModelScopeLimit;
            self.work -= cost;
            var buf: [4096 + "local/".len]u8 = undefined;
            if (!match(glob, row.id) and !match(glob, try std.fmt.bufPrint(&buf, "local/{s}", .{row.id}))) continue;
            try self.add(a, row.id, effort);
            any = true;
        }
        if (!any) return error.ModelNotFound;
    }
    pub fn own(self: List, a: Allocator) ![]const Member {
        const items = try a.dupe(Member, self.members.items);
        for (items) |*entry| entry.id = try a.dupe(u8, entry.id);
        return items;
    }
};

pub fn next(items: []const Member, current: Bytes) ?Member {
    if (items.len == 0) return null;
    for (items, 0..) |item, i| if (std.mem.eql(u8, item.id, current)) {
        return if (items.len == 1) null else items[(i + 1) % items.len];
    };
    return items[0];
}

pub fn isPattern(text: Bytes) bool {
    return std.mem.findAny(u8, text, "*?[") != null;
}

fn validate(glob: Bytes) !void {
    if (glob.len == 0 or glob.len > 256 or glob[0] == '!' or std.mem.findAny(u8, glob, "\\{}()") != null) return error.InvalidModelPattern;
    var tokens = std.mem.splitScalar(u8, glob, '/');
    while (tokens.next()) |part| {
        if (part.len == 0) return error.InvalidModelPattern;
        var rest = part;
        while (std.mem.findScalar(u8, rest, '[')) |start| {
            const body = rest[start + 1 ..];
            const end = std.mem.findScalar(u8, body, ']') orelse return error.InvalidModelPattern;
            if (end == 0) return error.InvalidModelPattern;
            var i: usize = @intFromBool(body[0] == '!' or body[0] == '^');
            if (i == end) return error.InvalidModelPattern;
            for (body[0..end]) |ch| if (ch == '[' or !std.ascii.isAscii(ch)) return error.InvalidModelPattern;
            while (i < end) : (i += 1) if (i + 2 < end and body[i + 1] == '-') {
                if (std.ascii.toLower(body[i]) > std.ascii.toLower(body[i + 2])) return error.InvalidModelPattern;
                i += 2;
            };
            rest = body[end + 1 ..];
        }
    }
}

fn inClass(body: Bytes, ch: u8) bool {
    const inverse = body[0] == '!' or body[0] == '^';
    var i: usize = @intFromBool(inverse);
    const value = std.ascii.toLower(ch);
    while (i < body.len) : (i += 1) {
        const from = std.ascii.toLower(body[i]);
        if (i + 2 < body.len and body[i + 1] == '-') i += 2;
        if (value >= from and value <= std.ascii.toLower(body[i])) return !inverse;
    }
    return inverse;
}

// A wildcard in a component stops at '/'. '?' counts Unicode scalars, not bytes.
fn component(glob: Bytes, text: Bytes) bool {
    if (text.len == 0 or (text[0] == '.' and glob[0] != '.')) return false;
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (i < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch return false;
        if (j < glob.len) switch (glob[j]) {
            '*' => {
                j += 1;
                star = j;
                retry = i;
                continue;
            },
            '?' => {
                i += width;
                j += 1;
                continue;
            },
            '[' => {
                const body = std.mem.sliceTo(glob[j + 1 ..], ']');
                if (inClass(body, text[i])) {
                    j += body.len + 2;
                    i += width;
                    continue;
                }
            },
            else => if (std.ascii.startsWithIgnoreCase(glob[j..], text[i..][0..width])) {
                i += width;
                j += width;
                continue;
            },
        };
        j = star orelse return false;
        retry += std.unicode.utf8ByteSequenceLength(text[retry]) catch return false;
        i = retry;
    }
    return std.mem.trimStart(u8, glob[j..], "*").len == 0;
}

// '**' can skip components. A trailing '/**' still requires the preceding slash.
fn match(glob: Bytes, name: Bytes) bool {
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (i <= name.len or j <= glob.len) {
        if (j <= glob.len) {
            const part = std.mem.sliceTo(glob[j..], '/');
            if (std.mem.eql(u8, part, "**")) {
                if (i > name.len and j + part.len == glob.len) return false;
                j += part.len + 1;
                star = j;
                retry = i;
                continue;
            }
            if (i <= name.len) {
                const text = std.mem.sliceTo(name[i..], '/');
                if (component(part, text)) {
                    j += part.len + 1;
                    i += text.len + 1;
                    continue;
                }
            }
        }
        j = star orelse return false;
        if (retry >= name.len or name[retry] == '.') return false;
        retry += std.mem.sliceTo(name[retry..], '/').len + 1;
        i = retry;
    }
    return true;
}

test "scope globs distinguish a component from a path and never split a scalar" {
    const t = std.testing;
    for ([_]Bytes{ "team/**/chat-?", "**/CHAT-*", "team/*/chat-[!a-c]", "**" }) |glob| {
        try validate(glob);
        try t.expect(match(glob, "team/one/chat-月"));
    }
    try t.expect(match("team/**/chat-?", "team/chat-月"));
    try t.expect(!match("team/*", "team/one/chat-月"));
    try t.expect(!match("team/**", "team/.secret/chat"));
    try t.expect(!match("?", "月月"));
    for ([_]Bytes{ "[", "[!]", "a/[z-a]", "a//b*", "x{y,z}*" }) |bad| try t.expectError(error.InvalidModelPattern, validate(bad));
}
