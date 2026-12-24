//! One owner commits history. Other threads may enqueue, wait or request cancellation.
// Loop and continuation order: Pi packages/agent/src/{agent-loop,agent}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("platform.zig");
const rt = @import("runtime.zig");
const msg = @import("protocol/message.zig");
const wire = @import("protocol/wire.zig");
const events = @import("protocol/events.zig");
const chat = @import("providers/chat.zig");
const tools = @import("tools/runner.zig");
const Journal = @import("store/journal.zig").Journal;
const memory = @import("store/memory.zig");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const recovery = @import("recovery.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const cache = @import("cache_warming.zig");
const request = @import("providers/request.zig");
const telemetry = @import("telemetry.zig");
pub const Request = request.Request;
pub const Provider = request.Provider;
pub const Decision = enum { normal, end, again };
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    bind: ?*const fn (?*anyopaque, *Session) anyerror!void = null,
    preflight: ?*const fn (?*anyopaque, msg.Message, *const os.Cancel) anyerror!void = null,
    /// May replace visible assistant text, never a tool call, usage or finish reason.
    finalText: ?*const fn (?*anyopaque, Allocator, Bytes) anyerror!?Bytes = null,
    prepareNext: ?*const fn (?*anyopaque, *Session) anyerror!void = null,
    transform: ?*const fn (?*anyopaque, Allocator, []const msg.Entry) anyerror![]const msg.Entry = null,
    finishTurn: ?*const fn (?*anyopaque, msg.Message, []const msg.Entry) anyerror!Decision = null,
};

pub const Queue = @import("input_queue.zig").Queue;
const routing = @import("models/virtual.zig");

pub const Session = struct {
    gpa: Allocator,
    cwd: Bytes,
    system: Bytes,
    model: chat.Model,
    router: ?*const routing.Router = null,
    provider: Provider,
    registry: []const tools.Tool = &.{tools.read},
    check_tool_frames: bool = false,
    credential_files: tools.CredentialFiles = .{},
    writes: ?*tools.WriteScope = null,
    hooks: Hooks = .{},
    tool_hooks: tools.Hooks = .{},
    sink: events.Sink = .{},
    progress: events.Progress = .{},
    history: msg.History = .{},
    journal: ?*Journal = null,
    title: ?Bytes = null,
    pending_title: ?[]u8 = null,
    explicit_route: ?struct { provider: msg.SavedProvider, id: Bytes } = null,
    compaction: recovery.Policy = .{},
    compacted_answer: ?std.heap.ArenaAllocator = null,
    retry_policy: retry.Policy = .{},
    warming: ?*cache.Warmer = null,
    retrying: bool = false,
    rejected_model: ?anyerror = null,
    memory_id: [32]u8 = @splat('0'),
    steering: Queue = .{},
    follow_up: Queue = .{},
    initial_steers: usize = 0,
    boundary_notes: ?*Queue = null,
    generation: u64 = 1,
    run_id: u64 = 0,
    request_uncertain: bool = false,
    gate: rt.Gate = .{},
    commits: rt.Gate = .{},
    active: bool = false,
    changing: bool = false,
    publishing: bool = false,
    cancel: os.Cancel = .{},
    clock: rt.Clock = .{},
    trace: telemetry.Span = .{},

    /// Call when no other thread can start a new operation.
    pub fn deinit(self: *Session) void {
        self.abort();
        self.waitForIdle();
        self.releaseAnswer();
        self.freeTitle();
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
        const saved = try self.record(.{ .role = .custom, .content = content, .timestamp = os.nowMs(.REALTIME) }, null);
        try self.sink.emit(.{ .type = .entry_appended, .entry = .{ .custom_message = saved.content } });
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
        self.releaseAnswer();
        self.request_uncertain = false;
        self.freeTitle();
        self.title = if (self.journal) |j| j.saved.title else null;
        std.mem.swap(msg.History, &self.history, history);
        self.steering.clear(self.gpa);
        self.follow_up.clear(self.gpa);
    }

    pub fn explicitRoute(self: *const Session, id: Bytes) bool {
        const route = self.explicit_route orelse return false;
        return std.mem.eql(u8, @tagName(route.provider), self.model.provider) and std.mem.eql(u8, route.id, id);
    }

    pub fn leaf(self: *const Session) ?usize {
        if (self.journal) |j| return j.index.leaf();
        const n = self.history.entries.items.len;
        return if (n == 0) null else n - 1;
    }
    pub fn releaseAnswer(self: *Session) void {
        if (self.compacted_answer) |pool| pool.deinit();
        self.compacted_answer = null;
    }

    fn freeTitle(self: *Session) void {
        if (self.pending_title) |bytes| self.gpa.free(bytes);
        self.pending_title = null;
    }
    pub fn rename(self: *Session, name: Bytes) !void {
        if (name.len == 0 or name.len > 4096) return error.InvalidSessionName;
        self.gate.lock();
        defer self.gate.unlock();
        if (self.active or self.steering.items.items.len != 0 or self.follow_up.items.items.len != 0) return error.Busy;
        self.commits.lock();
        defer self.commits.unlock();
        if (self.journal) |j| if (j.file != null) {
            self.title = try j.rename(name);
            self.freeTitle();
            return;
        };
        const owned = try self.gpa.dupe(u8, name);
        self.freeTitle();
        self.title = owned;
        self.pending_title = owned;
    }

    pub const Tree = struct { id: Bytes, label: ?Bytes = null, summary: ?Bytes = null, replace: bool = false, reply_budget: ?u64 = null };
    pub const Action = union(enum) { tree: Tree, compact: Bytes, stats, warm, export_file: @import("store/export.zig").Destination };
    pub const ChangeResult = struct {
        draft: ?[]u8 = null,
        data: ?[]u8 = null,
        stats: ?@import("session_stats.zig").Snapshot = null,
        pub fn treeData(self: ChangeResult) struct { cancelled: bool = false, editorText: ?Bytes, summaryEntry: ?wire.Raw } {
            return .{ .editorText = self.draft, .summaryEntry = if (self.data) |raw| .{ .bytes = raw } else null };
        }
        fn check(self: ChangeResult, t: Tree) !void {
            if (t.reply_budget) |budget| if (try wire.encodedSize(self.treeData()) > budget) return error.NavigationReplyTooLarge;
        }
        pub fn deinit(self: ChangeResult, gpa: Allocator) void {
            if (self.draft) |text| gpa.free(text);
            if (self.data) |data| gpa.free(data);
            if (self.stats) |stats| stats.pool.deinit();
        }
    };
    /// Reserve before starting the worker. Join before applying or disposing the projection.
    pub const Change = struct {
        s: *Session,
        pool: std.heap.ArenaAllocator,
        action: Action,
        publication: ?Journal.Publication = null,
        reservation: recovery.Reservation = .{},
        usage: ?msg.Usage = null,
        warmed: ?cache.Receipt = null,
        reply: ChangeResult = .{},
        previous: ?usize,
        generation: u64,
        move: Journal.Move = .{},

        pub fn init(s: *Session, action: Action) !Change {
            s.gate.lock();
            defer s.gate.unlock();
            if (s.active or s.steering.items.items.len != 0 or s.follow_up.items.items.len != 0) return error.Busy;
            if (s.journal == null and action == .tree) return error.InMemorySession;
            var pool = std.heap.ArenaAllocator.init(s.gpa);
            errdefer pool.deinit();
            const a = pool.allocator();
            const owned: Action = switch (action) {
                .tree => |t| blk: {
                    if (t.id.len == 0 or t.id.len > 1024) return error.EntryNotFound;
                    if (t.label) |value| try limits.check(0, value.len, 4096);
                    if (t.replace and (t.summary == null or t.summary.?.len == 0)) return error.MissingInstructions;
                    break :blk .{ .tree = .{ .id = try a.dupe(u8, t.id), .label = if (t.label) |value| try a.dupe(u8, value) else null, .summary = if (t.summary) |focus| try a.dupe(u8, focus) else null, .replace = t.replace, .reply_budget = t.reply_budget } };
                },
                .compact => |focus| .{ .compact = try a.dupe(u8, focus) },
                .stats, .warm => action,
                .export_file => |dest| .{ .export_file = try dest.own(a) },
            };
            s.cancel = .{};
            s.changing = true;
            s.active = true;
            if (action != .stats) s.request_uncertain = false;
            return .{ .s = s, .action = owned, .previous = s.leaf(), .generation = s.generation, .pool = pool };
        }
        pub fn deinit(self: *Change) void {
            self.dispose();
            self.s.settled();
        }
        pub fn dispose(self: *Change) void {
            self.reply.deinit(self.s.gpa);
            self.move.history.deinit(self.s.gpa);
            self.pool.deinit();
        }
        fn checkCurrent(self: *Change) !void {
            const s = self.s;
            try s.cancel.check();
            if (s.generation != self.generation or s.leaf() != self.previous) return error.SessionChanged;
            if (s.generation == std.math.maxInt(u64)) return error.Overflow;
        }
        pub fn prepare(self: *Change) !void {
            const s = self.s;
            const a = self.pool.allocator();
            const cp = switch (self.action) {
                .export_file => |dest| {
                    self.reply.data = try @import("store/export.zig").live(s, dest);
                    return;
                },
                .warm => {
                    const receipt = try cache.refresh(s, a);
                    if (s.journal) |j| return self.publish(try j.previewWarm(a, receipt.model, receipt.usage));
                    self.warmed = receipt;
                    return;
                },
                .stats => {
                    self.reply.stats = try @import("session_stats.zig").Snapshot.init(s);
                    return;
                },
                .tree => |t| blk: {
                    try s.journal.?.preview(a, t.id, &self.move, s.model, s.explicitRoute(s.model.id), &s.cancel);
                    if (self.move.text) |text| self.reply.draft = try s.gpa.dupe(u8, text);
                    try self.reply.check(t);
                    if (t.summary == null) return;
                    break :blk try @import("compaction.zig").branch(s, a, t, &self.move, &self.usage) orelse return;
                },
                .compact => |focus| try (try @import("compaction.zig").prepare(s, a, focus, null, 0, null)).finish(s, a, &self.move.history, &self.usage),
            };
            try self.publish(cp);
        }
        pub fn publish(self: *Change, cp: Journal.Checkpoint) !void {
            const s = self.s;
            self.reply.data = try s.gpa.dupe(u8, cp.result);
            if (self.action == .tree) try self.reply.check(self.action.tree);
            // Without a durable write, a manual change is still cancellable until the owner joins.
            if (s.journal == null and s.changing) return;
            {
                s.gate.lock();
                defer s.gate.unlock();
                s.commits.lock();
                defer s.commits.unlock();
                try self.checkCurrent();
                if (s.journal == null) {
                    try @import("store/memory.zig").require(s.history.bytes, self.move.history.bytes, self.reservation.bytesLocked(s));
                    try @import("store/memory.zig").publish(s.gpa, &s.history, &self.move.history, &s.cancel);
                    return;
                }
                self.publication = try s.journal.?.reserveCheckpoint(cp);
                s.publishing = true;
            }
            try self.publication.?.write(cp.line, &s.cancel);
            if (@hasDecl(@import("root"), "checkpointSynced")) @import("root").checkpointSynced();
        }
        /// The owner (after join for a manual change) must install even after late cancellation.
        pub fn finishWrite(self: *Change) void {
            const pub_result = self.publication orelse return;
            const s = self.s;
            s.gate.lock();
            defer s.gate.unlock();
            s.commits.lock();
            defer s.commits.unlock();
            s.journal.?.finishCheckpoint(pub_result, &s.history, &self.move.history);
            s.publishing = false;
            if (pub_result.confirmed) {
                if (self.action == .tree) s.journal.?.installRoute(&self.move);
                // An automatic checkpoint does not rebind a running tool ticket or its queue.
                if (s.changing and self.action != .warm) s.generation += 1;
            }
        }
        pub fn apply(self: *Change) !ChangeResult {
            const s = self.s;
            if (self.action == .stats or self.warmed != null) {
                try self.checkCurrent();
                if (s.journal) |j| try j.check();
                if (self.warmed) |receipt| self.reply.data = try cache.commitMemory(s, receipt);
            } else if (self.action != .export_file and self.publication == null) {
                s.gate.lock();
                defer s.gate.unlock();
                s.commits.lock();
                defer s.commits.unlock();
                try self.checkCurrent();
                if (s.journal) |j| {
                    const target = self.action.tree;
                    try j.applyMove(&self.move, target.id, target.label, &s.history);
                } else try @import("store/memory.zig").publish(s.gpa, &s.history, &self.move.history, &s.cancel);
                if (self.previous != s.leaf()) s.generation += 1;
            }
            const result = self.reply;
            self.reply = .{};
            return result;
        }
    };

    pub fn isRetrying(self: *Session) bool {
        self.gate.lock();
        defer self.gate.unlock();
        return self.retrying;
    }
    fn setRetryWait(self: *Session, waiting: bool) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.retrying = waiting;
    }
    pub fn abortRetry(self: *Session) bool {
        self.gate.lock();
        defer self.gate.unlock();
        if (!self.retrying or self.cancel.stopped()) return false;
        self.cancel.stop();
        return true;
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
        return self.queueDraft(delivery, input, null);
    }
    pub fn queueDraft(self: *Session, delivery: Delivery, input: msg.Message, draft: ?Bytes) !void {
        if (input.role != .user and input.role != .custom) return error.InvalidInputRole;
        self.gate.lock();
        defer self.gate.unlock();
        try self.queueLocked(delivery, input, draft);
    }
    fn queueLocked(self: *Session, delivery: Delivery, input: msg.Message, draft: ?Bytes) !void {
        if (self.changing) return error.Busy;
        const target = if (delivery == .steer) &self.steering else &self.follow_up;
        try target.addDraft(self.gpa, input, try self.queueCost(target, input), draft);
    }
    /// Reject impossible handoffs before cancelling a paid refresh. Recheck on admission.
    pub fn checkQueued(self: *Session, delivery: Delivery, entry: *const msg.Entry) !void {
        self.gate.lock();
        defer self.gate.unlock();
        const target = if (delivery == .steer) &self.steering else &self.follow_up;
        try limits.check(target.items.items.len, 1, limits.max.events);
        _ = try target.checkBytes(entry);
        _ = try self.queueCost(target, entry.message);
    }
    fn queueCost(self: *Session, target: *Queue, input: msg.Message) !wire.Cost {
        // Count every entry, including claims that may return. Never re-encode old text under the lock.
        const empty = Queued{ .steering = &.{}, .followUp = &.{} };
        // clear_queue wraps the same arrays in a larger envelope than queue_update.
        // Even the native client's longest req_<u64> ticket must fit after admission.
        var total = try wire.frameCost(self.gpa, .{ .type = .response, .id = "req_18446744073709551615", .command = .clear_queue, .success = true, .data = empty });
        for ([_]*Queue{ &self.steering, &self.follow_up }) |q| {
            const after = q.items.items.len + @as(usize, @intFromBool(q == target));
            const commas = after -| 1;
            total.bytes += q.cost.bytes + commas;
            total.tokens += q.cost.tokens;
        }
        const cost = try wire.frameCost(self.gpa, Queue.text(input));
        try limits.check(total.bytes, cost.bytes, limits.max.frame);
        try limits.check(total.tokens, cost.tokens, limits.max.tokens);
        return cost;
    }
    pub fn pendingCount(self: *Session) usize {
        self.gate.lock();
        defer self.gate.unlock();
        return self.steering.available().len + self.follow_up.available().len;
    }
    pub const Queued = struct {
        steering: []const Bytes,
        followUp: []const Bytes,
        pub fn event(self: Queued) struct { type: enum { queue_update } = .queue_update, steering: []const Bytes, followUp: []const Bytes } {
            return .{ .steering = self.steering, .followUp = self.followUp };
        }
    };
    /// Validate the owner's full response under the same lock before clearing any input.
    pub fn queueSnapshot(self: *Session, a: Allocator, clear_reply: anytype) !Queued {
        self.gate.lock();
        defer self.gate.unlock();
        const result: Queued = .{ .steering = try self.steering.texts(a), .followUp = try self.follow_up.texts(a) };
        if (@TypeOf(clear_reply) != @TypeOf(null)) {
            try clear_reply.checkData(result);
            self.initial_steers = 0;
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
        try target.select(a, &list, limits.max.events);
        return list.items;
    }

    /// The answer borrows this session until history replacement, reset or deinit.
    pub fn prompt(self: *Session, input: msg.Message) !msg.Message {
        return (try self.submit(input, null)).?;
    }
    /// Null means the input was atomically queued behind the run holding the reservation.
    pub fn submit(self: *Session, input: msg.Message, if_busy: ?Delivery) !?msg.Message {
        if (input.role != .user and input.role != .custom) return error.InvalidInputRole;
        if (!try self.begin(input, if_busy)) return null;
        return try self.run(input);
    }
    /// Reserve synchronously, before the worker can race an abort or a queued command.
    /// The caller owns input, ctx and the session through thread.join().
    pub fn startWorker(self: *Session, input: msg.Message, ctx: *anyopaque, done: *const fn (*anyopaque, ?anyerror) void) !std.Thread {
        if (input.role != .user and input.role != .custom) return error.InvalidInputRole;
        _ = try self.begin(input, null);
        errdefer self.settled();
        return std.Thread.spawn(.{}, worker, .{ self, input, ctx, done });
    }
    fn worker(self: *Session, input: msg.Message, ctx: *anyopaque, done: *const fn (*anyopaque, ?anyerror) void) void {
        _ = self.run(input) catch |err| return done(ctx, err);
        done(ctx, null);
    }
    pub fn continueRun(self: *Session) !msg.Message {
        _ = try self.begin(null, null);
        return self.run(null);
    }
    fn begin(self: *Session, initial: ?msg.Message, if_busy: ?Delivery) !bool {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.active) {
            const delivery = if_busy orelse return error.Busy;
            try self.queueLocked(delivery, initial.?, null);
            return false;
        }
        if (initial == null) {
            const last = self.history.lastRole() orelse return error.NoContext;
            if (last == .assistant and self.steering.items.items.len == 0 and self.follow_up.items.items.len == 0) return error.NoInput;
        }
        self.run_id = try std.math.add(u64, self.run_id, 1);
        self.request_uncertain = false;
        self.rejected_model = null;
        self.cancel = .{};
        self.initial_steers = self.steering.items.items.len;
        self.active = true;
        return true;
    }
    fn settled(self: *Session) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.progress = .{};
        self.sink.progress = null;
        self.active = false;
        self.retrying = false;
        self.changing = false;
        self.gate.wake();
    }

    fn record(self: *Session, m: msg.Message, state: ?*Journal.PendingState) !msg.Message {
        // Snapshot readers never hold this lock across a listener or a stdout write.
        self.commits.lock();
        defer self.commits.unlock();
        if (routing.enabled) try routing.checkSelection(self);
        const start = self.history.entries.items.len;
        const selection = self.history.selection;
        const excluded = self.history.excluded;
        errdefer {
            while (self.history.entries.items.len > start) self.history.undoAppend();
            self.history.selection = selection;
            self.history.excluded = excluded;
        }
        if (self.journal == null) memory.remember(self.gpa, &self.history, self.model) catch |err| return if (err == error.LimitExceeded) error.HistoryLimitExceeded else err;
        const saved = self.history.append(self.gpa, m) catch |err| {
            if (err == error.LimitExceeded and m.role != .toolResult) return error.HistoryLimitExceeded;
            return err;
        };
        if (m.role == .assistant) try self.history.checkResults(m);
        if (self.journal) |journal| {
            try journal.recordWithState(self.history.entries.items, self.model, self.title, state);
        } else {
            const n = self.history.entries.items.len - 1;
            self.history.entries.items[n].source = n;
        }
        return saved;
    }

    fn commit(self: *Session, m: msg.Message) !msg.Message {
        return self.commitFrom(m, null, null);
    }
    fn commitFrom(self: *Session, m: msg.Message, source: ?*Queue, state: ?*Journal.PendingState) !msg.Message {
        var value = m;
        value.usage = msg.Usage.combine(null, m.usage);
        if (value.timestamp == 0) value.timestamp = os.nowMs(.REALTIME);
        if (m.role != .assistant) {
            const start = events.Event{ .type = .message_start, .message = value };
            if (self.check_tool_frames and m.role == .system and (m.toolsAdded != null or m.toolsRemoved != null)) {
                _ = wire.frameCost(self.gpa, start) catch |err| return if (err == error.LimitExceeded) error.HistoryLimitExceeded else err;
            }
            try self.sink.emit(start);
        }
        var replaced = false;
        var replacements = std.heap.ArenaAllocator.init(self.gpa);
        defer replacements.deinit();
        if (value.role == .assistant and value.stopReason != .@"error" and value.stopReason != .aborted) if (self.hooks.finalText) |edit| {
            const a = replacements.allocator();
            var parts: ?[]msg.Block = null;
            var total: usize = 0;
            for (value.content, 0..) |part, i| if (part.visibleText()) |text| {
                const updated = try edit(self.hooks.ctx, a, text) orelse continue;
                if (std.mem.eql(u8, updated, text)) continue;
                replaced = true;
                try limits.check(total, updated.len, limits.max.frame);
                if (!std.unicode.utf8ValidateSlice(updated)) return error.InvalidUtf8;
                total += updated.len;
                if (parts == null) parts = try a.dupe(msg.Block, value.content);
                parts.?[i] = .{ .text = try a.dupe(u8, updated) };
            };
            if (parts) |blocks| value.content = blocks;
        };
        const saved = try self.record(value, state);
        if (state) |staged| try self.sink.emit(.{ .type = .entry_appended, .entry = .{ .route_state = staged.event } });
        if (source) |q| {
            self.gate.lock();
            defer self.gate.unlock();
            q.drop(q.items.orderedRemove(0));
            q.claimed -= 1;
        }
        try self.sink.emit(.{ .type = .message_end, .message = saved, .textReplaced = if (replaced) true else null });
        return saved;
    }

    const Restart = enum { none, refusal, recovery, continuation, queued, queued_turn };
    const Prepared = enum { ready, queue_empty, queue_full };
    fn prepare(self: *Session, arena: Allocator, initial: ?msg.Message, delivery: ?Delivery, binding: tools.Binding, restart: Restart, answer: chat.Model, recheck: bool) !Prepared {
        const queued = restart == .queued or restart == .queued_turn;
        if (queued) {
            if (self.pendingCount() == 0) return .queue_empty;
            if (self.sink.beforeClaim) |wake| try wake.notify(wake.ctx);
        }
        if (recheck) try self.preflightNext();
        var batch: std.ArrayList(msg.Message) = .empty;
        for (self.history.entries.items) |entry| {
            if (!entry.hidden and entry.message.role == .system) break;
        } else try batch.append(arena, try msg.Message.text(arena, .system, self.system));
        if (initial) |input| try batch.append(arena, input);
        // Keep uncommitted inputs in their original slots. Clear-queue only takes the unclaimed suffix.
        var claimed: usize = 0;
        const source: ?*Queue = blk: {
            self.gate.lock();
            defer self.gate.unlock();
            if (delivery == null) break :blk null;
            const q = if (self.steering.items.items.len != 0) &self.steering else if (delivery == .follow_up) &self.follow_up else break :blk null;
            const first = batch.items.len;
            // Input accepted during a slow preflight belongs to the next turn, never this prompt.
            try q.select(arena, &batch, if (initial != null) self.initial_steers else limits.max.events);
            claimed = batch.items.len - first;
            q.claimed = claimed;
            break :blk q;
        };
        defer if (source) |q| {
            self.gate.lock();
            q.claimed = 0;
            self.gate.unlock();
        };
        if (queued and claimed == 0) return .queue_empty;
        if (self.hooks.preflight) |check| for (batch.items[batch.items.len - claimed ..]) |input| {
            try self.cancel.check();
            check(self.hooks.ctx, input, &self.cancel) catch |err| switch (err) {
                error.OutOfMemory, error.Aborted => return err,
                else => return error.QueuedInputRejected,
            };
            try self.cancel.check();
        };
        try msg.declare(arena, self.history.entries.items, &batch, try self.declarations(arena, binding));
        // Queue mode can change during a checkpoint. Recheck the actual batch before committing it.
        if (self.journal != null or self.compaction.enabled or self.model.virtual or memory.pendingSelection(&self.history, self.model) != .none) self.checkBatch(batch.items, answer) catch |err| {
            if (queued and err == error.HistoryLimitExceeded) return .queue_full;
            return err;
        };
        // A queue can change even after the checkpoint was acknowledged. Announce
        // each continuation only after claiming a stable prefix and admitting its full size.
        if (queued) {
            if (restart == .queued) try self.sink.emit(.{ .type = .agent_start });
            try self.sink.emit(.{ .type = .turn_start });
            try self.cancel.check();
        }
        for (batch.items, 0..) |m, i| _ = try self.commitFrom(m, if (i >= batch.items.len - claimed) source else null, null);
        return .ready;
    }

    fn checkBatch(self: *Session, batch: []const msg.Message, answer: chat.Model) !void {
        if (self.journal) |j| {
            const prefix = j.unsaved(self.history.entries.items);
            try j.requireBatch(self.model, self.title, prefix.len + batch.len + 1 + @intFromBool(answer.virtual));
        }
        try memory.require(self.history.bytes, 0, try self.batchBytes(batch, answer));
    }

    pub fn declarations(self: *Session, arena: Allocator, binding: tools.Binding) ![]const msg.Declaration {
        const decls = try arena.alloc(msg.Declaration, self.registry.len);
        var count: usize = 0;
        for (self.registry) |tool| {
            tool.checkAccess(binding) catch continue;
            decls[count] = tool.declaration;
            count += 1;
        }
        return decls[0..count];
    }

    fn respond(self: *Session, arena: Allocator, observed: *recovery.Observed, target: routing.Binding) !msg.Message {
        var decoder = chat.Decoder.init(arena, self.gpa, self.sink, target.model);
        decoder.check_overflow = target.policy.enabled;
        defer decoder.deinit();
        // A later wall-clock sample can mistake this fresh stream for a cached response.
        const start: rt.Timing = .{ .wall = decoder.timestamp, .ticks = self.clock.now() };
        var m = request.send(self, arena, &decoder, .{ .request = target.policy }) catch |err| blk: {
            // Keep this independent of history and listener success. A completed
            // response followed by an interrupted tool is not an uncertain POST.
            self.request_uncertain = decoder.request_sent and !decoder.terminated();
            if (request.fatal(err)) return err;
            const aborted = err == error.Aborted;
            if (!aborted and !decoder.request_sent and !decoder.started) switch (err) {
                error.RateLimited, error.HttpTransport => observed.retry_after = decoder.retry_after_ms,
                error.ContextLengthExceeded => observed.refused = true,
                else => {},
            };
            var failed = decoder.snapshot(if (aborted) .aborted else .@"error");
            if (self.request_uncertain) {
                failed.requestOutcomeUnknown = true;
                // An interrupted cumulative stream may have more charges after the last frame.
                if (failed.usage) |*u| u.cost = null;
            }
            failed.errorMessage = if (aborted) "Request aborted" else switch (err) {
                error.IncompleteStream => "Stream ended without finish_reason",
                else => @errorName(err),
            };
            break :blk failed;
        };
        observed.input = decoder.input_known;
        observed.output = decoder.output_known;
        m.thinkingLevel = target.model.thinking;
        if (m.timestamp == 0) m.timestamp = start.wall;
        m.durationMs = start.elapsed(self.clock, m.timestamp, m.durationMs);
        if (!decoder.started) try self.sink.emit(.{ .type = .message_start, .message = m });
        if (target.pending) |data| {
            var state = Journal.PendingState{ .arena = arena, .data = data };
            return self.commitFrom(m, null, &state);
        }
        return self.commit(m);
    }

    fn execute(self: *Session, a: Allocator, runner: *tools.Runner, assistant: msg.Message) !bool {
        var calls: std.ArrayList(msg.Call) = .empty;
        for (assistant.content) |block| if (block == .call) try calls.append(a, block.call);
        if (calls.items.len == 0) return false;
        if (self.journal) |journal| try journal.check();
        runner.content_room = try self.history.resultRoom(assistant);
        const outcomes = try runner.dispatch(a, calls.items, null);
        for (calls.items, outcomes) |call, result| {
            var m = if (result.content) |content| msg.Message{ .role = .toolResult, .content = content } else try msg.Message.text(a, .toolResult, result.text);
            m.toolCallId = call.id;
            m.toolName = call.name;
            m.isError = result.is_error;
            m.details = result.details;
            m.usage = result.usage;
            m.durationMs = result.duration;
            _ = try self.commit(m);
        }
        return !tools.terminated(outcomes);
    }

    fn run(self: *Session, initial: ?msg.Message) !msg.Message {
        defer self.settled();
        const parent = self.trace;
        self.trace = parent.start(.run);
        defer self.trace = parent;
        const result = self.runActive(initial);
        if (self.trace.active()) self.trace.end(telemetry.Status.outcome(result, self.progress.settled_aborted));
        return result;
    }
    fn preflightModel(self: *Session) !void {
        try self.cancel.check();
        try routing.checkSelection(self);
        if (self.model.virtual) try self.router.?.validate() else try request.check(self, self.model);
        try self.cancel.check();
    }
    fn preflightNext(self: *Session) !void {
        self.preflightModel() catch |err| {
            self.rejected_model = err;
            return err;
        };
    }
    fn runActive(self: *Session, initial: ?msg.Message) !msg.Message {
        const binding = tools.Binding.pin(&self.cwd, &self.writes);
        if (initial) |input| if (self.hooks.preflight) |check| {
            try routing.checkSelection(self);
            try check(self.hooks.ctx, input, &self.cancel);
        };
        try self.preflightModel();
        self.sink.progress = &self.progress;
        var runner: tools.Runner = .{
            .gpa = self.gpa,
            .binding = binding,
            .credential_files = self.credential_files,
            .retain_structured = false,
            .tools = &self.registry,
            .cancel = &self.cancel,
            .ticket = .{ .generation = self.generation, .run = self.run_id, .operation = 0 },
            .sink = self.sink,
            .hooks = self.tool_hooks,
            .trace = self.trace,
            .clock = self.clock,
        };
        var attempt: u8 = 0;
        const outcome = self.drive(initial, &runner, &attempt);
        if (outcome) |_| {} else |err| {
            // A secondary output failure must not mask the original recovery diagnostic.
            if (err != error.WriteFailed) self.finishRetry(&attempt, @errorName(err)) catch {};
        }
        // File recovery takes precedence even when the event sink or history has failed.
        if (runner.write_error) |err| return err;
        return outcome;
    }

    /// Borrow the boundary only while finishTurn and turn_end listeners are running.
    pub fn deferCustom(self: *Session, content: []const msg.Block) !void {
        self.gate.lock();
        defer self.gate.unlock();
        const notes = self.boundary_notes orelse return error.NotAtTurnBoundary;
        try limits.check(0, content.len, limits.max.blocks);
        for (content) |block| if (block != .text or !std.unicode.utf8ValidateSlice(block.text)) return error.InvalidUserBlock;
        try notes.add(self.gpa, .{ .role = .custom, .content = content, .timestamp = os.nowMs(.REALTIME) }, .{});
    }

    fn endTurn(self: *Session, last: msg.Message, results: []const msg.Entry) !Decision {
        var notes: Queue = .{};
        defer notes.clear(self.gpa);
        const decision = blk: {
            self.gate.lock();
            self.boundary_notes = &notes;
            self.gate.unlock();
            defer {
                self.gate.lock();
                self.boundary_notes = null;
                self.gate.unlock();
            }
            const next = if (self.hooks.finishTurn) |f| try f(self.hooks.ctx, last, results) else Decision.normal;
            try self.sink.emit(.{ .type = .turn_end, .message = last, .toolResults = results });
            break :blk next;
        };
        for (notes.items.items) |note| {
            const saved = try self.record(note.message, null);
            try self.sink.emit(.{ .type = .entry_appended, .entry = .{ .custom_message = saved.content } });
        }
        return decision;
    }

    fn omitAttempt(self: *Session, a: Allocator, at: usize) !void {
        const edits = blk: {
            self.commits.lock();
            defer self.commits.unlock();
            const targets = try retry.targets(a, self.history.entries.items, at);
            const rows = if (self.journal) |j| try j.omit(a, self.history.entries.items, targets) else try retry.omitMemory(self.gpa, a, &self.history, self.memory_id, targets);
            for (targets) |target| self.history.hide(target);
            break :blk rows;
        };
        for (edits) |row| try self.sink.emit(.{ .type = .entry_appended, .entry = .{ .edit = row } });
    }
    pub fn batchBytes(self: *Session, batch: []const msg.Message, answer: chat.Model) !usize {
        var needed = try routing.reserveAnswer(self, answer);
        if (self.journal == null) {
            needed +|= try memory.selectionBytes(self.gpa, &self.history, self.model);
            if (routing.enabled and answer.virtual) needed +|= try @import("store/route_state.zig").reservation(self);
        }
        for (batch) |m| needed +|= try msg.Entry.ownedSize(self.gpa, m);
        return needed;
    }
    test "retry admission includes mandatory deep-owned answer metadata" {
        const t = std.testing;
        var s: Session = .{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "test" }, .provider = undefined };
        defer s.deinit();
        s.history.bytes = limits.max.history - @sizeOf(msg.Entry);
        try t.expectError(error.HistoryLimitExceeded, s.checkBatch(&.{}, s.model));
        s.history.bytes = 0;
        try s.checkBatch(&.{}, s.model);
    }
    fn finishRetry(self: *Session, attempt: *u8, reason: ?Bytes) !void {
        const n = attempt.*;
        if (n == 0) return;
        attempt.* = 0;
        try self.sink.emit(.{ .type = .auto_retry_end, .attempt = n, .success = reason == null, .finalError = reason });
    }
    // continueRun may be answering an already committed user or a completed tool batch.
    fn continuationSource(self: *Session) ?usize {
        var cursor = std.mem.reverseIterator(self.history.entries.items);
        while (cursor.next()) |entry| {
            if (entry.hidden or entry.memory == .keep or entry.message.role == .system or entry.message.role == .toolResult) continue;
            if (entry.message.role == .assistant and entry.message.stopReason != .toolUse) return null;
            return entry.source;
        }
        return null;
    }
    fn drive(self: *Session, initial: ?msg.Message, runner: *tools.Runner, attempt: *u8) !msg.Message {
        try self.sink.emit(.{ .type = .agent_start });
        if (!self.model.virtual and self.compaction.enabled and initial != null and self.history.count() != 0) {
            var check = std.heap.ArenaAllocator.init(self.gpa);
            defer check.deinit();
            if (try recovery.threshold(self, check.allocator(), .selected(self))) {
                const outcome = try recovery.compact(self, .threshold, .{ .before = initial.? }, .selected(self));
                try self.cancel.check();
                if (outcome == .failed) return error.AutoCompactionFailed;
            }
        }
        var base = self.history.entries.items.len;
        var follow = initial == null and self.history.lastRole() == .assistant;
        var last: msg.Message = undefined;
        var turns: usize = 0;
        var restart: Restart = .none;
        var trigger = if (initial == null and self.compaction.enabled) self.continuationSource() else null;
        var recovered = false;
        while (true) {
            var pool = std.heap.ArenaAllocator.init(self.gpa);
            defer pool.deinit();
            const a = pool.allocator();
            var observed: recovery.Observed = .{};
            const resubmitting = restart == .recovery;
            const queued = restart == .queued or restart == .queued_turn;
            if (restart != .none and !queued) try self.sink.emit(.{ .type = .agent_start });
            const prepare_next = if ((restart == .none or restart == .continuation or queued) and turns > 0 and turns < limits.max.turns) self.hooks.prepareNext else null;
            if (prepare_next) |f| try f(self.hooks.ctx, self);
            if (!queued) try self.sink.emit(.{ .type = .turn_start });
            // A refused request has already committed its inputs and previous tools.
            if (turns < limits.max.turns and restart != .refusal) {
                const start = self.history.entries.items.len;
                if (restart != .none) try self.cancel.check();
                // A recovery rebuilds system/tool declarations only; new steering waits.
                const delivery: ?Delivery = if (resubmitting) null else if (follow) .follow_up else .steer;
                const prepared = try self.prepare(a, if (turns == 0) initial else null, delivery, runner.binding, restart, self.model, prepare_next != null);
                if (prepared != .ready) {
                    if (restart == .queued_turn) try self.sink.endAgent(self.gpa, self.history.entries.items[base..], false);
                    try self.sink.emit(.{ .type = .agent_settled, .aborted = self.cancel.stopped(), .errorMessage = if (prepared == .queue_full) "Queued input retained: HistoryLimitExceeded" else null });
                    return last;
                }
                if (self.compaction.enabled and trigger == null) for (self.history.entries.items[start..]) |entry| {
                    if (entry.hidden or entry.message.role == .system) continue;
                    trigger = entry.source;
                    break;
                };
            }
            var target = routing.Binding.selected(self);
            if (turns == limits.max.turns) {
                // Close the lifecycle without allowing a runaway model another request.
                const failure: msg.Message = .{ .role = .assistant, .stopReason = .@"error", .errorMessage = "Turn limit reached", .timestamp = os.nowMs(.REALTIME) };
                try self.sink.emit(.{ .type = .message_start, .message = failure });
                last = try self.commit(failure);
            } else {
                turns += 1;
                last = answer: {
                    if (routing.enabled and self.model.virtual) {
                        const failed = if (restart == .refusal or resubmitting) last else null;
                        target = routing.choose(self, a, false, failed) catch |err| break :answer try self.commit(try routing.failure(self, err));
                        if (try routing.compactBefore(self, a, target, trigger, &base)) {
                            // Rebuild system/tool declarations, without re-routing or claiming new input.
                            _ = try self.prepare(a, null, null, runner.binding, .recovery, target.model, false);
                        }
                        try routing.requireAnswer(self, target.model);
                    }
                    break :answer try self.respond(a, &observed, target);
                };
            }
            restart = .none;
            if (attempt.* > 0 and last.stopReason != .@"error") {
                const reason: ?Bytes = if (self.cancel.stopped()) "Retry cancelled" else switch (last.stopReason.?) {
                    .stop, .toolUse => null,
                    .aborted => "Retry cancelled",
                    .length => "Response truncated",
                    else => return error.InvalidFinishReason,
                };
                try self.finishRetry(attempt, reason);
            }
            const first_result = self.history.entries.items.len;
            const more = if (last.stopReason == .toolUse or last.stopReason == .length) try self.execute(a, runner, last) else false;
            const results = self.history.entries.items[first_result..];
            const next = try self.endTurn(last, results);
            const can_continue = next != .end and !self.cancel.stopped() and turns < limits.max.turns;
            const continuing = more and last.stopReason == .toolUse;
            const tool_source = if (continuing) self.history.entries.items[first_result - 1].source else null;
            if (can_continue and self.compaction.enabled) {
                var action = target.policy.classify(last, target.model, observed);
                const completed = last.stopReason == .stop or continuing or (last.stopReason == .length and observed.output);
                if (action == null and completed and try recovery.threshold(self, a, target)) action = .threshold;
                if (action) |kind| {
                    try self.sink.endAgent(self.gpa, self.history.entries.items[base..], false);
                    try self.finishRetry(attempt, last.errorMessage);
                    if (kind == .recover) {
                        if (recovered) {
                            try recovery.exhausted(self);
                            return self.settleAnswer(last);
                        }
                        if (trigger == null or self.cancel.stopped()) return self.settleAnswer(last);
                        recovered = true;
                        try self.omitAttempt(a, first_result - 1);
                    }
                    _ = pool.reset(.free_all);
                    const outcome = try recovery.compact(self, kind, .{ .after = .{ .answer = first_result - 1, .protect = if (kind == .recover) trigger else tool_source, .forced = next == .again } }, target);
                    if (continuing and outcome == .failed and !self.cancel.stopped()) return error.AutoCompactionFailed;
                    const again = if (kind == .recover) outcome == .committed else continuing or (last.stopReason == .stop and (self.pendingCount() != 0 or next == .again));
                    if (!again or self.cancel.stopped() or outcome == .failed) return self.settleAnswer(last);
                    base = self.history.entries.items.len;
                    follow = kind != .recover and !continuing;
                    if (kind != .recover) trigger = tool_source;
                    restart = if (kind == .recover) .recovery else if (follow and next != .again) .queued else .continuation;
                    continue;
                }
            }
            if (can_continue and !resubmitting and last.stopReason == .@"error") if (self.retry_policy.delay(attempt.*, observed.retry_after)) |ms| {
                self.setRetryWait(true);
                defer self.setRetryWait(false);
                try self.sink.endAgent(self.gpa, self.history.entries.items[base..], true);
                attempt.* += 1;
                try self.sink.emit(.{ .type = .auto_retry_start, .attempt = attempt.*, .maxAttempts = self.retry_policy.maxRetries, .delayMs = ms, .errorMessage = last.errorMessage });
                try self.omitAttempt(a, first_result - 1);
                try self.checkBatch(&.{}, self.model);
                // All borrowed events have been acknowledged. Drop request bytes before sleeping.
                _ = pool.reset(.free_all);
                retry.wait(self.clock, ms, &self.cancel) catch |err| {
                    if (err != error.Aborted) return err;
                    self.setRetryWait(false);
                    try self.finishRetry(attempt, "Retry cancelled");
                    try self.sink.emit(.{ .type = .agent_settled, .aborted = true });
                    return .{ .role = .assistant, .stopReason = .aborted, .errorMessage = "Retry cancelled", .timestamp = last.timestamp };
                };
                base = self.history.entries.items.len;
                restart = .refusal;
                continue;
            };
            if (next == .end or self.cancel.stopped() or last.stopReason == .@"error" or last.stopReason == .aborted or last.stopReason == .length) break;
            if (!more and next != .again) {
                // clear_queue can withdraw the sole reason for a new turn during preflight.
                if (self.pendingCount() == 0) break;
                if (can_continue) restart = .queued_turn;
            }
            trigger = tool_source;
            follow = !more;
        }
        try self.sink.endAgent(self.gpa, self.history.entries.items[base..], false);
        try self.finishRetry(attempt, if (self.cancel.stopped()) "Retry cancelled" else last.errorMessage orelse "Retry failed");
        return self.settleAnswer(last);
    }
    fn settleAnswer(self: *Session, last: msg.Message) !msg.Message {
        if (@hasDecl(@import("root"), "beforeSettlement")) @import("root").beforeSettlement();
        try self.sink.emit(.{ .type = .agent_settled, .aborted = last.stopReason == .aborted or self.cancel.stopped() });
        return last;
    }
};
