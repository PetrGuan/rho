//! Transcript values never contain executable tool handles or mutable decoder state.
// Tool deltas follow Pi agent-loop.ts and ai/utils/transcript.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Image = struct { data: Bytes, mimeType: Bytes };
pub const ImageLimits = struct { maxWidth: u32 = 2000, maxHeight: u32 = 2000, maxBytes: u32 = 4608 * 1024 };
pub const Thought = struct {
    type: enum { thinking } = .thinking,
    thinking: Bytes,
    thinkingSignature: ?Bytes = null,
    redacted: ?bool = null,
};
pub const Call = struct {
    type: enum { toolCall } = .toolCall,
    id: Bytes,
    name: Bytes,
    arguments: wire.Raw,
    argumentsError: ?Bytes = null,
    thoughtSignature: ?Bytes = null,
    namespace: ?Bytes = null,
    customInputProperty: ?Bytes = null,
};

pub const Block = union(enum) {
    text: Bytes,
    signed_text: struct { text: Bytes, textSignature: Bytes },
    thinking: Thought,
    image: Image,
    call: Call,

    pub fn visibleText(b: Block) ?Bytes {
        return switch (b) {
            .text => |s| s,
            .signed_text => |part| part.text,
            else => null,
        };
    }
    pub fn jsonStringify(b: Block, w: *std.json.Stringify) !void {
        switch (b) {
            .text => |text| try w.write(.{ .type = .text, .text = text }),
            .signed_text => |part| try w.write(.{ .type = .text, .text = part.text, .textSignature = part.textSignature }),
            .thinking => |value| try w.write(value),
            .image => |img| try w.write(.{ .type = .image, .data = img.data, .mimeType = img.mimeType }),
            .call => |c| try w.write(c),
        }
    }
};

pub const Declaration = struct {
    name: Bytes,
    description: Bytes,
    parameters: wire.Raw,

    fn same(x: Declaration, y: Declaration) bool {
        return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.description, y.description) and std.mem.eql(u8, x.parameters.bytes, y.parameters.bytes);
    }
};
const Removed = struct { name: Bytes };

pub const ImageProjection = enum { enabled, text_only, blocked };
pub const Cost = @import("cost.zig").Cost;
pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
    totalTokens: u64 = 0,
    reasoning: ?u64 = null,
    imageOutput: ?u64 = null,
    cacheWrite1h: ?u64 = null,
    cost: ?Cost = null,
    overflowed: ?bool = null,
    contextIncomplete: ?bool = null,
    imageProjection: ?ImageProjection = null,
    contextKey: ?u64 = null,

    const categories = .{ "input", "output", "cacheRead", "cacheWrite", "totalTokens" };
    const splits = .{ "reasoning", "imageOutput", "cacheWrite1h" };

    pub fn parse(v: std.json.Value) !Usage {
        if (v != .object) return error.InvalidUsage;
        var totals: Usage = .{};
        inline for (categories) |key| @field(totals, key) = try wire.number(v, key) orelse 0;
        totals.reasoning = try wire.number(v, "reasoning");
        // Newly interpreted metadata cannot redirect --continue to a different log.
        inline for (.{ "imageOutput", "cacheWrite1h" }) |key| @field(totals, key) = wire.number(v, key) catch return error.InvalidUsageSplit;
        if (wire.field(v, "cost")) |cost| totals.cost = Cost.parse(cost);
        totals.contextKey = try wire.number(v, "contextKey");
        inline for (.{ "overflowed", "contextIncomplete" }) |key| {
            if (wire.field(v, key)) |flag| {
                if (flag != .bool) return error.InvalidUsage;
                @field(totals, key) = flag.bool;
            }
        }
        if (try wire.str(v, "imageProjection")) |mode| totals.imageProjection = std.meta.stringToEnum(ImageProjection, mode);
        // Older logs sometimes promoted one-sided reports to an apparent total.
        if (totals.totalTokens == 0 and (try wire.number(v, "input") == null or try wire.number(v, "output") == null)) totals.contextIncomplete = true;
        if (totals.contextIncomplete == null and totals.ambiguousTotal()) totals.contextIncomplete = true;
        return totals;
    }

    pub fn ambiguousTotal(self: Usage) bool {
        const prompt = self.input +| self.cacheRead +| self.cacheWrite;
        if (self.totalTokens == 0) return (prompt == 0) != (self.output == 0);
        return (prompt == 0 and self.output == self.totalTokens) or (self.output == 0 and prompt == self.totalTokens);
    }

    // A summary may combine total-only reports with category-only reports.
    pub fn meteredTokens(self: Usage) u64 {
        return @max(self.totalTokens, self.input +| self.output +| self.cacheRead +| self.cacheWrite);
    }

    // Tokens on disk must round-trip through JSON's signed integer representation.
    fn sum(x: u64, y: u64, overflow: *?bool) u64 {
        const cap = std.math.maxInt(i64);
        if (x > cap or y > cap - x) {
            overflow.* = true;
            return cap;
        }
        return x + y;
    }
    pub fn combine(left: ?Usage, right: ?Usage) ?Usage {
        if (left == null and right == null) return null;
        const x = left orelse Usage{};
        const y = right orelse Usage{};
        var total: Usage = .{ .overflowed = if ((x.overflowed orelse false) or (y.overflowed orelse false)) true else null };
        if (x.contextIncomplete != null or y.contextIncomplete != null) total.contextIncomplete = (x.contextIncomplete orelse false) or (y.contextIncomplete orelse false);
        if (left == null or right == null) {
            total.imageProjection = x.imageProjection orelse y.imageProjection;
            total.contextKey = x.contextKey orelse y.contextKey;
            if (x.cost orelse y.cost) |cost| total.cost = cost.checked();
        } else if (x.cost != null and y.cost != null) {
            total.cost = x.cost.?.combine(y.cost.?);
        }
        inline for (categories) |key| @field(total, key) = sum(@field(x, key), @field(y, key), &total.overflowed);
        if (left != null and right != null) total.totalTokens = sum(x.meteredTokens(), y.meteredTokens(), &total.overflowed);
        inline for (splits) |key| {
            const l = @field(x, key);
            const r = @field(y, key);
            if (l != null or r != null) @field(total, key) = sum(l orelse 0, r orelse 0, &total.overflowed);
        }
        return total;
    }
};
test "usage splits stay optional and an unknown price never becomes a known zero" {
    const t = std.testing;
    const left = Usage{ .input = 4, .output = 3, .totalTokens = 7, .reasoning = 0, .cost = .{ .total = 6, .totalFromProvider = true } };
    const right = Usage{ .cacheWrite = 2, .totalTokens = 2, .cacheWrite1h = 2, .cost = .{ .total = 1 } };
    const both = Usage.combine(left, right).?;
    try t.expectEqual(9, both.totalTokens);
    try t.expectEqual(0, both.reasoning.?);
    try t.expectEqual(2, both.cacheWrite1h.?);
    try t.expect(both.imageOutput == null);
    try t.expectEqual(7, both.cost.?.total);
    try t.expect(both.cost.?.totalFromProvider == false);
    try t.expect(Usage.combine(left, .{ .input = 1 }).?.cost == null);
    try t.expect(Usage.combine(null, left).?.cost.?.totalFromProvider == true);
    const mixed = Usage.combine(.{ .totalTokens = 100 }, .{ .input = 10, .output = 4 }).?;
    try t.expectEqual(114, mixed.totalTokens);
    try t.expectEqual(114, mixed.meteredTokens());
}

pub const ProviderId = enum { local, openai };
/// Host-only recipients may appear in a log without becoming selectable CLI providers.
pub const SavedProvider = enum { local, openai, @"github-copilot" };
pub const Thinking = enum { off, minimal, low, medium, high, xhigh, max };

pub fn validModel(id: Bytes) bool {
    if (id.len == 0 or id.len > 4096) return false;
    for (id) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

pub const Stop = enum { pending, stop, toolUse, length, aborted, @"error" };
pub const Role = enum { system, user, assistant, toolResult, custom, compactionSummary, branchSummary };

pub const Message = struct {
    role: Role,
    content: []const Block = &.{},
    timestamp: i64 = 0,
    toolsAdded: ?[]const Declaration = null,
    toolsRemoved: ?[]const Removed = null,
    toolCallId: ?Bytes = null,
    toolName: ?Bytes = null,
    isError: ?bool = null,
    details: ?wire.Raw = null,
    durationMs: ?i64 = null,
    usage: ?Usage = null,
    stopReason: ?Stop = null,
    rawStopReason: ?Bytes = null,
    model: ?Bytes = null,
    provider: ?Bytes = null,
    api: ?Bytes = null,
    responseId: ?Bytes = null,
    responseModel: ?Bytes = null,
    reasoningPrefix: ?Bytes = null,
    requestOutcomeUnknown: ?bool = null,
    thinkingLevel: ?Bytes = null,
    providerThinkingLevel: ?Bytes = null,
    errorMessage: ?Bytes = null,
    summary: ?Bytes = null,
    tokensBefore: ?u64 = null,
    fromId: ?Bytes = null,

    pub fn hasImages(m: Message) bool {
        for (m.content) |part| if (part == .image) return true;
        return false;
    }
    pub fn text(a: Allocator, role: Role, bytes: Bytes) !Message {
        return .{ .role = role, .content = try a.dupe(Block, &.{.{ .text = bytes }}) };
    }

    /// Promote borrowed request data into the recipient's arena, including all nested strings.
    pub fn owned(m: Message, a: Allocator) !Message {
        var copy = m;
        inline for (.{ "toolCallId", "toolName", "rawStopReason", "provider", "model", "api", "responseId", "responseModel", "reasoningPrefix", "thinkingLevel", "providerThinkingLevel", "errorMessage", "summary", "fromId" }) |key| {
            if (@field(m, key)) |v| @field(copy, key) = try a.dupe(u8, v);
        }
        if (m.details) |v| copy.details = .{ .bytes = try a.dupe(u8, v.bytes) };
        const blocks = try a.dupe(Block, m.content);
        for (blocks) |*block| switch (block.*) {
            .text => |*v| v.* = try a.dupe(u8, v.*),
            .signed_text => |*part| {
                part.text = try a.dupe(u8, part.text);
                part.textSignature = try a.dupe(u8, part.textSignature);
            },
            .thinking => |*part| {
                part.thinking = try a.dupe(u8, part.thinking);
                if (part.thinkingSignature) |signature| part.thinkingSignature = try a.dupe(u8, signature);
            },
            .image => |*img| {
                img.data = try a.dupe(u8, img.data);
                img.mimeType = try a.dupe(u8, img.mimeType);
            },
            .call => |*c| {
                c.id = try a.dupe(u8, c.id);
                c.name = try a.dupe(u8, c.name);
                c.arguments.bytes = try a.dupe(u8, c.arguments.bytes);
                if (c.argumentsError) |err| c.argumentsError = try a.dupe(u8, err);
                if (c.thoughtSignature) |signature| c.thoughtSignature = try a.dupe(u8, signature);
                if (c.namespace) |name| c.namespace = try a.dupe(u8, name);
                if (c.customInputProperty) |key| c.customInputProperty = try a.dupe(u8, key);
            },
        };
        copy.content = blocks;
        if (m.toolsAdded) |items| {
            const defs = try a.dupe(Declaration, items);
            for (defs) |*d| {
                d.name = try a.dupe(u8, d.name);
                d.description = try a.dupe(u8, d.description);
                d.parameters.bytes = try a.dupe(u8, d.parameters.bytes);
            }
            copy.toolsAdded = defs;
        }
        if (m.toolsRemoved) |items| {
            const removed = try a.dupe(Removed, items);
            for (removed) |*d| d.name = try a.dupe(u8, d.name);
            copy.toolsRemoved = removed;
        }
        return copy;
    }
};

/// An entry owns its allocations. Messages returned by value survive table growth, not reset.
pub const Entry = struct {
    pool: std.heap.ArenaAllocator,
    message: Message,
    // Index of the original log row, never that of a later context edit.
    source: ?usize = null,
    // A memory fork keeps the IDs of its inherited prefix, not IDs of discarded siblings.
    memory_origin: ?[32]u8 = null,
    // Retain owned data through the session for in-flight snapshots and raw memory cursors.
    hidden: bool = false,
    memory: union(enum) { none, omit: usize, keep: usize, cache_warm, route_state, model_change, thinking_level_change } = .none,
    detached_result: bool = false,
    pub fn memoryId(self: Entry, a: Allocator, session: [32]u8, number: usize) !Bytes {
        const origin = self.memory_origin orelse session;
        return a.print("{s}-{d}", .{ &origin, number });
    }
    pub fn ownedSize(gpa: Allocator, m: Message) !usize {
        const item = try init(gpa, m);
        defer item.pool.deinit();
        const size = @sizeOf(Entry) + item.pool.queryCapacity();
        if (size > limits.max.record) return error.HistoryLimitExceeded;
        return size;
    }
    pub fn init(gpa: Allocator, m: Message) !Entry {
        try limits.check(0, m.content.len, limits.max.blocks);
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        if (m.role == .toolResult and m.content.len == 1 and m.content[0] == .text) {
            // Keep the built-in result in one allocation, matching the reservation below.
            const size = resultSize(m.toolCallId orelse "", m.toolName orelse "", m.content[0].text.len, if (m.details) |d| d.bytes.len else 0);
            const a = pool.allocator();
            a.free(try a.alloc(u8, size));
        }
        const value = try m.owned(pool.allocator());
        return .{ .message = value, .pool = pool };
    }
    pub fn jsonStringify(self: Entry, w: *std.json.Stringify) !void {
        const m = self.message;
        switch (m.role) {
            .compactionSummary => try w.write(.{ .role = m.role, .summary = m.summary, .tokensBefore = m.tokensBefore, .timestamp = m.timestamp }),
            .branchSummary => try w.write(.{ .role = m.role, .summary = m.summary, .fromId = if (m.fromId) |id| std.json.Value{ .string = id } else std.json.Value.null, .timestamp = m.timestamp }),
            else => try w.write(m),
        }
    }
};

fn resultSize(id: Bytes, name: Bytes, text: usize, details: usize) usize {
    return id.len + name.len + text + details + @sizeOf(Block) + @alignOf(Block);
}

pub const History = struct {
    entries: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,
    excluded: usize = 0,
    checkpoint: ?usize = null,
    selection: ?usize = null,
    // A fork rebuilds this from its own prefix. Hiding messages does not remove provenance.
    first_openai: ?usize = null,
    system_floor: usize = 0,

    // A memory fork before a reload must not revive a superseded authority snapshot.
    pub fn invalidateSystem(self: *History, end: usize) void {
        for (self.entries.items[self.system_floor..end], self.system_floor..) |item, i| {
            if (item.message.role == .system) self.hide(i);
        }
        self.system_floor = end;
    }

    /// Like transcript.Turns: a truncated call's error result remains raw, not projected.
    pub const Retained = struct {
        truncated: bool = false,
        pub fn accept(self: *Retained, entry: Entry) bool {
            if (entry.message.role == .assistant) self.truncated = entry.message.stopReason == .length;
            // A detached result belongs to a different assistant removed by a context edit.
            if (entry.message.role == .toolResult and self.truncated and !entry.detached_result) return false;
            return !entry.hidden and entry.memory != .keep and entry.message.role != .system;
        }
    };
    /// Memory checkpoints preserve physical ordinals. Rebuild live system/tool declarations next turn.
    pub fn applyCheckpoint(self: *History, index: usize) void {
        const first = self.entries.items[index].memory.keep;
        var retained: Retained = .{};
        for (self.entries.items[0..index], 0..) |entry, i| {
            if (i < first or !retained.accept(entry)) self.hide(i);
        }
        self.checkpoint = index;
    }
    pub fn hide(self: *History, index: usize) void {
        if (self.entries.items[index].hidden) return;
        self.entries.items[index].hidden = true;
        self.excluded += 1;
    }
    pub fn count(self: *const History) usize {
        return self.entries.items.len - self.excluded;
    }
    pub fn lastRole(self: *const History) ?Role {
        var cursor = std.mem.reverseIterator(self.entries.items);
        while (cursor.next()) |item| if (!item.hidden and item.memory != .keep and item.message.role != .system) return item.message.role;
        return if (self.checkpoint != null) .compactionSummary else null;
    }
    pub fn visible(self: *const History, a: Allocator) ![]const Entry {
        if (self.checkpoint == null) {
            // An unchanged memory selection is just a hidden prefix, not a reason to copy every turn.
            const items = self.entries.items;
            for (items[0..self.excluded]) |e| {
                if (!e.hidden) return self.snapshot(a);
            }
            return items[self.excluded..];
        }
        return self.snapshot(a);
    }
    pub fn snapshot(self: *const History, a: Allocator) ![]const Entry {
        if (self.excluded == 0 and self.checkpoint == null) return a.dupe(Entry, self.entries.items);
        const result = try a.alloc(Entry, self.count());
        var n: usize = 0;
        if (self.checkpoint) |i| {
            result[0] = self.entries.items[i];
            n = 1;
        }
        for (self.entries.items) |item| if (!item.hidden and item.memory != .keep) {
            result[n] = item;
            n += 1;
        };
        return result;
    }

    pub fn append(self: *History, gpa: Allocator, m: Message) !Message {
        var item = try Entry.init(gpa, m);
        errdefer item.pool.deinit();
        const cost = item.pool.queryCapacity() + @sizeOf(Entry);
        try limits.check(0, cost, limits.max.record);
        try limits.check(self.bytes, cost, limits.max.history);
        try self.entries.append(gpa, item);
        if (self.first_openai == null and std.mem.eql(u8, m.provider orelse "", "openai")) self.first_openai = self.entries.items.len - 1;
        self.bytes += cost;
        return item.message;
    }
    /// Bound the entire batch before dispatch. The owner appends only its results until turn_end.
    pub fn checkResults(self: *const History, assistant: Message) !void {
        _ = try self.resultRoom(assistant);
    }
    pub fn resultRoom(self: *const History, assistant: Message) !usize {
        if (assistant.stopReason != .toolUse and assistant.stopReason != .length) return 0;
        var used = self.bytes;
        for (assistant.content) |b| {
            if (b != .call) continue;
            const c = b.call;
            // 50 KiB window plus notices; truncation details can JSON-escape every byte.
            const details: usize = if (std.mem.eql(u8, c.name, "edit")) limits.max.diff else if (std.mem.eql(u8, c.name, "bash") or std.mem.eql(u8, c.name, "grep") or std.mem.eql(u8, c.name, "find") or std.mem.eql(u8, c.name, "ls")) 320 * 1024 else 0;
            const payload = if (c.argumentsError) |why| resultSize(c.id, c.name, @max(why.len, "Operation aborted".len), 0) else resultSize(c.id, c.name, 64 * 1024, details);
            // Zig 0.17.1 ArenaAllocator grows the first node by 50%. Include bookkeeping/padding.
            const cost = payload + payload / 2 + 128 + @sizeOf(Entry);
            if (payload > limits.max.record / 6 or cost > limits.max.history - used) return error.ToolResultsExceedHistoryBudget;
            used += cost;
        }
        return limits.max.history - used;
    }

    pub fn undoAppend(self: *History) void {
        const last = self.entries.pop().?;
        if (self.first_openai == self.entries.items.len) self.first_openai = null;
        self.bytes -= last.pool.queryCapacity() + @sizeOf(Entry);
        last.pool.deinit();
    }

    pub fn deinit(self: *History, gpa: Allocator) void {
        for (self.entries.items) |e| e.pool.deinit();
        self.entries.deinit(gpa);
        self.* = .{};
    }
};

test "reservation includes escaped shell details and the capacity of the promoted arena" {
    const t = std.testing;
    const call: Call = .{ .id = "abc", .name = "bash", .arguments = .{ .bytes = "{}" } };
    const payload = resultSize(call.id, call.name, 64 * 1024, 320 * 1024);
    const reserve = payload + payload / 2 + 128 + @sizeOf(Entry);
    var history: History = .{ .bytes = limits.max.history - reserve };
    defer history.deinit(t.allocator);
    const one: Block = .{ .call = call };
    var truncated = one;
    truncated.call.argumentsError = "output truncated";
    const near_limit: History = .{ .bytes = limits.max.history - 4096 };
    try near_limit.checkResults(.{ .role = .assistant, .stopReason = .length, .content = &.{truncated} });
    try t.expectError(error.ToolResultsExceedHistoryBudget, history.checkResults(.{ .role = .assistant, .stopReason = .toolUse, .content = &.{ one, one } }));
    try history.checkResults(.{ .role = .assistant, .stopReason = .toolUse, .content = &.{one} });
    const text: [64 * 1024]u8 = @splat('x');
    const details: [320 * 1024]u8 = @splat('0');
    _ = try history.append(t.allocator, .{ .role = .toolResult, .toolName = call.name, .toolCallId = call.id, .content = &.{.{ .text = &text }}, .details = .{ .bytes = &details } });
}

fn find(list: []const Declaration, name: Bytes) ?usize {
    for (list, 0..) |d, i| if (std.mem.eql(u8, d.name, name)) return i;
    return null;
}

fn apply(arena: Allocator, list: *std.ArrayList(Declaration), m: Message) !void {
    if (m.role != .system) return;
    for (m.toolsRemoved orelse &.{}) |tool| {
        if (find(list.items, tool.name)) |i| _ = list.orderedRemove(i);
    }
    for (m.toolsAdded orelse &.{}) |tool| {
        if (find(list.items, tool.name)) |i| list.items[i] = tool else try list.append(arena, tool);
    }
}

/// Reconstruct the provider-visible tool set from immutable entries, not the executable registry.
pub fn replay(arena: Allocator, history: []const Entry) !std.ArrayList(Declaration) {
    var active: std.ArrayList(Declaration) = .empty;
    for (history) |e| if (!e.hidden) try apply(arena, &active, e.message);
    return active;
}

/// Fold the delta into the last pending system message or insert one before the user.
pub fn declare(arena: Allocator, history: []const Entry, pending: *std.ArrayList(Message), current: []const Declaration) !void {
    var active = try replay(arena, history);
    var last: ?usize = null;
    for (pending.items, 0..) |m, i| {
        if (m.role == .system) last = i;
    }
    for (pending.items, 0..) |m, i| {
        if (last != i) try apply(arena, &active, m);
    }
    var removed: std.ArrayList(Removed) = .empty;
    var added: std.ArrayList(Declaration) = .empty;
    for (active.items) |old| {
        if (find(current, old.name)) |i| if (current[i].same(old)) continue;
        try removed.append(arena, .{ .name = old.name });
    }
    for (current) |d| {
        if (find(active.items, d.name)) |i| if (active.items[i].same(d)) continue;
        try added.append(arena, d);
    }
    if (last == null) {
        if (added.items.len == 0 and removed.items.len == 0) return;
        try pending.insert(arena, 0, .{ .role = .system });
    }
    const target = &pending.items[last orelse 0];
    target.toolsAdded = if (added.items.len > 0) added.items else null;
    target.toolsRemoved = if (removed.items.len > 0) removed.items else null;
}

test "promote transient slices, rewrite the last system delta, replay replacement, no empty changes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var history: History = .{};
    defer history.deinit(t.allocator);
    var name = [_]u8{'a'};
    const first = try history.append(t.allocator, .{ .role = .system, .toolsAdded = &.{.{ .name = &name, .description = "old", .parameters = .{ .bytes = "{}" } }} });
    name[0] = 'b';
    for (0..64) |_| _ = try history.append(t.allocator, .{ .role = .user });
    try t.expectEqualStrings("a", first.toolsAdded.?[0].name);
    const wanted = [_]Declaration{.{ .name = "a", .description = "new", .parameters = .{ .bytes = "{\"type\":\"object\"}" } }};
    var pending: std.ArrayList(Message) = .empty;
    try pending.appendSlice(a, &.{ .{ .role = .system }, .{ .role = .system, .toolsRemoved = &.{.{ .name = "wrong" }} }, .{ .role = .user } });
    try declare(a, history.entries.items, &pending, &wanted);
    try t.expectEqual(3, pending.items.len);
    try t.expect(pending.items[0].toolsAdded == null);
    const replacement = pending.items[1];
    try t.expectEqualStrings("a", replacement.toolsRemoved.?[0].name);
    _ = try history.append(t.allocator, replacement);
    try t.expectEqualDeep(@as([]const Declaration, &wanted), (try replay(a, history.entries.items)).items);
    pending.clearRetainingCapacity();
    try declare(a, history.entries.items, &pending, &wanted);
    try t.expectEqual(0, pending.items.len);
    try pending.append(a, .{ .role = .user });
    try declare(a, history.entries.items, &pending, &.{});
    try t.expectEqual(.system, pending.items[0].role);
    try t.expectEqualStrings("a", pending.items[0].toolsRemoved.?[0].name);
}
