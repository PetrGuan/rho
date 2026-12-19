//! A checkpoint cuts the projected conversation, but its boundary is a physical source ID.
// Pi core/compaction/{compaction.ts:140-383,791-929,utils.ts:20-92} (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const os = @import("../platform.zig");
const records = @import("records.zig");
const Journal = @import("journal.zig").Journal;
const context = @import("../providers/chat_context.zig");
const Model = context.Model;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const Entry = *const msg.Entry;
const chars = std.unicode.calcUtf16LeLen;

pub const Details = struct { readFiles: []const Bytes, modifiedFiles: []const Bytes };
pub const Plan = struct {
    model: Model,
    system: System,
    firstKeptEntryId: Bytes,
    tokensBefore: u64,
    history: []const Entry,
    prefix: []const Entry,
    previous: ?Bytes,
    previous_details: Details,
    details: Details,
};

pub fn includesCall(reason: ?msg.Stop, part: msg.Block) bool {
    return reason == .toolUse and part == .call and part.call.argumentsError == null;
}

fn estimate(a: Allocator, model: Model, m: msg.Message, projected: bool) !u64 {
    if (m.role == .assistant) return (try context.assistantChars(a, model, m) + 3) / 4;
    var count: u64 = if (m.summary) |s| try chars(s) else 0;
    // Manual Pi estimates count the summary alone. Auto limits include the request wrapper.
    if (projected and (m.role == .compactionSummary or m.role == .branchSummary)) {
        const frame = context.summaryFrame(m.role);
        count += try chars(frame.prefix) + try chars(frame.suffix);
    }
    for (try context.blocks(a, model, m)) |part| count += switch (part) {
        .text => |s| try chars(s),
        .image => 4800,
        .thinking, .call => return error.InvalidSummaryInput,
    };
    return (count + 3) / 4;
}

pub const System = struct { tokens: u64, key: ?u64 = null };

fn usage(m: msg.Message, model: Model, images: bool, key: ?u64) u64 {
    if (m.role != .assistant or m.stopReason == .@"error" or m.stopReason == .aborted) return 0;
    if (!std.mem.eql(u8, m.model orelse "", model.id) or !std.mem.eql(u8, m.provider orelse "", model.provider)) return 0;
    if (m.api != null and !model.same(m)) return 0;
    const info = m.usage orelse return 0;
    if (key != null and info.contextKey != key) return 0;
    if (images and info.imageProjection != model.images) return 0;
    if ((info.overflowed orelse false) or (info.contextIncomplete orelse false)) return 0;
    if (info.totalTokens != 0) return info.totalTokens;
    return info.input +| info.output +| info.cacheRead +| info.cacheWrite;
}

const Visible = struct {
    assistant: ?*const msg.Message = null,
    fn accept(self: *Visible, item: *const msg.Entry) bool {
        const m = item.message;
        if (m.role == .system) return false;
        if (m.role != .toolResult) {
            self.assistant = if (m.role == .assistant) &item.message else null;
            return m.stopReason != .@"error" and m.stopReason != .aborted;
        }
        if (item.detached_result) return false;
        const previous = self.assistant orelse return false;
        for (previous.content) |part| {
            if (includesCall(previous.stopReason, part) and std.mem.eql(u8, part.call.id, m.toolCallId orelse "") and std.mem.eql(u8, part.call.name, m.toolName orelse "")) return true;
        }
        return false;
    }
};

/// Only a same-model assistant recorded after the last invalidation is an anchor.
pub fn tokens(a: Allocator, items: []const msg.Entry, model: Model, system: System, last_change: ?usize) !u64 {
    var total = system.tokens;
    var visible: Visible = .{};
    var images = false;
    for (items) |*item| {
        if (!visible.accept(item)) continue;
        images = images or item.message.hasImages();
        const measured = usage(item.message, model, images, system.key);
        if (measured != 0 and (last_change == null or (item.source != null and item.source.? > last_change.?))) {
            total = measured;
        } else total +|= try estimate(a, model, item.message, system.key != null);
    }
    return @min(total, std.math.maxInt(i64));
}

pub fn systemTokens(a: Allocator, system: Bytes, tools: []const msg.Declaration) !u64 {
    const tool_chars = if (tools.len == 0) 0 else try chars(try wire.encode(a, tools));
    return (try chars(system) + tool_chars + 3) / 4;
}

const Files = struct {
    paths: std.StringHashMapUnmanaged(bool) = .empty,
    bytes: usize = 0,
    fn add(self: *Files, a: Allocator, path: Bytes, modified: bool) !void {
        if (path.len == 0) return;
        if (self.paths.getPtr(path)) |old| {
            old.* = old.* or modified;
            return;
        }
        try limits.check(self.paths.count(), 1, limits.max.tokens);
        try limits.check(self.bytes, path.len, limits.max.frame);
        self.bytes += path.len;
        try self.paths.putNoClobber(a, try a.dupe(u8, path), modified);
    }
    fn prior(self: *Files, a: Allocator, v: Value) !void {
        if (wire.field(v, "fromHook")) |hook| if (hook != .bool or hook.bool) return;
        const details = wire.field(v, "details") orelse return;
        for ([_]Bytes{ "readFiles", "modifiedFiles" }, 0..) |key, i| {
            const values = wire.field(details, key) orelse continue;
            if (values != .array) continue;
            for (values.array.items) |path| if (path == .string) try self.add(a, path.string, i == 1);
        }
    }
    fn call(self: *Files, a: Allocator, name: Bytes, args: Value) !void {
        const modified = std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write");
        if (!modified and !std.mem.eql(u8, name, "read")) return;
        const path = (wire.str(args, "path") catch null) orelse return;
        try self.add(a, path, modified);
    }
    fn observe(self: *Files, a: Allocator, j: *const Journal, item: Entry) !void {
        const m = item.message;
        if (m.role == .assistant) for (m.content) |part| {
            if (!includesCall(m.stopReason, part)) continue;
            var row = std.heap.ArenaAllocator.init(j.gpa);
            defer row.deinit();
            try self.call(a, part.call.name, try wire.parse(row.allocator(), part.call.arguments.bytes));
        };
        if (m.role != .toolResult) return;
        // Nested call telemetry belongs to the source result, never to a new call.
        var row = std.heap.ArenaAllocator.init(j.gpa);
        defer row.deinit();
        const node = j.index.nodes.items[item.source.?];
        const v = try node.read(row.allocator(), j.source());
        const nested = wire.field(wire.field(v, "message") orelse return, "nestedCalls") orelse return;
        const calls = wire.field(nested, "calls") orelse return;
        if (calls != .array) return;
        for (calls.array.items) |c| {
            const name = (wire.str(c, "name") catch null) orelse continue;
            try self.call(a, name, wire.field(c, "arguments") orelse continue);
        }
    }
    fn less(_: void, x: Bytes, y: Bytes) bool {
        // UTF-16 surrogate pairs sort before U+E000..FFFF in Pi's string order.
        for (x[0..@min(x.len, y.len)], y[0..@min(x.len, y.len)]) |l, r| {
            if (l == r) continue;
            if ((l >= 0xf0 and r >= 0xee) or (r >= 0xf0 and l >= 0xee)) {
                if ((l >= 0xf0) != (r >= 0xf0)) return l >= 0xf0;
            }
            return l < r;
        }
        return x.len < y.len;
    }
    fn finish(self: *const Files, a: Allocator) !Details {
        var read: std.ArrayList(Bytes) = .empty;
        var modified: std.ArrayList(Bytes) = .empty;
        var it = self.paths.iterator();
        while (it.next()) |pair| try (if (pair.value_ptr.*) &modified else &read).append(a, pair.key_ptr.*);
        std.mem.sortUnstable(Bytes, read.items, {}, less);
        std.mem.sortUnstable(Bytes, modified.items, {}, less);
        return .{ .readFiles = read.items, .modifiedFiles = modified.items };
    }
};

const Row = struct {
    source: usize,
    item: ?Entry,
    barrier: bool,
    fn starts(self: Row) bool {
        const m = (self.item orelse return false).message;
        return m.role == .user or m.role == .custom or m.role == .branchSummary;
    }
};

fn recoverySuffix(j: *const Journal, rows: []const Row, cut: usize, cancel: *const os.Cancel) !bool {
    var omitted_assistant = false;
    for (rows[cut + 1 ..]) |row| {
        if (row.item != null or row.barrier) return false;
        const node = j.index.nodes.items[row.source];
        if (node.role == .assistant) omitted_assistant = true;
        if (node.kind != .context_edit) continue;
        try cancel.check();
        var pool = std.heap.ArenaAllocator.init(j.gpa);
        defer pool.deinit();
        const v = try node.read(pool.allocator(), j.source());
        if ((wire.field(v, "replacement") orelse return error.InvalidContextEdit) == .null) continue;
        const target = j.index.ids.get(try records.string(v, "targetId")) orelse return error.EntryNotFound;
        if (target <= rows[cut].source) return false;
    }
    return omitted_assistant;
}

const Cut = struct { physical: usize, starts_turn: bool };
fn boundary(a: Allocator, model: Model, projected: bool, j: *const Journal, rows: []const Row, keep: u64, protect: ?usize, cancel: *const os.Cancel) !Cut {
    var accumulated: u64 = 0;
    var candidate: ?usize = null;
    var pos = rows.len;
    while (pos > 0) {
        pos -= 1;
        try cancel.check();
        const item = rows[pos].item orelse continue;
        if (item.message.role != .toolResult) candidate = pos;
        accumulated +|= try estimate(a, model, item.message, projected);
        if (accumulated >= keep and candidate != null) break;
    }
    var cut = candidate orelse return error.NothingToCompact;
    const reason = rows[cut].item.?.message.stopReason;
    if (protect) |source| {
        // An automatic continuation still needs its original trigger (including images).
        while (cut > 0 and rows[cut].source > source) cut -= 1;
        if (rows[cut].source > source) return error.MissingSource;
    } else if (accumulated >= keep and reason != .toolUse and reason != .length and try recoverySuffix(j, rows, cut, cancel)) cut += 1;
    // Rewinding over labels must not turn a full history cut into a second paid request.
    const starts_turn = rows[cut].starts();
    // Retain intervening metadata, but never back up into hidden tool results.
    while (cut > 0) {
        const prior = rows[cut - 1];
        if (prior.item != null or prior.barrier or j.index.nodes.items[prior.source].role == .toolResult) break;
        cut -= 1;
    }
    // Pairing is checked on the raw path even when a result is hidden by an edit.
    for (rows[cut..]) |row| {
        const node = j.index.nodes.items[row.source];
        if (node.role == .toolResult) return error.IncompleteSessionTurn;
        if (node.kind == .custom_message or (node.kind == .message and node.role != .system)) break;
    }
    return .{ .physical = cut, .starts_turn = starts_turn };
}

/// All slices borrow the caller's arena and the pinned history through summary generation.
pub fn prepare(a: Allocator, j: *const Journal, items: []const msg.Entry, model: Model, system: System, keep: u64, protect: ?usize, cancel: *const os.Cancel) !Plan {
    try cancel.check();
    try j.check();
    const index = &j.index;
    const nodes = index.nodes.items;
    const leaf = index.leaf() orelse return error.NothingToCompact;
    if (nodes[leaf].kind == .compaction) return error.AlreadyCompacted;
    const chain = try index.branch(a, leaf);
    const by_source = try a.alloc(?Entry, nodes.len);
    @memset(by_source, null);
    var visible: Visible = .{};
    for (items) |*item| {
        const i = item.source orelse return error.MissingSource;
        if (i >= nodes.len or by_source[i] != null) return error.MissingSource;
        // Failed messages are barriers, not omission edits or summary input.
        if (visible.accept(item) or item.message.role == .assistant) by_source[i] = item;
    }
    var previous: ?Bytes = null;
    var checkpoint: ?usize = null;
    var first: usize = 0;
    var change: ?usize = null;
    var files: Files = .{};
    for (chain) |i| switch (nodes[i].kind) {
        .compaction => {
            checkpoint = i;
            change = i;
        },
        .model_change, .context_edit => change = i,
        else => {},
    };
    if (checkpoint) |cp| {
        const entry = by_source[cp] orelse return error.MissingSource;
        previous = entry.message.summary orelse return error.InvalidSummary;
        var pool = std.heap.ArenaAllocator.init(j.gpa);
        defer pool.deinit();
        const v = try nodes[cp].read(pool.allocator(), j.source());
        first = try @import("context.zig").firstKept(index, v, 3);
        try files.prior(a, v);
    }
    const previous_details = try files.finish(a);
    var selected: std.ArrayList(Row) = .empty;
    for (chain) |i| {
        if (i < first or i == checkpoint) continue;
        const node = nodes[i];
        if (node.role == .system and i < (checkpoint orelse 0)) continue;
        const failed = if (by_source[i]) |item| item.message.stopReason == .@"error" or item.message.stopReason == .aborted else false;
        try selected.append(a, .{ .source = i, .item = if (failed) null else by_source[i], .barrier = failed or node.kind == .compaction or node.role == .system });
    }
    const rows = selected.items;
    const point = try boundary(a, model, system.key != null, j, rows, keep, protect, cancel);
    const cut = point.physical;
    if (cut == 0 or cut >= rows.len) return error.NothingToCompact;
    var split = cut;
    if (!point.starts_turn) {
        while (split > 0 and !rows[split].starts()) split -= 1;
        if (!rows[split].starts()) split = cut;
    }
    var history: std.ArrayList(Entry) = .empty;
    var prefix: std.ArrayList(Entry) = .empty;
    for (rows[0..cut], 0..) |row, i| {
        const item = row.item orelse continue;
        try cancel.check();
        try (if (i < split) &history else &prefix).append(a, item);
        try files.observe(a, j, item);
    }
    if (history.items.len == 0 and prefix.items.len == 0) return error.NothingToCompact;
    try j.check();
    return .{ .model = model, .system = system, .firstKeptEntryId = nodes[rows[cut].source].id, .history = history.items, .prefix = prefix.items, .previous = previous, .previous_details = previous_details, .tokensBefore = try tokens(a, items, model, system, change), .details = try files.finish(a) };
}

// Both paths are strictly decreasing in physical index. Merge back to the
// deepest common row, with null denoting the virtual root.
fn common(index: *const records.Index, target: ?usize) ?usize {
    var left = index.leaf();
    var right = target;
    while (left != right) {
        if (left == null or right == null) return null;
        if (left.? > right.?) left = index.nodes.items[left.?].parent else right = index.nodes.items[right.?].parent;
    }
    return left;
}

/// Pi branch-summarization.ts:109-269. Work only from the source projection:
/// crossing an old checkpoint may include its summary, never its discarded raw input.
pub fn leaving(a: Allocator, j: *const Journal, items: []const msg.Entry, target: ?usize, cancel: *const os.Cancel) ![]const Entry {
    const ancestor = common(&j.index, target);
    var visible: Visible = .{};
    var selected: std.ArrayList(Entry) = .empty;
    for (items) |*item| {
        try cancel.check();
        const source = item.source orelse return error.MissingSource;
        if (ancestor != null and source <= ancestor.?) continue;
        if (visible.accept(item)) try selected.append(a, item);
    }
    return selected.items;
}

pub fn branchFiles(a: Allocator, j: *const Journal, items: []const Entry, start: usize, cancel: *const os.Cancel) !Details {
    var files: Files = .{};
    for (items, 0..) |item, i| {
        try cancel.check();
        const role = item.message.role;
        if (role == .branchSummary or role == .compactionSummary) {
            var row = std.heap.ArenaAllocator.init(j.gpa);
            defer row.deinit();
            try files.prior(a, try j.index.nodes.items[item.source.?].read(row.allocator(), j.source()));
        } else if (i >= start) try files.observe(a, j, item);
    }
    return files.finish(a);
}

test "usage is anchored to original rows after edits; UTF-16, tools and images are estimated" {
    const t = std.testing;
    const model: Model = .{ .id = "m" };
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    _ = try history.append(t.allocator, .{ .role = .assistant, .provider = "local", .model = "m", .usage = .{ .totalTokens = 9000 }, .stopReason = .stop, .content = &.{.{ .text = "🌙🌙a" }} });
    history.entries.items[0].source = 9;
    _ = try history.append(t.allocator, .{ .role = .user, .content = &.{.{ .image = .{ .data = "unused", .mimeType = "image/png" } }} });
    const items = history.entries.items;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const system: System = .{ .tokens = 19 };
    try t.expectEqual(10200, try tokens(a, items, model, system, 8));
    try t.expectEqual(1221, try tokens(a, items, model, .{ .tokens = 19, .key = 1 }, 8));
    try t.expectEqual(1221, try tokens(a, items, model, system, 10));
    try t.expectEqual(1221, try tokens(a, items, .{ .id = "different" }, system, null));
    try t.expectEqual(28, try tokens(a, items, .{ .id = "different", .images = .blocked }, system, null));
    try t.expect(try systemTokens(pool.allocator(), "hi", &.{.{ .name = "read", .description = "read", .parameters = .{ .bytes = "{}" } }}) > 1);
}
