//! Rebuild model-visible history from the active parent chain. No execution during restore.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const records = @import("records.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const string = records.string;

// Only read spans from a full row that already passed duplicate, shape and depth checks.
const Span = struct {
    bytes: Bytes,
    pub fn jsonParse(_: Allocator, s: *std.json.Scanner, _: std.json.ParseOptions) !Span {
        _ = try s.peekNextTokenType();
        const start = s.cursor;
        try s.skipValue();
        return .{ .bytes = s.input[start..s.cursor] };
    }
};
const Part = struct { arguments: ?Span = null };
const CallRow = struct { message: struct { content: []const Part } };

fn block(a: Allocator, v: Value, role: msg.Role, raw: Bytes, index: usize, parts: *?[]const Part) !msg.Block {
    const kind = try string(v, "type");
    if (std.mem.eql(u8, kind, "text")) return .{ .text = try wire.str(v, "text") orelse return error.InvalidContent };
    if (std.mem.eql(u8, kind, "thinking") and role == .assistant) return .{ .thinking = try wire.str(v, "thinking") orelse return error.InvalidContent };
    if (std.mem.eql(u8, kind, "image") and role == .user) {
        const data = try string(v, "data");
        const mime = try string(v, "mimeType");
        return .{ .image = try @import("../attachments.zig").fromEncoded(a, data, mime) };
    }
    if (std.mem.eql(u8, kind, "toolCall") and role == .assistant) {
        const args = wire.field(v, "arguments") orelse return error.InvalidArguments;
        if (args != .object) return error.InvalidArguments;
        if (parts.* == null) parts.* = (try std.json.parseFromSliceLeaky(CallRow, a, raw, .{ .ignore_unknown_fields = true })).message.content;
        if (index >= parts.*.?.len) return error.InvalidArguments;
        const bytes = (parts.*.?[index].arguments orelse return error.InvalidArguments).bytes;
        try limits.check(0, bytes.len, limits.max.frame);
        return .{ .call = .{ .id = try string(v, "id"), .name = try string(v, "name"), .arguments = .{ .bytes = bytes }, .argumentsError = try wire.str(v, "argumentsError") } };
    }
    return error.UnsupportedSessionBlock;
}

fn restoreArguments(a: Allocator, parts: []msg.Block, originals: Value) !void {
    if (originals != .array or originals.array.items.len != parts.len) return error.InvalidArguments;
    for (originals.array.items, parts) |source, *b| {
        if (source == .null) continue;
        if (source != .string or b.* != .call) return error.InvalidArguments;
        wire.validate(a, source.string, limits.max.frame) catch |err| return if (err == error.OutOfMemory) err else error.InvalidArguments;
        const encoded = try wire.encode(a, wire.Raw{ .bytes = source.string });
        if (!std.mem.eql(u8, std.mem.trim(u8, encoded, " \t"), b.call.arguments.bytes)) return error.InvalidArguments;
        b.call.arguments.bytes = source.string;
    }
}

fn message(a: Allocator, v: Value, version: u64, raw: Bytes, originals: ?Value) !?msg.Message {
    const tag = try string(v, "role");
    const role = if (version < 3 and std.mem.eql(u8, tag, "hookMessage")) msg.Role.custom else std.meta.stringToEnum(msg.Role, tag) orelse return error.UnsupportedSessionRole;
    // Rebuild system instructions and the callable set from today's launch, never from disk.
    if (role == .system) return null;
    const body = wire.field(v, "content") orelse return error.InvalidContent;
    var m: msg.Message = .{ .role = role };
    switch (body) {
        .string => |text| m.content = try a.dupe(msg.Block, &.{.{ .text = text }}),
        .array => |items| {
            try limits.check(0, items.items.len, limits.max.blocks);
            const parts = try a.alloc(msg.Block, items.items.len);
            var spans: ?[]const Part = null;
            for (parts, items.items, 0..) |*part, item, i| part.* = try block(a, item, role, raw, i, &spans);
            if (originals) |texts| try restoreArguments(a, parts, texts);
            m.content = parts;
        },
        else => return error.InvalidContent,
    }
    const time = try wire.number(v, "timestamp") orelse 0;
    m.timestamp = std.math.cast(i64, time) orelse return error.InvalidTimestamp;
    if (try wire.number(v, "durationMs")) |ms| m.durationMs = std.math.cast(i64, ms) orelse return error.InvalidTimestamp;
    if (role == .assistant) {
        inline for (.{ "model", "provider", "api", "thinkingLevel", "rawStopReason", "errorMessage", "responseId" }) |key| @field(m, key) = try wire.str(v, key);
        m.stopReason = std.meta.stringToEnum(msg.Stop, try string(v, "stopReason")) orelse return error.InvalidFinishReason;
        if (m.stopReason == .pending) return error.IncompleteSessionTurn;
        if (wire.field(v, "usage")) |usage| {
            if (usage != .object) return error.InvalidUsage;
            var totals: msg.Usage = .{};
            inline for (.{ "input", "output", "cacheRead", "cacheWrite", "totalTokens" }) |key| @field(totals, key) = try wire.number(usage, key) orelse 0;
            totals.reasoning = try wire.number(usage, "reasoning");
            m.usage = totals;
        }
    } else if (role == .toolResult) {
        m.toolCallId = try string(v, "toolCallId");
        m.toolName = try string(v, "toolName");
        if (wire.field(v, "isError")) |is_error| {
            if (is_error != .bool) return error.InvalidToolResult;
            m.isError = is_error.bool;
        }
        if (wire.field(v, "details")) |details| m.details = .{ .bytes = try wire.encode(a, details) };
    }
    return m;
}

pub const Saved = struct { model: ?Bytes = null, thinking: ?msg.Thinking = null, title: ?Bytes = null };

fn latestTitle(gpa: Allocator, owned: Allocator, index: *const records.Index, fd: c_int, problem: *usize) !?Bytes {
    var nodes = std.mem.reverseIterator(index.nodes.items);
    while (nodes.next()) |node| {
        if (node.kind != .session_info) continue;
        problem.* = node.line;
        var row = std.heap.ArenaAllocator.init(gpa);
        defer row.deinit();
        const name = try wire.str(try node.read(row.allocator(), fd), "name") orelse return null;
        if (name.len > 4096) return error.InvalidSessionName;
        return if (name.len == 0) null else try owned.dupe(u8, name);
    }
    return null;
}

/// A torn assistant/tool pair is not a request to finish previously issued side effects.
pub fn restore(gpa: Allocator, owned: Allocator, index: *const records.Index, fd: c_int, version: u64, history: *msg.History, problem: *usize) !Saved {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var selected: Saved = .{ .title = try latestTitle(gpa, owned, index, fd, problem) };
    var model_buf: [4096]u8 = undefined;
    var first_call_line: usize = 0;
    var pending: [limits.max.blocks]msg.Call = undefined;
    var count: usize = 0;
    var truncated = false;
    for (try index.branch(pool.allocator())) |i| {
        const node = index.nodes.items[i];
        problem.* = node.line;
        var row = std.heap.ArenaAllocator.init(gpa);
        defer row.deinit();
        const a = row.allocator();
        const raw = try node.raw(a, fd);
        const value = try wire.parseLimited(a, raw, limits.max.record);
        const m = switch (node.kind) {
            .message => try message(a, wire.field(value, "message") orelse return error.InvalidSessionRecord, version, raw, wire.field(value, "argumentText")) orelse continue,
            .custom_message => blk: {
                var v = value;
                try v.object.put(a, "role", .{ .string = "custom" });
                _ = v.object.orderedRemove("timestamp");
                break :blk (try message(a, v, version, raw, null)).?;
            },
            .model_change => {
                const id = try string(value, "modelId");
                if (!msg.validModel(id)) return error.InvalidSavedModel;
                @memcpy(model_buf[0..id.len], id);
                selected.model = if (std.mem.eql(u8, try string(value, "provider"), "local")) model_buf[0..id.len] else null;
                continue;
            },
            .thinking_level_change => {
                selected.thinking = std.meta.stringToEnum(msg.Thinking, try string(value, "thinkingLevel")) orelse return error.InvalidSavedThinking;
                continue;
            },
            .session_info, .usage, .custom, .label => continue,
        };
        if (m.role == .toolResult) {
            for (pending[0..count], 0..) |call, pos| {
                if (!std.mem.eql(u8, call.id, m.toolCallId.?)) continue;
                if (!std.mem.eql(u8, call.name, m.toolName.?)) return error.InvalidToolResult;
                count -= 1;
                pending[pos] = pending[count];
                break;
            } else return error.OrphanToolResult;
            if (truncated) continue;
        } else if (count != 0) {
            if (!truncated) return error.IncompleteSessionTurn;
            count = 0; // A length-truncated call was never executable.
        }
        const saved = try history.append(gpa, m);
        if (m.role != .assistant) continue;
        if (std.mem.eql(u8, m.provider orelse "", "local")) {
            if (saved.model) |model| {
                if (!msg.validModel(model)) return error.InvalidSavedModel;
                selected.model = model;
            }
            if (saved.thinkingLevel) |level| selected.thinking = std.meta.stringToEnum(msg.Thinking, level) orelse return error.InvalidSavedThinking;
        }
        first_call_line = node.line;
        truncated = m.stopReason == .length;
        if (m.stopReason == .@"error" or m.stopReason == .aborted) continue;
        for (saved.content) |part| if (part == .call) {
            if (!truncated and m.stopReason != .toolUse) return error.InvalidToolResult;
            for (pending[0..count]) |prior| if (std.mem.eql(u8, prior.id, part.call.id)) return error.DuplicateToolId;
            pending[count] = part.call;
            count += 1;
        };
        if (m.stopReason == .toolUse and count == 0) return error.InvalidToolResult;
    }
    if (count != 0 and !truncated) {
        problem.* = first_call_line;
        return error.IncompleteSessionTurn;
    }
    if (selected.model) |id| selected.model = try owned.dupe(u8, id);
    problem.* = 0;
    return selected;
}
