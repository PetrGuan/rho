//! Explicit, local span handles. No ambient parent, strings, callbacks or I/O.
//! Semantics adapted from Pi packages/telemetry and ai/src/telemetry.ts (MIT, Earendil Inc.).
const std = @import("std");
const root = @import("root");
const os = @import("platform.zig");
const rt = @import("runtime.zig");
const msg = @import("protocol/message.zig");

pub const Kind = enum { run, setup, request, summary, warm, poll, tool };
pub const Status = enum {
    ok,
    stop,
    length,
    toolUse,
    @"error",
    aborted,
    pending,
    deferred,

    pub fn outcome(answer: anyerror!msg.Message, cancelled: bool) Status {
        const m = answer catch |err| return if (err == error.Aborted) .aborted else .@"error";
        if (cancelled) return .aborted;
        return switch (m.stopReason orelse .@"error") {
            inline else => |reason| @field(Status, @tagName(reason)),
        };
    }
};

pub const Meter = struct { input: u64, output: u64, cacheRead: u64, cacheWrite: u64, total: u64, cost: ?f64 };
pub const Record = struct {
    id: usize,
    parent: usize,
    kind: Kind,
    startedMs: i64,
    firstMs: ?i64 = null,
    durationMs: ?i64 = null,
    status: ?Status = null,
    uncertain: bool = false,
    meter: ?Meter = null,
};
pub const Block = struct { span: usize, index: usize, kind: enum { text, thinking, tool_call }, chars: usize };
pub const Snapshot = struct { spans: []Record, blocks: []Block, dropped: usize };

/// Borrow both buffers exclusively. Keep the recorder at a stable address through the last join.
pub const Memory = struct {
    gate: rt.Gate = .{},
    spans: std.ArrayList(Record),
    blocks: std.ArrayList(Block),
    dropped: usize = 0,

    pub fn init(spans: []Record, blocks: []Block) Memory {
        return .{ .spans = .initBuffer(spans), .blocks = .initBuffer(blocks) };
    }
    pub fn deinit(self: *Memory) void {
        self.gate.deinit();
    }
    pub fn context(self: *Memory) Span {
        if (omitted) return .{};
        return .{ .memory = self };
    }
    /// Detached copy into separate caller storage. Never invoke an allocator under the gate.
    pub fn snapshot(self: *Memory, spans: []Record, blocks: []Block) !Snapshot {
        self.gate.lock();
        defer self.gate.unlock();
        const n = self.spans.items.len;
        const m = self.blocks.items.len;
        if (spans.len < n or blocks.len < m) return error.NoSpaceLeft;
        @memcpy(spans[0..n], self.spans.items);
        @memcpy(blocks[0..m], self.blocks.items);
        return .{ .spans = spans[0..n], .blocks = blocks[0..m], .dropped = self.dropped };
    }
};

const omitted = @hasDecl(root, "omit_telemetry") and root.omit_telemetry;

// Leave no recorder pointer or span ID in every job of a build without a consumer.
pub const Span = struct {
    memory: if (omitted) void else ?*Memory = if (omitted) {} else null,
    id: if (omitted) u0 else usize = 0,

    fn recorder(self: Span) ?*Memory {
        return if (omitted) null else self.memory;
    }
    pub fn active(self: Span) bool {
        return self.recorder() != null and self.id != 0;
    }
    pub fn start(self: Span, kind: Kind) Span {
        if (omitted) return .{};
        const m = self.recorder() orelse return .{};
        m.gate.lock();
        defer m.gate.unlock();
        if (self.id != 0 and self.open(m) == null) return .{};
        const id = m.spans.items.len + 1;
        m.spans.appendBounded(.{ .id = id, .parent = self.id, .kind = kind, .startedMs = os.nowMs(.MONOTONIC) }) catch {
            m.dropped +|= 1;
            return .{};
        };
        return .{ .memory = m, .id = id };
    }
    fn open(self: Span, m: *Memory) ?*Record {
        if (self.id == 0 or self.id > m.spans.items.len) return null;
        const r = &m.spans.items[self.id - 1];
        return if (r.status == null) r else null;
    }
    pub fn first(self: Span) void {
        const m = self.recorder() orelse return;
        m.gate.lock();
        defer m.gate.unlock();
        const r = self.open(m) orelse return;
        if (r.firstMs == null) r.firstMs = @max(0, os.nowMs(.MONOTONIC) -| r.startedMs);
    }
    pub fn block(self: Span, index: usize, kind: @FieldType(Block, "kind"), text: []const u8) void {
        const m = self.recorder() orelse return;
        // Do not scan a large block for a full or status-only recorder.
        {
            m.gate.lock();
            defer m.gate.unlock();
            _ = self.open(m) orelse return;
            if (m.blocks.items.len == m.blocks.capacity) {
                m.dropped +|= 1;
                return;
            }
        }
        const chars = std.unicode.calcUtf16LeLen(text) catch return;
        m.gate.lock();
        defer m.gate.unlock();
        _ = self.open(m) orelse return;
        m.blocks.appendBounded(.{ .span = self.id, .index = index, .kind = kind, .chars = chars }) catch {
            m.dropped +|= 1;
        };
    }
    pub fn end(self: Span, status: Status) void {
        self.result(status, null, false);
    }
    pub fn result(self: Span, status: Status, usage: ?msg.Usage, uncertain: bool) void {
        const m = self.recorder() orelse return;
        m.gate.lock();
        defer m.gate.unlock();
        const r = self.open(m) orelse return;
        r.durationMs = @max(r.firstMs orelse 0, os.nowMs(.MONOTONIC) -| r.startedMs);
        r.status = status;
        r.uncertain = uncertain;
        if (r.kind == .poll and (status == .pending or status == .deferred)) return;
        const u = usage orelse return;
        const cost = if (u.cost) |c| c.checked() else null;
        r.meter = .{ .input = u.input, .output = u.output, .cacheRead = u.cacheRead, .cacheWrite = u.cacheWrite, .total = u.meteredTokens(), .cost = if (!uncertain and cost != null) cost.?.total else null };
    }
};

test "polls settle once, pending charges stay out, detached snapshots cannot rewrite a trace" {
    const t = std.testing;
    var spans: [4]Record = undefined;
    var blocks: [1]Block = undefined;
    var memory = Memory.init(&spans, &blocks);
    defer memory.deinit();
    const usage = msg.Usage{ .input = 5, .output = 1, .cost = .{ .total = 2 } };
    for ([_]Status{ .pending, .deferred, .stop }) |status| {
        const poll = memory.context().start(.poll);
        poll.result(status, usage, false);
        poll.result(.@"error", usage, false);
        poll.first();
        poll.block(0, .text, "late");
        try t.expect(!poll.start(.tool).active());
    }
    const request = memory.context().start(.request);
    request.first();
    request.block(0, .text, "月😺");
    request.block(1, .thinking, "full");
    request.result(.@"error", usage, true);
    try t.expect(!memory.context().start(.run).active());
    var out: [4]Record = undefined;
    var parts: [1]Block = undefined;
    try t.expectError(error.NoSpaceLeft, memory.snapshot(&out, &.{}));
    const copy = try memory.snapshot(&out, &parts);
    copy.spans[2].meter.?.cost = 100;
    copy.blocks[0].chars = 0;
    const snap = try memory.snapshot(&out, &parts);
    try t.expectEqual(2, snap.dropped);
    try t.expectEqual(3, snap.blocks[0].chars);
    for (snap.spans[0..3], [_]Status{ .pending, .deferred, .stop }) |r, status| {
        try t.expectEqual(status, r.status.?);
        try t.expect(r.firstMs == null and r.durationMs != null);
        try t.expectEqual(status == .stop, r.meter != null);
    }
    try t.expectEqual(2, snap.spans[2].meter.?.cost.?);
    try t.expectEqual(6, snap.spans[2].meter.?.total);
    try t.expect(snap.spans[3].uncertain and snap.spans[3].meter.?.cost == null);
}
