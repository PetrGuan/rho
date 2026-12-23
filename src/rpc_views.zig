//! RPC snapshots. Copy expandable tables under the commit lock; entry arenas remain
//! immutable until the command owner installs another session.
const std = @import("std");
const Session = @import("session.zig").Session;
const Output = @import("modes.zig").Output;
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const Journal = @import("store/journal.zig").Journal;
const branch = @import("store/branch.zig");
const cli = @import("cli.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn messages(a: Allocator, s: *Session) ![]const msg.Entry {
    s.commits.lock();
    defer s.commits.unlock();
    return s.history.snapshot(a);
}

pub fn last(a: Allocator, s: *Session) !?Bytes {
    var cursor = std.mem.reverseIterator(try messages(a, s));
    while (cursor.next()) |entry| {
        const m = entry.message;
        if (m.role != .assistant) continue;
        var all: std.ArrayList(u8) = .empty;
        for (m.content) |part| if (part.visibleText()) |visible| {
            try all.appendSlice(a, visible);
        };
        const text = try cli.trimPipe(all.items);
        if (text.len != 0) return text;
        if (m.stopReason == .stop) break;
    }
    return null;
}

fn memoryId(a: Allocator, out: *const Output, item: msg.Entry, number: usize) !Bytes {
    return item.memoryId(a, out.id, number);
}

fn ordinal(out: *const Output, id: Bytes) !usize {
    if (id.len <= 33 or id[32] != '-' or id[33] == '0') return error.EntryNotFound;
    const tail = id[33..];
    for (tail) |digit| if (!std.ascii.isDigit(digit)) return error.EntryNotFound;
    const n = std.fmt.parseInt(usize, tail, 10) catch return error.EntryNotFound;
    const items = out.session.history.entries.items;
    if (n == 0 or n > items.len) return error.EntryNotFound;
    const origin = items[n - 1].memory_origin orelse out.id;
    if (!std.mem.eql(u8, id[0..32], &origin)) return error.EntryNotFound;
    return n;
}

pub fn currentId(a: Allocator, out: *const Output) !Bytes {
    if (out.session.journal) |j| {
        if (j.file == null) return error.UnsavedSession;
        const i = j.index.leaf() orelse return error.NoCurrentEntry;
        return j.index.nodes.items[i].id;
    }
    const items = out.session.history.entries.items;
    if (items.len == 0) return error.NoCurrentEntry;
    return memoryId(a, out, items[items.len - 1], items.len);
}

fn userText(a: Allocator, m: msg.Message) !Bytes {
    var text: std.ArrayList(u8) = .empty;
    for (m.content) |part| if (part == .text) try text.appendSlice(a, part.text);
    return text.items;
}

pub fn memoryFork(a: Allocator, out: *const Output, selection: branch.Selection, history: *msg.History) !branch.Result {
    const s = out.session;
    var n = try ordinal(out, selection.entryId);
    const items = s.history.entries.items;
    var result: branch.Result = .{};
    if (selection.position == .before) {
        n -= 1;
        const user = items[n].message;
        if (user.role != .user) return error.ExpectedUserMessage;
        result.text = try userText(a, user);
    } else if (n < items.len and items[n].message.role == .toolResult) return error.IncompleteSessionTurn;
    var pending: usize = 0;
    var checkpoint: ?usize = null;
    for (items[0..n]) |item| {
        const m = item.message;
        if (m.stopReason == .toolUse) for (m.content) |b| {
            if (b == .call) pending += 1;
        };
        if (m.role == .toolResult) pending -|= 1;
        _ = try history.append(s.gpa, m);
        const at = history.entries.items.len - 1;
        const copied = &history.entries.items[at];
        copied.memory_origin = item.memory_origin orelse out.id;
        copied.source = at;
        copied.memory = item.memory;
        switch (item.memory) {
            .none => {},
            .omit => |target| {
                if (target >= at) return error.MissingSource;
                // A fork can end between the assistant omission and its result omissions.
                if (items[target].message.role == .assistant) {
                    for (try @import("retry.zig").targets(a, history.entries.items, target)) |i| history.hide(i);
                } else history.hide(target);
                history.hide(at);
            },
            .cache_warm, .route_state => history.hide(at),
            .model_change, .thinking_level_change => {
                history.hide(at);
                history.selection = at;
            },
            .keep => |first| {
                if (first >= at) return error.MissingSource;
                checkpoint = at;
            },
        }
    }
    if (pending != 0) return error.IncompleteSessionTurn;
    if (checkpoint) |i| history.applyCheckpoint(i);
    history.invalidateSystem(@min(n, s.history.system_floor));
    return result;
}

pub const ForkMessage = struct { entryId: Bytes, text: Bytes };
pub fn forkMessages(a: Allocator, out: *Output, running: bool) ![]const ForkMessage {
    const s = out.session;
    var list: std.ArrayList(ForkMessage) = .empty;
    var used: usize = 0;
    s.commits.lock();
    defer s.commits.unlock();
    if (s.publishing) return error.Busy;
    // The command owner also has to process abort. Bound work before reading the first row.
    const live_limit = 1024 * 1024;
    if (s.journal) |j| {
        if (running) {
            var remaining: usize = live_limit;
            var rows: usize = 0;
            for (j.index.nodes.items) |node| {
                if (node.role != .user) continue;
                if (node.len > remaining or rows == limits.max.events) return error.Busy;
                remaining -= node.len;
                rows += 1;
            }
        }
        try j.check();
        for (j.index.nodes.items) |node| {
            if (node.role != .user) continue;
            var pool = std.heap.ArenaAllocator.init(s.gpa);
            defer pool.deinit();
            const row = try node.read(pool.allocator(), j.source());
            const text = try branch.userText(pool.allocator(), row) orelse return error.InvalidSessionRecord;
            if (text.len == 0) continue;
            try limits.check(used, node.id.len + text.len, limits.max.history);
            used += node.id.len + text.len;
            try list.append(a, .{ .entryId = node.id, .text = try a.dupe(u8, text) });
        }
        try j.check();
    } else {
        if (running and s.history.bytes > live_limit) return error.Busy;
        for (s.history.entries.items, 1..) |item, n| {
            if (item.message.role != .user) continue;
            const text = try userText(a, item.message);
            if (text.len == 0) continue;
            const id = try memoryId(a, out, item, n);
            try limits.check(used, id.len + text.len, limits.max.history);
            used += id.len + text.len;
            try list.append(a, .{ .entryId = id, .text = text });
        }
    }
    return list.items;
}

pub fn entries(a: Allocator, out: *Output, since: ?Bytes) !Journal.Snapshot {
    const s = out.session;
    if (s.journal) |j| {
        s.commits.lock();
        defer s.commits.unlock();
        if (s.publishing) return error.Busy;
        return j.entriesSince(a, since);
    }
    var start: usize = 0;
    const rows = blk: {
        s.commits.lock();
        defer s.commits.unlock();
        const items = s.history.entries.items;
        if (since) |id| start = try ordinal(out, id);
        break :blk try a.dupe(msg.Entry, items[start..]);
    };
    var leaf: std.json.Value = if (since) |id| .{ .string = id } else .null;
    const raw = try a.alloc(wire.Raw, rows.len);
    var total: usize = 0;
    for (rows, raw, start + 1..) |item, *dest, i| {
        const id = try memoryId(a, out, item, i);
        const data = if (item.memory != .none) blk: {
            s.commits.lock();
            defer s.commits.unlock();
            break :blk (try @import("store/memory.zig").change(a, s.history.entries.items, out.id, i - 1)).bytes;
        } else (try @import("store/memory.zig").message(a, item, id, leaf)).bytes;
        try limits.check(total, data.len, limits.max.history);
        total += data.len;
        dest.* = .{ .bytes = data };
        leaf = .{ .string = id };
    }
    return .{ .entries = raw, .leafId = leaf };
}

test "an empty memory delta needs space only for the cursor" {
    const t = std.testing;
    const Stub = struct {
        fn send(_: *anyopaque, _: @import("session.zig").Request, _: *@import("providers/chat.zig").Decoder) anyerror!?msg.Message {
            unreachable;
        }
    };
    var ctx: u8 = 0;
    var s: Session = .{ .gpa = t.allocator, .model = .{ .id = "m" }, .system = "", .cwd = "/", .provider = .{ .ctx = &ctx, .send = Stub.send } };
    defer s.deinit();
    for (0..1000) |_| _ = try s.history.append(t.allocator, .{ .role = .user });
    var out: Output = .{ .mode = .rpc, .session = &s, .listeners = &.{}, .id = @splat('a') };
    var bytes: [128]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    const result = try entries(fixed.allocator(), &out, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-1000");
    try t.expectEqual(0, result.entries.len);
}

pub const Model = struct { id: Bytes, provider: Bytes, api: enum { @"openai-completions", @"rho-virtual" } = .@"openai-completions" };

pub const State = struct {
    sessionId: Bytes,
    sessionName: ?Bytes,
    sessionFile: ?Bytes = null,
    model: ?Model,
    isStreaming: bool,
    isPreflighting: ?bool = null,
    isNavigating: ?bool = null,
    isReadingStats: ?bool = null,
    isExporting: ?bool = null,
    cacheWarming: ?struct { state: enum { inactive, scheduled, refreshing }, nextInMs: ?u32 = null } = null,
    isRetrying: ?bool = null,
    resourceReloadRequired: ?bool = null,
    autoRetryEnabled: ?bool = null,
    isCompacting: bool = false,
    autoCompactionEnabled: bool = false,
    messageCount: usize,
    pendingMessageCount: usize,
    thinkingLevel: Bytes,
    steeringMode: cli.QueueMode,
    followUpMode: cli.QueueMode,
};

pub fn state(a: Allocator, out: *Output, active: bool, preflight: bool) !State {
    const s = out.session;
    const pending = s.pendingCount();
    const waiting = s.isRetrying();
    s.commits.lock();
    defer s.commits.unlock();
    return .{
        .sessionId = out.sessionId(),
        .sessionName = s.title,
        .sessionFile = if (s.journal) |j| (if (j.file != null) try j.filePath(a) else null) else null,
        .model = if (s.model.id.len > 0) .{ .id = s.model.id, .provider = s.model.provider, .api = if (s.model.virtual) .@"rho-virtual" else .@"openai-completions" } else null,
        .isStreaming = active and !preflight,
        .isPreflighting = if (preflight) true else null,
        .isRetrying = if (waiting) true else null,
        .autoRetryEnabled = if (s.retry_policy.enabled) true else null,
        .autoCompactionEnabled = s.compaction.enabled,
        .resourceReloadRequired = if (out.ready()) null else true,
        .messageCount = s.history.count(),
        .pendingMessageCount = pending,
        .thinkingLevel = s.model.thinking,
        .steeringMode = if (s.steering.mode == .all) .all else .@"one-at-a-time",
        .followUpMode = if (s.follow_up.mode == .all) .all else .@"one-at-a-time",
    };
}
