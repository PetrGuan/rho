//! Pi mcp/src/{naming,output-limit}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Block = @import("../protocol/message.zig").Block;
pub const max_text = 20 * 1024;
pub const Tool = struct { server: Bytes, name: Bytes };

fn normalized(a: Allocator, input: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var it = (try std.unicode.Utf8View.init(input)).iterator();
    while (it.nextCodepoint()) |cp| {
        // Pi's non-Unicode regexp replaces each UTF-16 code unit.
        if (cp > 0xffff) try out.append(a, '_');
        try out.append(a, if (cp < 128 and std.ascii.isAlphanumeric(@intCast(cp))) @intCast(cp) else '_');
    }
    return out.items;
}

pub const Names = struct {
    arena: Allocator,
    servers: std.StringHashMapUnmanaged(Bytes) = .empty,
    tools: std.StringHashMapUnmanaged(Tool) = .empty,

    pub fn init(a: Allocator, servers: []const Bytes) !Names {
        try limits.check(0, servers.len, 4096);
        var names = Names{ .arena = a };
        var namespaces: std.StringHashMapUnmanaged(void) = .empty;
        for (servers) |server| {
            if (server.len == 0 or server.len > 1024) return error.InvalidServerName;
            for (server) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidServerName;
            const ns = try a.print("mcp__{s}", .{try normalized(a, server)});
            if ((try namespaces.getOrPut(a, ns)).found_existing) return error.DuplicateNamespace;
            try names.servers.put(a, try a.dupe(u8, server), ns);
        }
        return names;
    }
    pub fn add(self: *Names, server: Bytes, tool: Bytes) !Bytes {
        const entry = self.servers.getEntry(server) orelse return error.UnknownServer;
        if (tool.len == 0 or tool.len > 4096 or std.mem.findScalar(u8, tool, 0) != null) return error.InvalidToolName;
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const base = try a.print("{s}__{s}", .{ entry.value_ptr.*, try normalized(a, tool) });
        if (base.len <= 64) {
            if (self.tools.getEntry(base)) |existing| {
                const value = existing.value_ptr.*;
                if (std.mem.eql(u8, value.server, server) and std.mem.eql(u8, value.name, tool)) return existing.key_ptr.*;
            } else return self.insert(base, entry.key_ptr.*, tool);
        }
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(server);
        hash.update("\x00");
        hash.update(tool);
        const digest = hash.finalResult();
        const id = try a.print("{s}_{s}", .{ base[0..@min(base.len, 55)], std.fmt.bytesToHex(digest[0..4].*, .lower) });
        return self.insert(id, entry.key_ptr.*, tool);
    }
    fn insert(self: *Names, id: Bytes, server: Bytes, tool: Bytes) !Bytes {
        if (self.tools.getEntry(id)) |entry| {
            const existing = entry.value_ptr.*;
            if (!std.mem.eql(u8, existing.server, server) or !std.mem.eql(u8, existing.name, tool)) return error.ToolIdCollision;
            return entry.key_ptr.*;
        }
        try limits.check(self.tools.count(), 1, 4096);
        const owned = try self.arena.dupe(u8, id);
        try self.tools.put(self.arena, owned, .{ .server = server, .name = try self.arena.dupe(u8, tool) });
        return owned;
    }
};

pub const Saver = struct {
    ctx: *anyopaque,
    /// Return a nonempty model-readable path only after a successful write.
    save: *const fn (*anyopaque, Allocator, Bytes, Bytes) anyerror!Bytes,
};
pub const Result = struct {
    content: []const Block,
    fullOutputPath: ?Bytes = null,
    isError: bool = false,
};

pub fn limit(a: Allocator, content: []const Block, saver: ?Saver) !Result {
    try limits.check(0, content.len, limits.max.blocks);
    var texts: std.ArrayList(Bytes) = .empty;
    var size: usize = 0;
    for (content) |block| switch (block) {
        .image => {},
        .text => |s| {
            if (texts.items.len != 0) size += 1;
            try limits.check(size, s.len, limits.max.frame);
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            size += s.len;
            try texts.append(a, s);
        },
        else => return error.InvalidMcpContent,
    };
    if (size <= max_text) return .{ .content = content };
    const full = try std.mem.join(a, "\n", texts.items);
    var head: usize = max_text / 2;
    var tail = full.len - max_text / 2;
    while (full[head] & 0xc0 == 0x80) head -= 1;
    while (tail < full.len and full[tail] & 0xc0 == 0x80) tail += 1;
    const removed = try std.unicode.utf8CountCodepoints(full[head..tail]);
    const lines = std.mem.countScalar(u8, full, '\n') + @as(usize, @intFromBool(full[full.len - 1] != '\n'));
    var path: ?Bytes = null;
    var note: Bytes = "";
    if (saver) |s| {
        const saved = s.save(s.ctx, a, full, ".txt") catch "";
        if (saved.len != 0 and saved.len <= 4096 and std.unicode.utf8ValidateSlice(saved) and std.mem.findAny(u8, saved, "\x00\r\n") == null) {
            path = try a.dupe(u8, saved);
            note = try a.print("\n\n[Full output: {s} (read it with offset/limit)]", .{saved});
        } else note = "\n\n[Could not save the full output]";
    }
    const text = try a.print("Warning: truncated output (original token count: {d})\nTotal output lines: {d}\n\n{s}…{d} chars truncated…{s}{s}", .{
        (size + 3) / 4, lines, full[0..head], removed, full[tail..], note,
    });
    var blocks: std.ArrayList(Block) = .empty;
    try blocks.append(a, .{ .text = text });
    for (content) |block| if (block == .image) try blocks.append(a, block);
    return .{ .content = blocks.items, .fullOutputPath = path };
}

pub fn parseResult(a: Allocator, body: Bytes, saver: ?Saver) !Result {
    const doc = try wire.parse(a, body);
    const content = wire.field(doc, "content") orelse return error.InvalidMcpContent;
    const failed = wire.field(doc, "isError") orelse std.json.Value{ .bool = false };
    if (content != .array or failed != .bool) return error.InvalidMcpContent;
    try limits.check(0, content.array.items.len, limits.max.blocks);
    var blocks: std.ArrayList(Block) = .empty;
    for (content.array.items) |item| {
        const kind = try wire.str(item, "type") orelse return error.InvalidMcpContent;
        if (std.mem.eql(u8, kind, "text")) {
            try blocks.append(a, .{ .text = try wire.str(item, "text") orelse return error.InvalidMcpContent });
        } else if (std.mem.eql(u8, kind, "image")) {
            try blocks.append(a, .{ .image = .{
                .data = try wire.str(item, "data") orelse return error.InvalidMcpContent,
                .mimeType = try wire.str(item, "mimeType") orelse return error.InvalidMcpContent,
            } });
        } else return error.UnsupportedMcpContent;
    }
    var result = try limit(a, blocks.items, saver);
    result.isError = failed.bool;
    return result;
}

test "configuration checks namespaces; hashed collisions retain the original remote identity" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectError(error.DuplicateNamespace, Names.init(a, &.{ "a-b", "a_b" }));
    var names = try Names.init(a, &.{"svc"});
    try t.expectEqualStrings("mcp__svc__a_b", try names.add("svc", "a-b"));
    const second = try names.add("svc", "a_b");
    try t.expect(std.mem.startsWith(u8, second, "mcp__svc__a_b_"));
    try t.expectEqualStrings("a_b", names.tools.get(second).?.name);
    try t.expect(second.ptr == (try names.add("svc", "a_b")).ptr);
    const long_name: [100]u8 = @splat('x');
    const long = try names.add("svc", &long_name);
    try t.expectEqual(64, long.len);
    try t.expectEqualStrings(long, try names.add("svc", &long_name));
}

test "middle limit counts code points, keeps images and never invents a path on save failure" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Save = struct {
        fn save(ctx: *anyopaque, _: Allocator, full: Bytes, ext: Bytes) !Bytes {
            const size: *usize = @ptrCast(@alignCast(ctx));
            size.* = full.len;
            if (std.mem.eql(u8, ext, ".txt")) return error.DiskFull;
            return "/incorrect";
        }
    };
    var size: usize = 0;
    const large = try a.alloc(u8, 52001);
    large[0] = 'x';
    for (0..13000) |i| @memcpy(large[1 + i * 4 ..][0..4], "🌍");
    const blocks = [_]Block{
        .{ .text = large },
        .{ .image = .{ .mimeType = "image/png", .data = "AQ==" } },
        .{ .text = "end" },
    };
    const result = try limit(a, &blocks, .{ .ctx = &size, .save = Save.save });
    try t.expectEqual(52005, size);
    try t.expect(result.content.len == 2 and result.content[1] == .image and result.fullOutputPath == null);
    const text = result.content[0].text;
    try t.expect(text.len > max_text and std.unicode.utf8ValidateSlice(text));
    try t.expect(std.mem.find(u8, text, "7882 chars truncated") != null);
    try t.expect(std.mem.endsWith(u8, text, "end\n\n[Could not save the full output]"));
    const small = try parseResult(a, "{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"oops\"}]}", null);
    try t.expect(small.isError and std.mem.eql(u8, small.content[0].text, "oops"));
}
