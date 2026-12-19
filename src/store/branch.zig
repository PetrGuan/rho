//! Copy one parent path into a fresh, unpublished session. No source writes.
// Pi core/{agent-session-runtime.ts:297-385,session-manager.ts:1682-1796} (MIT, Earendil Inc.).
const std = @import("std");
const records = @import("records.zig");
const log = @import("journal.zig");
const Journal = log.Journal;
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const os = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub const Position = enum { before, at };
pub const Selection = struct { entryId: Bytes, position: Position };
pub const Result = struct { text: ?Bytes = null, conversation: bool = false };

/// The picker and fork-before use the original text, not a context replacement.
pub fn userText(a: Allocator, row: Value) !?Bytes {
    if (!std.mem.eql(u8, try records.string(row, "type"), "message")) return null;
    const m = wire.field(row, "message") orelse return error.InvalidSessionRecord;
    if (!std.mem.eql(u8, try records.string(m, "role"), "user")) return null;
    const body = wire.field(m, "content") orelse return error.InvalidContent;
    if (body == .string) return try a.dupe(u8, body.string);
    if (body != .array) return error.InvalidContent;
    try limits.check(0, body.array.items.len, limits.max.blocks);
    var parts: [limits.max.blocks]Bytes = undefined;
    var n: usize = 0;
    for (body.array.items) |block| {
        const kind = try records.string(block, "type");
        if (std.mem.eql(u8, kind, "image")) continue;
        if (!std.mem.eql(u8, kind, "text")) return error.UnsupportedSessionBlock;
        parts[n] = try wire.str(block, "text") orelse return error.InvalidContent;
        n += 1;
    }
    return try std.mem.concat(a, u8, parts[0..n]);
}

// Rewriting the whole row would normalize whitespace and escaped strings in tool arguments.
fn change(a: Allocator, raw: Bytes, comptime key: []const u8, v: Value) !Bytes {
    const Fields = if (comptime std.mem.eql(u8, key, "parentId")) struct { parentId: wire.Span } else struct { firstKeptEntryId: wire.Span };
    const item = try std.json.parseFromSliceLeaky(Fields, a, raw, .{ .ignore_unknown_fields = true });
    const span = @field(item, key).bytes;
    const start = @intFromPtr(span.ptr) - @intFromPtr(raw.ptr);
    const encoded = try wire.encode(a, v);
    try limits.check(raw.len - span.len, encoded.len, limits.max.record);
    return std.mem.concat(a, u8, &.{ raw[0..start], encoded, raw[start + span.len ..] });
}

const Copy = struct {
    dest: *Journal,
    bytes: std.ArrayList(u8) = .empty,

    fn append(self: *Copy, kind: records.Kind, role: ?msg.Role, id: Bytes, raw: Bytes) !void {
        const j = self.dest;
        const a = j.pool.allocator();
        const index = &j.index;
        try limits.check(0, raw.len, limits.max.record);
        try index.add(a, .{ .id = try a.dupe(u8, id), .kind = kind, .role = role, .parent = index.leaf(), .offset = self.bytes.items.len, .len = raw.len, .line = index.lines + 1 });
        index.lines += 1;
        try limits.append(j.gpa, &self.bytes, raw, limits.max.history);
        try limits.append(j.gpa, &self.bytes, "\n", limits.max.history);
    }

    // Labels are global even when the label change is on a different branch.
    // Keep insertion order, including removal followed by re-creation.
    fn labels(self: *Copy, arena: Allocator, src: *const Journal) !void {
        var slots: std.AutoHashMapUnmanaged(usize, usize) = .empty;
        var ordered: std.ArrayList(?usize) = .empty;
        for (src.index.nodes.items, 0..) |node, i| {
            if (node.kind != .label) continue;
            var row = std.heap.ArenaAllocator.init(src.gpa);
            defer row.deinit();
            const value = try node.read(row.allocator(), src.source());
            const target = try records.string(value, "targetId");
            const pos = self.dest.index.ids.get(target) orelse continue;
            const name = try wire.str(value, "label") orelse "";
            if (name.len == 0) {
                if (slots.fetchRemove(pos)) |removed| ordered.items[removed.value] = null;
            } else if (slots.get(pos)) |s| {
                ordered.items[s] = i;
            } else {
                try slots.put(arena, pos, ordered.items.len);
                try ordered.append(arena, i);
            }
        }
        for (ordered.items) |idx| {
            const i = idx orelse continue;
            var row = std.heap.ArenaAllocator.init(src.gpa);
            defer row.deinit();
            const a = row.allocator();
            const value = try src.index.nodes.items[i].read(a, src.source());
            const id = try log.freshId(a);
            const index = &self.dest.index;
            const raw = try wire.encode(a, .{ .type = .label, .id = id, .parentId = index.parentValue(index.leaf()), .targetId = try records.string(value, "targetId"), .label = try records.string(value, "label"), .timestamp = try wire.str(value, "timestamp") });
            try self.append(.label, null, id, raw);
        }
    }
};

fn metadata(node: records.Node) bool {
    return node.kind != .custom_message and (node.kind != .message or node.role == .system);
}

// Metadata on either side of a cut cannot separate a truncated batch from
// recorded results. Use the actual path, including labels, for the copy itself.
fn checkCut(a: Allocator, index: *const records.Index, selected: usize) !void {
    var leaf = selected;
    while (metadata(index.nodes.items[leaf])) leaf = index.nodes.items[leaf].parent orelse return;
    const nodes = index.nodes.items[leaf..];
    if (nodes[0].role != .assistant and nodes[0].role != .toolResult) return;
    if (nodes.len == 1) return;
    const connected = try a.alloc(bool, nodes.len);
    connected[0] = true;
    for (nodes[1..], 1..) |node, i| {
        connected[i] = false;
        const parent = node.parent orelse continue;
        if (parent < leaf or !connected[parent - leaf]) continue;
        if (node.role == .toolResult) return error.IncompleteSessionTurn;
        connected[i] = metadata(node);
    }
}

/// Only called when idle. The caller owns dest and history even on failure.
/// Result.text belongs to the command arena and outlives the old session.
pub fn prepare(arena: Allocator, src: *const Journal, dest: *Journal, selection: Selection, history: *msg.History) !Result {
    try src.check();
    if (src.file == null) return error.UnsavedSession;
    const source = src.source();
    const index = &src.index;
    const entry = index.ids.get(selection.entryId) orelse return error.EntryNotFound;
    var result: Result = .{};
    var leaf: ?usize = entry;
    if (selection.position == .before) {
        var row = std.heap.ArenaAllocator.init(src.gpa);
        defer row.deinit();
        const user = index.nodes.items[entry];
        result.text = try userText(arena, try user.read(row.allocator(), source)) orelse return error.ExpectedUserMessage;
        leaf = user.parent;
    }
    if (leaf) |cut| try checkCut(arena, index, cut);
    const path = try index.branch(arena, leaf);
    // A compaction cut on a removed label means the next retained entry, possibly itself.
    var redirects: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    var following: ?usize = null;
    var rev = std.mem.reverseIterator(path);
    while (rev.next()) |i| {
        if (index.nodes.items[i].kind == .label) {
            if (following) |n| try redirects.put(arena, i, n);
        } else following = i;
    }
    var copy: Copy = .{ .dest = dest };
    defer copy.bytes.deinit(dest.gpa);
    dest.parent_session = try src.filePath(dest.pool.allocator());
    try copy.bytes.appendSlice(dest.gpa, try dest.encodeHeader(arena));
    try copy.bytes.append(dest.gpa, '\n');
    dest.index.lines = 1;
    var parent: ?usize = null;
    for (path) |i| {
        const node = index.nodes.items[i];
        if (node.kind == .label) continue;
        var row = std.heap.ArenaAllocator.init(src.gpa);
        defer row.deinit();
        const a = row.allocator();
        var raw = try node.raw(a, source);
        if (node.role == .user or node.role == .assistant) result.conversation = true;
        if (node.kind == .compaction) {
            const value = try wire.parseLimited(a, raw, limits.max.record);
            const boundary = try @import("context.zig").firstKept(index, value, 3);
            if (redirects.get(boundary)) |next| raw = try change(a, raw, "firstKeptEntryId", index.parentValue(next));
        }
        if (node.parent != parent) raw = try change(a, raw, "parentId", index.parentValue(parent));
        try copy.append(node.kind, node.role, node.id, raw);
        parent = i;
    }
    try copy.labels(arena, src);
    try src.check();
    dest.staged = try copy.bytes.toOwnedSlice(dest.gpa);
    dest.saved = try @import("transcript.zig").restore(dest.gpa, dest.pool.allocator(), &dest.index, dest.source(), 3, history, &dest.problem, null);
    return result;
}
