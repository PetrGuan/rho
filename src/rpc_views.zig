//! RPC snapshots. Copy expandable tables under the commit lock; entry arenas remain
//! immutable until the command owner installs another session.
const std = @import("std");
const Session = @import("session.zig").Session;
const Output = @import("modes.zig").Output;
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const Journal = @import("store/journal.zig").Journal;
const cli = @import("cli.zig");
const os = @import("platform.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn messages(a: Allocator, s: *Session) ![]const msg.Entry {
    s.commits.lock();
    defer s.commits.unlock();
    return a.dupe(msg.Entry, s.history.entries.items);
}

pub fn last(a: Allocator, s: *Session) !?Bytes {
    var cursor = std.mem.reverseIterator(try messages(a, s));
    while (cursor.next()) |entry| {
        const m = entry.message;
        if (m.role != .assistant) continue;
        var all: std.ArrayList(u8) = .empty;
        for (m.content) |part| if (part == .text) {
            try all.appendSlice(a, part.text);
        };
        const text = try cli.trimPipe(all.items);
        if (text.len != 0) return text;
        if (m.stopReason == .stop) break;
    }
    return null;
}

pub fn entries(a: Allocator, out: *Output, since: ?Bytes) !Journal.Snapshot {
    const s = out.session;
    if (s.journal) |j| {
        s.commits.lock();
        defer s.commits.unlock();
        return j.entriesSince(a, since);
    }
    // In-memory histories have no disk offsets. Scope stable ordinals to one session ID.
    const rows = try messages(a, s);
    const prefix = try a.print("{s}-", .{out.sessionId()});
    var start: usize = 0;
    if (since) |id| {
        const tail = std.mem.cutPrefix(u8, id, prefix) orelse return error.EntryNotFound;
        start = std.fmt.parseInt(usize, tail, 10) catch return error.EntryNotFound;
        if (start == 0 or start > rows.len or !std.mem.eql(u8, tail, try a.print("{d}", .{start}))) return error.EntryNotFound;
    }
    var leaf: std.json.Value = if (since) |id| .{ .string = id } else .null;
    const raw = try a.alloc(wire.Raw, rows.len - start);
    var total: usize = 0;
    for (rows[start..], raw, start + 1..) |item, *dest, i| {
        const id = try a.print("{s}{d}", .{ prefix, i });
        var buf: [32]u8 = undefined;
        const data = try wire.encode(a, .{ .type = .message, .id = id, .parentId = leaf, .timestamp = try os.timestampMs(&buf, item.message.timestamp), .message = item.message });
        try limits.check(total, data.len, limits.max.history);
        total += data.len;
        dest.* = .{ .bytes = data };
        leaf = .{ .string = id };
    }
    return .{ .entries = raw, .leafId = leaf };
}

pub const State = struct {
    sessionId: Bytes,
    sessionName: ?Bytes,
    sessionFile: ?Bytes = null,
    model: ?struct { id: Bytes, provider: Bytes, api: enum { @"openai-completions" } = .@"openai-completions" },
    isStreaming: bool,
    isCompacting: bool = false,
    autoCompactionEnabled: bool = false,
    messageCount: usize,
    pendingMessageCount: usize,
    thinkingLevel: Bytes,
    steeringMode: cli.QueueMode,
    followUpMode: cli.QueueMode,
};

pub fn state(a: Allocator, out: *Output, active: bool) !State {
    const s = out.session;
    const pending = s.pendingCount();
    s.commits.lock();
    defer s.commits.unlock();
    return .{
        .sessionId = out.sessionId(),
        .sessionName = s.title,
        .sessionFile = if (s.journal) |j| (if (j.file != null) try j.filePath(a) else null) else null,
        .model = if (s.model.id.len > 0) .{ .id = s.model.id, .provider = s.model.provider } else null,
        .isStreaming = active,
        .messageCount = s.history.entries.items.len,
        .pendingMessageCount = pending,
        .thinkingLevel = s.model.thinking,
        .steeringMode = if (s.steering.mode == .all) .all else .@"one-at-a-time",
        .followUpMode = if (s.follow_up.mode == .all) .all else .@"one-at-a-time",
    };
}
