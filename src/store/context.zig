//! Plan the active path before admitting history. Keep offsets, not a second copy of the log.
// Pi core/session-manager.ts:476-575, 1410-1448 (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const os = @import("../platform.zig");
const records = @import("records.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

fn order(a: usize, b: usize) std.math.Order {
    return std.math.order(a, b);
}

pub fn firstKept(index: *const records.Index, value: Value, version: u64) !usize {
    if (version == 1) {
        // Pi's v1 index counts the header as entry zero, not a message.
        const field = wire.field(value, "firstKeptEntryIndex") orelse return error.InvalidCompaction;
        // Migration parses numbers as spans to keep large argument integers intact.
        const n = switch (field) {
            .integer => |v| std.math.cast(usize, v) orelse return error.InvalidCompaction,
            .number_string => |v| std.fmt.parseInt(usize, v, 10) catch return error.InvalidCompaction,
            else => return error.InvalidCompaction,
        };
        if (n == 0 or n > index.nodes.items.len) return error.InvalidCompaction;
        if (index.first_damaged_entry) |line| if (line < index.nodes.items[n - 1].line) return error.InvalidCompaction;
        return n - 1;
    }
    const id = try records.string(value, "firstKeptEntryId");
    return index.ids.get(id) orelse error.InvalidCompaction;
}

pub fn summary(gpa: Allocator, history: *msg.History, value: Value, i: usize, kind: records.Kind) !void {
    const text = try wire.str(value, "summary") orelse return error.InvalidSummary;
    if (kind == .branch_summary and text.len == 0) return;
    const stamp = if (try wire.str(value, "timestamp")) |iso| try os.parseTimestamp(iso) else 0;
    var m: msg.Message = .{ .role = if (kind == .compaction) .compactionSummary else .branchSummary, .summary = text, .timestamp = stamp };
    if (kind == .compaction) {
        if (text.len == 0) return error.InvalidSummary;
        m.tokensBefore = try wire.number(value, "tokensBefore") orelse return error.InvalidCompaction;
    } else {
        m.fromId = try wire.str(value, "fromId");
        if (m.fromId) |from| if (from.len == 0 or from.len > 1024) return error.InvalidEntryId;
    }
    _ = try history.append(gpa, m);
    history.entries.items[history.entries.items.len - 1].source = i;
}

fn replacementBody(value: Value) !?Value {
    if (value == .null) return null;
    const body = wire.field(value, "content") orelse return error.InvalidContextEdit;
    if (value.object.count() != 1 or (body != .string and body != .array)) return error.InvalidContextEdit;
    return body;
}

pub const Plan = struct {
    first: usize = 0,
    edits: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    // The final index row can still be staged: validate projection before publishing it.
    draft: ?Bytes = null,

    pub fn raw(self: *const Plan, a: Allocator, index: *const records.Index, source: records.Source, i: usize) !Bytes {
        if (self.draft) |bytes| if (index.leaf() == i) return bytes;
        return index.nodes.items[i].raw(a, source);
    }

    pub fn init(gpa: Allocator, arena: Allocator, index: *const records.Index, source: records.Source, version: u64, chain: []const usize, history: *msg.History, problem: *usize, draft: ?Bytes, cancel: *const os.Cancel) !Plan {
        var plan: Plan = .{ .draft = draft };
        var checkpoint = false;
        var editing: ?usize = null;
        var pos = chain.len;
        while (pos > 0) {
            try cancel.check();
            pos -= 1;
            const i = chain[pos];
            if (i < plan.first) break;
            const node = index.nodes.items[i];
            if (node.kind != .context_edit and (node.kind != .compaction or checkpoint)) continue;
            problem.* = node.line;
            var row = std.heap.ArenaAllocator.init(gpa);
            defer row.deinit();
            const a = row.allocator();
            const value = try wire.parseLimited(a, try plan.raw(a, index, source, i), limits.max.record);
            if (node.kind == .compaction) {
                const first = try firstKept(index, value, version);
                if (std.sort.binarySearch(usize, chain[0 .. pos + 1], first, order) == null) return error.InvalidCompaction;
                plan.first = first;
                checkpoint = true;
                try summary(gpa, history, value, i, node.kind);
                continue;
            }
            const id = try records.string(value, "targetId");
            const target = index.ids.get(id) orelse return error.EntryNotFound;
            if (std.sort.binarySearch(usize, chain[0..pos], target, order) == null) return error.NotOnActiveBranch;
            switch (index.nodes.items[target].kind) {
                .message, .custom_message => {},
                else => return error.InvalidContextTarget,
            }
            const edit = wire.field(value, "replacement") orelse return error.InvalidContextEdit;
            _ = try replacementBody(edit);
            if (draft != null and i == index.leaf()) editing = target;
            // Reverse traversal: the latest replacement (including null) wins.
            const slot = try plan.edits.getOrPut(arena, target);
            if (!slot.found_existing) slot.value_ptr.* = i;
        }
        if (editing) |target| if (target < plan.first) return error.ContextAlreadySummarized;
        return plan;
    }
};

/// Input is a single JSON replacement, not a prompt or a whole message.
pub fn replacement(a: Allocator, target: records.Node, fd: c_int, bytes: Bytes) !wire.Raw {
    const role = switch (target.kind) {
        .custom_message => msg.Role.custom,
        .message => try records.roleOf(wire.field(try target.read(a, .{ .file = fd }), "message") orelse return error.InvalidContextTarget, 3),
        else => return error.InvalidContextTarget,
    };
    if (role == .system) return error.InvalidContextTarget;
    try wire.validate(a, bytes, limits.max.frame);
    const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false });
    const body = try replacementBody(value) orelse return .{ .bytes = "null" };
    if (body == .string and (role == .assistant or role == .toolResult)) {
        const parts = [_]msg.Block{.{ .text = body.string }};
        return .{ .bytes = try wire.encode(a, .{ .content = &parts }) };
    }
    return .{ .bytes = try wire.encode(a, value) };
}
