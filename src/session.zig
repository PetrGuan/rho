//! One owner commits history. Other threads may enqueue, wait or request cancellation.
// Loop and continuation order: Pi packages/agent/src/{agent-loop,agent}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("platform.zig");
const rt = @import("runtime.zig");
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const chat = @import("providers/chat.zig");
const tools = @import("tools/runner.zig");
const Journal = @import("store/journal.zig").Journal;
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Request = struct { body: Bytes, credential: ?Bytes, cancel: *const os.Cancel };
pub const Provider = struct {
    ctx: *anyopaque,
    /// Borrow request data for the duration of this call. Null means finish the SSE stream.
    send: *const fn (*anyopaque, Request, *chat.Decoder) anyerror!?msg.Message,
    credential: ?*const fn (*anyopaque, Allocator, chat.Model) anyerror!?Bytes = null,
};
pub const Decision = enum { normal, end, again };
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    bind: ?*const fn (?*anyopaque, *Session) anyerror!void = null,
    prepareNext: ?*const fn (?*anyopaque, *Session) anyerror!void = null,
    transform: ?*const fn (?*anyopaque, Allocator, []const msg.Entry) anyerror![]const msg.Entry = null,
    finishTurn: ?*const fn (?*anyopaque, msg.Message, []const msg.Entry) anyerror!Decision = null,
};

pub const Queue = struct {
    mode: enum { one, all } = .one,
    items: std.ArrayList(msg.Entry) = .empty,
    bytes: usize = 0,
    claimed: usize = 0,

    fn available(self: *const Queue) []const msg.Entry {
        return self.items.items[self.claimed..];
    }
    fn drop(self: *Queue, item: msg.Entry) void {
        self.bytes -= item.pool.queryCapacity() + @sizeOf(msg.Entry);
        item.pool.deinit();
    }
    fn clearPending(self: *Queue) void {
        while (self.items.items.len > self.claimed) self.drop(self.items.pop().?);
    }
    fn clear(self: *Queue, gpa: Allocator) void {
        for (self.items.items) |item| item.pool.deinit();
        self.items.deinit(gpa);
        self.* = .{ .mode = self.mode };
    }
    fn add(self: *Queue, gpa: Allocator, m: msg.Message) !void {
        try limits.check(self.items.items.len, 1, limits.max.events);
        const item = try msg.Entry.init(gpa, m);
        errdefer item.pool.deinit();
        const bytes = item.pool.queryCapacity() + @sizeOf(msg.Entry);
        try limits.check(self.bytes, bytes, limits.max.queued_bytes);
        try self.items.append(gpa, item);
        self.bytes += bytes;
    }
    fn texts(self: *const Queue, a: Allocator) ![]const Bytes {
        const items = try a.alloc(Bytes, self.available().len);
        for (self.available(), items) |item, *dest| {
            dest.* = "";
            for (item.message.content) |part| if (part == .text) {
                dest.* = try a.dupe(u8, part.text);
                break;
            };
        }
        return items;
    }
    fn select(self: *const Queue, arena: Allocator, out: *std.ArrayList(msg.Message)) !void {
        const items = self.available();
        const n = if (self.mode == .all) items.len else @min(1, items.len);
        for (items[0..n]) |item| try out.append(arena, try item.message.owned(arena));
    }
};

pub const Session = struct {
    gpa: Allocator,
    cwd: Bytes,
    system: Bytes,
    model: chat.Model,
    provider: Provider,
    registry: []const tools.Tool = &.{tools.read},
    writes: ?*tools.WriteScope = null,
    hooks: Hooks = .{},
    tool_hooks: tools.Hooks = .{},
    sink: events.Sink = .{},
    progress: events.Progress = .{},
    history: msg.History = .{},
    journal: ?*Journal = null,
    title: ?Bytes = null,
    steering: Queue = .{},
    follow_up: Queue = .{},
    generation: u64 = 1,
    run_id: u64 = 0,
    gate: rt.Gate = .{},
    commits: rt.Gate = .{},
    active: bool = false,
    cancel: os.Cancel = .{},
    clock: rt.Clock = .{},

    /// Call when no other thread can start a new operation.
    pub fn deinit(self: *Session) void {
        self.abort();
        self.waitForIdle();
        self.history.deinit(self.gpa);
        self.steering.clear(self.gpa);
        self.follow_up.clear(self.gpa);
        self.commits.deinit();
        self.gate.deinit();
    }

    pub fn bind(self: *Session, sink: events.Sink) !void {
        if (self.busy()) return error.Busy;
        self.sink = sink;
        if (self.hooks.bind) |onBind| try onBind(self.hooks.ctx, self);
    }

    /// Binding can append context before the first turn. The subscriber sees the owned copy.
    pub fn appendStartup(self: *Session, content: []const msg.Block) !void {
        if (self.busy()) return error.Busy;
        const saved = try self.record(.{ .role = .custom, .content = content, .timestamp = os.nowMs(.REALTIME) });
        try self.sink.emit(.{ .type = .entry_appended, .entry = .{ .content = saved.content } });
    }

    pub fn reset(self: *Session) !void {
        var journal = if (self.journal) |j| try Journal.init(self.gpa, j.location, j.cwd, null) else null;
        defer if (journal) |*j| j.deinit();
        var history: msg.History = .{};
        defer history.deinit(self.gpa);
        try self.install(&history, if (journal) |*j| j else null);
    }

    /// Prepared values are exchanged, not copied. Caller disposes the outgoing values.
    pub fn install(self: *Session, history: *msg.History, journal: ?*Journal) !void {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.active) return error.Busy;
        const generation = try std.math.add(u64, self.generation, 1);
        if ((self.journal == null) != (journal == null)) return error.SessionModeMismatch;
        if (self.journal) |old| {
            try old.finish();
            std.mem.swap(Journal, old, journal.?);
        }
        self.generation = generation;
        self.title = if (self.journal) |j| j.saved.title else null;
        std.mem.swap(msg.History, &self.history, history);
        self.steering.clear(self.gpa);
        self.follow_up.clear(self.gpa);
    }

    pub fn abort(self: *Session) void {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.active) self.cancel.stop();
    }
    pub fn waitForIdle(self: *Session) void {
        self.gate.lock();
        defer self.gate.unlock();
        while (self.active) self.gate.wait();
    }
    pub fn busy(self: *Session) bool {
        self.gate.lock();
        defer self.gate.unlock();
        return self.active;
    }

    pub const Delivery = enum { steer, follow_up };
    /// Own queued data by entry, never use the displayed text as a key.
    pub fn queue(self: *Session, delivery: Delivery, input: msg.Message) !void {
        if (input.role != .user and input.role != .custom) return error.InvalidInputRole;
        self.gate.lock();
        defer self.gate.unlock();
        const target = if (delivery == .steer) &self.steering else &self.follow_up;
        try target.add(self.gpa, input);
    }
    pub fn pendingCount(self: *Session) usize {
        self.gate.lock();
        defer self.gate.unlock();
        return self.steering.available().len + self.follow_up.available().len;
    }
    pub const Queued = struct { steering: []const Bytes, followUp: []const Bytes };
    pub fn queueSnapshot(self: *Session, a: Allocator, clear: bool) !Queued {
        self.gate.lock();
        defer self.gate.unlock();
        const result: Queued = .{ .steering = try self.steering.texts(a), .followUp = try self.follow_up.texts(a) };
        if (clear) {
            self.steering.clearPending();
            self.follow_up.clearPending();
        }
        return result;
    }
    pub fn setQueueMode(self: *Session, delivery: Delivery, all: bool) void {
        self.gate.lock();
        defer self.gate.unlock();
        const target = if (delivery == .steer) &self.steering else &self.follow_up;
        target.mode = if (all) .all else .one;
    }
    pub fn peek(self: *Session, a: Allocator) ![]const msg.Message {
        self.gate.lock();
        defer self.gate.unlock();
        var list: std.ArrayList(msg.Message) = .empty;
        const target = if (self.steering.available().len != 0) &self.steering else &self.follow_up;
        try target.select(a, &list);
        return list.items;
    }

    /// Receives one user or custom message. The answer borrows this session until reset/deinit.
    pub fn prompt(self: *Session, input: msg.Message) !msg.Message {
        if (input.role != .user and input.role != .custom) return error.InvalidInputRole;
        return self.run(input);
    }
    pub fn continueRun(self: *Session) !msg.Message {
        return self.run(null);
    }
    fn begin(self: *Session, continuing: bool) !void {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.active) return error.Busy;
        if (continuing) {
            const entries = self.history.entries.items;
            for (entries) |entry| {
                if (entry.message.role != .system) break;
            } else return error.NoContext;
            if (entries[entries.len - 1].message.role == .assistant and self.steering.items.items.len == 0 and self.follow_up.items.items.len == 0) return error.NoInput;
        }
        self.run_id = try std.math.add(u64, self.run_id, 1);
        self.cancel = .{};
        self.active = true;
    }
    fn settled(self: *Session) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.progress = .{};
        self.sink.progress = null;
        self.active = false;
        self.gate.wake();
    }

    fn record(self: *Session, m: msg.Message) !msg.Message {
        // Snapshot readers never hold this lock across a listener or a stdout write.
        self.commits.lock();
        defer self.commits.unlock();
        const saved = self.history.append(self.gpa, m) catch |err| {
            if (err == error.LimitExceeded and m.role != .toolResult) return error.HistoryLimitExceeded;
            return err;
        };
        errdefer self.history.undoAppend();
        if (m.role == .assistant) try self.history.checkResults(m);
        if (self.journal) |journal| try journal.record(self.history.entries.items, self.model, self.title);
        return saved;
    }

    fn commit(self: *Session, m: msg.Message) !msg.Message {
        return self.commitFrom(m, null);
    }
    fn commitFrom(self: *Session, m: msg.Message, source: ?*Queue) !msg.Message {
        var value = m;
        if (value.timestamp == 0) value.timestamp = os.nowMs(.REALTIME);
        if (m.role != .assistant) try self.sink.emit(.{ .type = .message_start, .message = value });
        const saved = try self.record(value);
        if (source) |q| {
            self.gate.lock();
            defer self.gate.unlock();
            q.drop(q.items.orderedRemove(0));
            q.claimed -= 1;
        }
        try self.sink.emit(.{ .type = .message_end, .message = saved });
        return saved;
    }

    fn prepare(self: *Session, arena: Allocator, initial: ?msg.Message, allow_follow_up: bool, binding: tools.Binding) !void {
        var batch: std.ArrayList(msg.Message) = .empty;
        for (self.history.entries.items) |entry| {
            if (entry.message.role == .system) break;
        } else try batch.append(arena, try msg.Message.text(arena, .system, self.system));
        if (initial) |input| try batch.append(arena, input);
        // Keep uncommitted inputs in their original slots. Clear-queue only takes the unclaimed suffix.
        var claimed: usize = 0;
        const source: ?*Queue = blk: {
            self.gate.lock();
            defer self.gate.unlock();
            const q = if (self.steering.items.items.len != 0) &self.steering else if (allow_follow_up) &self.follow_up else break :blk null;
            const first = batch.items.len;
            try q.select(arena, &batch);
            claimed = batch.items.len - first;
            q.claimed = claimed;
            break :blk q;
        };
        defer if (source) |q| {
            self.gate.lock();
            q.claimed = 0;
            self.gate.unlock();
        };
        const decls = try arena.alloc(msg.Declaration, self.registry.len);
        var count: usize = 0;
        for (self.registry) |tool| {
            tool.checkAccess(binding) catch continue;
            decls[count] = tool.declaration;
            count += 1;
        }
        try msg.declare(arena, self.history.entries.items, &batch, decls[0..count]);
        for (batch.items, 0..) |m, i| _ = try self.commitFrom(m, if (i >= batch.items.len - claimed) source else null);
    }

    fn invoke(self: *Session, arena: Allocator, decoder: *chat.Decoder) !msg.Message {
        try self.cancel.check();
        const history = self.history.entries.items;
        const transformed = if (self.hooks.transform) |f| try f(self.hooks.ctx, arena, history) else history;
        const body = try chat.request(arena, self.model, transformed);
        const credential = if (self.provider.credential) |get| try get(self.provider.ctx, arena, self.model) else null;
        try self.cancel.check();
        const direct = try self.provider.send(self.provider.ctx, .{ .body = body, .credential = credential, .cancel = &self.cancel }, decoder);
        try self.cancel.check();
        if (direct) |answer| {
            if (answer.role != .assistant or answer.stopReason == null or answer.stopReason == .pending or answer.stopReason == .toolUse) return error.InvalidDirectResponse;
            for (answer.content) |b| if (b == .call) return error.InvalidDirectResponse;
            return answer;
        }
        return decoder.finish();
    }

    fn respond(self: *Session, arena: Allocator) !msg.Message {
        var decoder = chat.Decoder.init(arena, self.gpa, self.sink, self.model);
        defer decoder.deinit();
        const start = rt.Timing.begin(self.clock);
        var m = self.invoke(arena, &decoder) catch |err| blk: {
            if (err == error.OutOfMemory or err == error.WriteFailed) return err;
            const aborted = self.cancel.stopped() or err == error.Aborted;
            var failed = decoder.snapshot(if (aborted) .aborted else .@"error");
            failed.errorMessage = if (aborted) "Request aborted" else switch (err) {
                error.IncompleteStream => "Stream ended without finish_reason",
                else => @errorName(err),
            };
            break :blk failed;
        };
        m.thinkingLevel = self.model.thinking;
        if (m.timestamp == 0) m.timestamp = start.wall;
        m.durationMs = start.elapsed(self.clock, m.timestamp, m.durationMs);
        if (!decoder.started) try self.sink.emit(.{ .type = .message_start, .message = m });
        return self.commit(m);
    }

    fn execute(self: *Session, a: Allocator, runner: *tools.Runner, assistant: msg.Message) !bool {
        var calls: std.ArrayList(msg.Call) = .empty;
        for (assistant.content) |block| if (block == .call) try calls.append(a, block.call);
        if (calls.items.len == 0) return false;
        if (self.journal) |journal| try journal.check();
        const outcomes = try runner.dispatch(a, calls.items, null);
        for (calls.items, outcomes) |call, result| {
            var m = try msg.Message.text(a, .toolResult, result.text);
            m.toolCallId = call.id;
            m.toolName = call.name;
            m.isError = result.is_error;
            m.details = result.details;
            m.durationMs = result.duration;
            _ = try self.commit(m);
        }
        return !tools.terminated(outcomes);
    }

    fn run(self: *Session, initial: ?msg.Message) !msg.Message {
        try self.begin(initial == null);
        defer self.settled();
        self.sink.progress = &self.progress;
        var runner: tools.Runner = .{
            .gpa = self.gpa,
            .binding = .pin(&self.cwd, &self.writes),
            .retain_structured = false,
            .tools = &self.registry,
            .cancel = &self.cancel,
            .ticket = .{ .generation = self.generation, .run = self.run_id, .operation = 0 },
            .sink = self.sink,
            .hooks = self.tool_hooks,
            .clock = self.clock,
        };
        const outcome = self.drive(initial, &runner);
        // File recovery takes precedence even when the event sink or history has failed.
        if (runner.write_error) |err| return err;
        return outcome;
    }

    fn drive(self: *Session, initial: ?msg.Message, runner: *tools.Runner) !msg.Message {
        const base = self.history.entries.items.len;
        try self.sink.emit(.{ .type = .agent_start });
        var follow = initial == null and self.history.entries.items[base - 1].message.role == .assistant;
        var last: msg.Message = undefined;
        var turns: usize = 0;
        while (true) {
            var pool = std.heap.ArenaAllocator.init(self.gpa);
            defer pool.deinit();
            const a = pool.allocator();
            if (turns > 0 and turns < limits.max.turns) if (self.hooks.prepareNext) |f| try f(self.hooks.ctx, self);
            try self.sink.emit(.{ .type = .turn_start });
            if (turns == limits.max.turns) {
                // Close the lifecycle without allowing a runaway model another request.
                const failure: msg.Message = .{ .role = .assistant, .stopReason = .@"error", .errorMessage = "Turn limit reached", .timestamp = os.nowMs(.REALTIME) };
                try self.sink.emit(.{ .type = .message_start, .message = failure });
                last = try self.commit(failure);
            } else {
                try self.prepare(a, if (turns == 0) initial else null, follow, runner.binding);
                turns += 1;
                last = try self.respond(a);
            }
            const first_result = self.history.entries.items.len;
            const more = if (last.stopReason == .toolUse or last.stopReason == .length) try self.execute(a, runner, last) else false;
            const results = self.history.entries.items[first_result..];
            const next = if (self.hooks.finishTurn) |f| try f(self.hooks.ctx, last, results) else Decision.normal;
            try self.sink.emit(.{ .type = .turn_end, .message = last, .toolResults = results });
            if (next == .end or self.cancel.stopped() or last.stopReason == .@"error" or last.stopReason == .aborted or last.stopReason == .length) break;
            if (!more and self.pendingCount() == 0 and next != .again) break;
            follow = !more;
        }
        try self.sink.emit(.{ .type = .agent_end, .messages = self.history.entries.items[base..], .willRetry = false });
        try self.sink.emit(.{ .type = .agent_settled, .aborted = last.stopReason == .aborted or self.cancel.stopped() });
        return last;
    }
};
