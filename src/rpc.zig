//! Pi modes/rpc/{rpc-mode,rpc-types}.ts (MIT, Earendil Inc.).
//! The command owner serves stdin during streaming. Only it writes protocol frames.
const std = @import("std");
const cli = @import("cli.zig");
const os = @import("platform.zig");
const modes = @import("modes.zig");
const ext = @import("extensions.zig");
const Session = @import("session.zig").Session;
const msg = @import("protocol/message.zig");
const events = @import("protocol/events.zig");
const wire = @import("protocol/wire.zig");
const limits = @import("limits.zig");
const views = @import("rpc_views.zig");
const Run = @import("run_channel.zig").Run;
const Journal = @import("store/journal.zig").Journal;
const branch = @import("store/branch.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub const Input = union(enum) { pass, handled, rewrite: Bytes, shutdown, confirm: struct { title: Bytes, message: Bytes } };
pub const Diagnostic = struct { type: Bytes, message: Bytes };
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    handlers: []const ext.Handler = &.{},
    factories: []const ext.Factory = &.{},
    input: ?*const fn (*anyopaque, Bytes) Input = null,
    answer: ?*const fn (*anyopaque, ?bool) void = null,
    beforeSwitch: ?*const fn (*anyopaque) bool = null,
    beforeFork: ?*const fn (*anyopaque, branch.Selection) bool = null,
    shutdown: ?*const fn (*anyopaque) void = null,
    detach: ?*const fn (*anyopaque) void = null,
    /// Results borrow the shared host through shutdown, not an individual session.
    diagnostics: ?*const fn (*anyopaque) []const Diagnostic = null,
    shutdown_on_bind: bool = false,
};
pub const Defaults = struct {
    model: Bytes,
    thinking: Bytes,
    explicit_model: bool,
    explicit_thinking: bool,
    // Scope order chooses a fresh session, never a restored branch without a model entry.
    unscoped_model: Bytes,
    unscoped_thinking: Bytes,
};
const scope = @import("models/scope.zig");
pub const Options = struct {
    defaults: Defaults,
    models: []const scope.Member,
    scoped: bool,
    hooks: Hooks,
};
const Kind = enum { prompt, steer, follow_up, abort, clear_queue, new_session, switch_session, fork, clone, get_fork_messages, get_tree, set_session_name, rho_navigate_tree, compact, get_state, get_messages, get_entries, get_last_assistant_text, get_session_stats, export_html, rho_export_jsonl, set_steering_mode, set_follow_up_mode, set_thinking_level, cycle_thinking_level, get_available_thinking_levels, get_commands, set_auto_retry, abort_retry, set_auto_compaction, rho_reload, get_available_models, set_model, cycle_model };
const Reply = struct {
    out: *modes.Output,
    id: ?Bytes,
    command: Bytes,
    answered: bool = false,
    busy_generation: ?u64 = null,
    fn hold(self: Reply) !Reply {
        var copy = self;
        copy.command = @tagName(std.meta.stringToEnum(Kind, self.command).?);
        if (self.id) |id| copy.id = try self.out.session.gpa.dupe(u8, id);
        return copy;
    }
    fn release(self: Reply) void {
        if (self.id) |id| self.out.session.gpa.free(id);
    }
    fn envelope(self: Reply, data: anytype) struct { type: enum { response } = .response, id: ?Bytes, command: Bytes, success: bool = true, data: @TypeOf(data) } {
        return .{ .id = self.id, .command = self.command, .data = data };
    }
    pub fn checkData(self: Reply, data: anytype) !void {
        try wire.checkFrame(self.out.session.gpa, self.envelope(data));
    }
    fn success(self: *Reply, data: anytype) !void {
        self.answered = true;
        try self.out.line(self.envelope(data));
    }
    fn disposition(self: *Reply, value: enum { started, queued, handled }) !void {
        try self.success(.{ .disposition = value });
    }
    fn fail(self: *Reply, reason: Bytes) !void {
        self.answered = true;
        try self.out.line(.{ .type = .response, .id = self.id, .command = self.command, .success = false, .@"error" = reason });
    }
};

fn required(value: Value, key: Bytes) !Bytes {
    return try wire.str(value, key) orelse error.MissingField;
}
fn userBlocks(a: Allocator, value: Value, text: Bytes) ![]msg.Block {
    var parts: std.ArrayList(msg.Block) = .empty;
    try parts.append(a, .{ .text = text });
    if (wire.field(value, "images")) |images| {
        if (images != .array or images.array.items.len >= limits.max.blocks) return error.InvalidImages;
        for (images.array.items) |image| {
            if (!eq(try required(image, "type"), "image")) return error.InvalidImages;
            const item = try @import("attachments.zig").fromEncoded(a, try required(image, "data"), try required(image, "mimeType"));
            try parts.append(a, .{ .image = item });
        }
    }
    if (text.len == 0 and parts.items.len == 1) return error.MissingPrompt;
    return parts.items;
}

const Question = struct { reply: Reply, key: [32]u8, ticket: ext.Ticket };
const Replacement = struct {
    root: @import("platform/path.zig").Root,
    next: ?Journal,
    history: msg.History,
    model: Bytes,
    virtual: bool = false,
    thinking: Bytes,
    system: Bytes,
    extensions: ext.Generation = .{},

    fn deinit(self: *Replacement, gpa: Allocator) void {
        self.extensions.deinit(gpa);
        self.root.close();
        if (self.next) |*j| j.deinit();
        self.history.deinit(gpa);
    }
};

// Exactly one validated command may wait for a cancelled refresh. Never replay
// the input hook or reopen a different session by resolving its prefix again.
const Handoff = struct {
    reply: Reply,
    action: Action,
    const Action = union(enum) { input: struct { entry: msg.Entry, delivery: ?Session.Delivery }, replace: Replacement, reload };
    fn deinit(self: *Handoff) void {
        switch (self.action) {
            .replace => |*candidate| candidate.deinit(self.reply.out.session.gpa),
            .input => |input| input.entry.pool.deinit(),
            .reload => {},
        }
        self.reply.release();
    }
};
const Controller = struct {
    out: *modes.Output,
    s: *Session,
    // The transport stays fixed even while a worker replaces its model in prepareNext.
    transport: Bytes,
    job: Run,
    options: Options,
    queued: usize = 0,
    settled: bool = true,
    auto_compacting: bool = false,
    fatal: bool = false,
    closing: bool = false,
    question: ?Question = null,
    preflight: ?Reply = null,
    change: ?Reply = null,
    change_abort: ?Reply = null,
    handoff: ?Handoff = null,
    reported: std.ArrayList(Diagnostic) = .empty,
    base: ext.Registration,
    loaded: ext.Generation = .{},

    fn unload(self: *Controller) void {
        self.out.extensions.invalidate();
        self.out.extensions.handlers = &.{};
        if (self.loaded.pool != null) self.s.registry = self.base.registry;
        self.loaded.deinit(self.s.gpa);
    }

    fn stage(self: *Controller) !ext.Generation {
        return ext.Generation.init(self.s.gpa, self.base, self.s.cwd, self.options.hooks.factories);
    }

    fn checkGeneration(self: *Controller, next: ext.Generation, system: Bytes, history: *const msg.History) !void {
        try next.checkSystem(self.s.gpa, system);
        try next.checkDelta(self.s.gpa, history.entries.items, .pin(&self.s.cwd, &self.s.writes));
    }

    fn activate(self: *Controller, next: *ext.Generation) void {
        std.mem.swap(ext.Generation, &self.loaded, next);
        if (self.loaded.pool != null) self.s.registry = self.loaded.registration.registry;
        self.out.extensions.handlers = self.loaded.registration.handlers;
    }

    fn bind(self: *Controller) !void {
        try self.out.bind();
        const hooks = self.options.hooks;
        const diagnostics = if (hooks.diagnostics) |get| get(hooks.ctx.?) else &.{};
        for (diagnostics) |d| {
            for (self.reported.items) |prior| {
                if (eq(prior.type, d.type) and eq(prior.message, d.message)) break;
            } else {
                try limits.check(self.reported.items.len, 1, limits.max.events);
                try self.reported.append(self.s.gpa, d);
                try os.write(2, "rho: ");
                try os.write(2, d.type);
                try os.write(2, ": ");
                try os.write(2, d.message);
                try os.write(2, "\n");
            }
        }
        if (hooks.shutdown_on_bind) self.closing = true;
    }
    fn queueEvent(self: *Controller, force: bool) !void {
        if (!force and self.s.pendingCount() == self.queued) return;
        var pool = std.heap.ArenaAllocator.init(self.s.gpa);
        defer pool.deinit();
        const q = try self.s.queueSnapshot(pool.allocator(), null);
        self.queued = q.steering.len + q.followUp.len;
        try self.out.line(q.event());
    }
    fn take(self: *Controller) !?Run.Packet {
        if (self.preflight) |pending| {
            self.preflight = null;
            var reply = pending;
            defer reply.release();
            const first = self.job.next() catch |err| {
                try reply.fail(@errorName(err));
                if (self.job.active() or @import("providers/request.zig").fatal(err)) {
                    self.fatal = true;
                    return err;
                }
                return null;
            };
            if (first == null or first.? != .event or first.?.event.type != .agent_start) {
                self.fatal = true;
                return error.MissingStart;
            }
            try reply.disposition(.started);
            self.settled = false;
            return first;
        }
        return self.job.next() catch |err| {
            const recoverable = !self.settled and self.job.recoverable(err);
            if (recoverable) try self.queueEvent(false);
            if (!self.settled) try self.out.line(.{ .type = .agent_settled, .aborted = true, .@"error" = @errorName(err), .requestOutcomeUnknown = if (!self.job.active() and self.s.request_uncertain) @as(?bool, true) else null });
            self.settled = true;
            if (recoverable) return null;
            self.fatal = true;
            return err;
        };
    }
    fn deliver(self: *Controller, event: events.Event) !void {
        errdefer self.fatal = true;
        if ((event.type == .agent_end and event.willRetry != true) or event.type == .agent_settled) self.out.stream.?.draining = true;
        if (event.type == .compaction_start) self.auto_compacting = true;
        if (event.type == .compaction_end) self.auto_compacting = false;
        if ((event.type == .compaction_start or event.type == .agent_start) and !self.s.cancel.stopped()) self.out.stream.?.draining = false;
        if (event.type == .agent_settled) try self.queueEvent(false);
        const sink: events.Sink = .{ .listeners = self.out.listeners };
        var projected = event;
        if (self.loaded.pool != null and event.type == .agent_end) {
            // The per-message events already delivered the complete run.
            _ = wire.frameCost(self.s.gpa, event) catch |err| switch (err) {
                error.LimitExceeded => {
                    projected.messages = &.{};
                    projected.errorMessage = "Aggregate omitted: use message_end events";
                },
                else => return err,
            };
        }
        try sink.emit(projected);
        if (event.type == .message_start) try self.queueEvent(false);
        if (event.type == .turn_end or event.type == .entry_appended or event.type == .compaction_end) {
            const io = self.out.stream.?;
            // Include commands prefetched while answering queries at the boundary,
            // but do not let a continuously writing client hold the worker forever.
            for (0..limits.max.events) |_| {
                if (!try io.beforeContinuation()) break;
                try self.dispatchBuffered();
            }
        }
        if (event.type == .agent_settled) self.settled = true;
        self.job.release();
    }
    fn startChange(self: *Controller, r: *Reply, action: Session.Action) !void {
        const pending = try r.hold();
        self.job.startChange(action) catch |err| {
            pending.release();
            return err;
        };
        self.change = pending;
        self.out.stream.?.started(action == .stats);
        switch (action) {
            .warm => unreachable, // Scheduled by the owner, never a client command.
            .stats, .export_file => {},
            .compact => try self.out.line(.{ .type = .compaction_start, .reason = .manual }),
            .tree => |tree| if (tree.summary != null) try self.out.line(.{ .type = .branch_summary_start, .targetId = tree.id }),
        }
    }
    fn finishChange(self: *Controller) !void {
        var reply = self.change.?;
        self.change = null;
        const action = self.job.change.?.action;
        const compact = action == .compact;
        const summarizing = action == .tree and action.tree.summary != null;
        const previous = self.job.change.?.previous;
        defer reply.release();
        const result = self.job.finishChange() catch |err| {
            if (compact) {
                try self.out.line(.{ .type = .compaction_end, .reason = .manual, .aborted = err == error.Aborted, .willRetry = false, .errorMessage = @errorName(err), .usage = self.job.change_usage, .requestOutcomeUnknown = if (!self.job.active() and self.s.request_uncertain) @as(?bool, true) else null });
                if (!self.job.active()) self.s.request_uncertain = false;
            } else if (action == .tree) {
                if (summarizing) {
                    try self.out.line(.{ .type = .branch_summary_end, .aborted = err == error.Aborted, .errorMessage = @errorName(err), .usage = self.job.change_usage, .requestOutcomeUnknown = if (!self.job.active() and self.s.request_uncertain) @as(?bool, true) else null });
                    if (!self.job.active()) self.s.request_uncertain = false;
                }
                if (err == error.Aborted) return reply.success(.{ .cancelled = true, .aborted = true });
            }
            try reply.fail(@errorName(err));
            if (self.job.fatalChange(action, err)) return err;
            return;
        };
        defer result.deinit(self.s.gpa);
        if (action == .export_file) return reply.success(.{ .path = result.data.? });
        if (result.stats) |snapshot| {
            reply.checkData(snapshot.data) catch |err| return reply.fail(@errorName(err));
            return reply.success(snapshot.data);
        }
        if (compact) {
            const raw: wire.Raw = .{ .bytes = result.data.? };
            try self.out.line(.{ .type = .compaction_end, .reason = .manual, .aborted = false, .willRetry = false, .result = raw });
            return reply.success(raw);
        }
        const index = &self.s.journal.?.index;
        if (summarizing) try self.out.line(.{ .type = .branch_summary_end, .aborted = false, .generated = result.data != null, .usage = self.job.change_usage });
        if (previous != index.leaf()) try self.out.line(.{ .type = .session_tree, .previousLeafId = index.parentValue(previous), .leafId = index.parentValue(index.leaf()) });
        try reply.success(result.treeData());
    }
    fn failAppliedAbort(self: *Controller, err: anyerror) !void {
        const raw = self.out.stream.?.takeAbort() orelse return;
        var pool = std.heap.ArenaAllocator.init(self.s.gpa);
        defer pool.deinit();
        const command_data = try wire.parse(pool.allocator(), raw);
        var reply: Reply = .{ .out = self.out, .command = try required(command_data, "type"), .id = try wire.str(command_data, "id") };
        try reply.fail(@errorName(err));
    }
    fn finishAbort(self: *Controller, outcome: anyerror!void) !void {
        if (outcome) |_| {} else |err| {
            if (!self.out.broken) self.failAppliedAbort(err) catch {};
        }
        var reply = self.change_abort orelse return outcome;
        self.change_abort = null;
        defer reply.release();
        outcome catch |err| {
            if (err != error.WriteFailed) reply.fail(@errorName(err)) catch {};
            return err;
        };
        try reply.success(@as(?bool, null));
    }
    fn refreshing(self: *const Controller) bool {
        return self.job.change != null and self.job.change.?.action == .warm;
    }
    fn warmIn(self: *Controller) ?u32 {
        const w = self.s.warming orelse return null;
        if (self.job.active() or self.question != null or self.closing or !self.out.ready() or self.s.pendingCount() != 0) return null;
        return w.waitMs(self.s);
    }
    fn disarm(self: *Controller) void {
        if (self.job.active()) return;
        if (self.s.warming) |w| w.plan = null;
    }
    fn interruptWarm(self: *Controller, r: *Reply, action: Handoff.Action) !void {
        if (self.handoff != null or self.change_abort != null) return error.Busy;
        const held = try r.hold();
        errdefer held.release();
        self.s.gate.lock();
        defer self.s.gate.unlock();
        if (self.s.publishing) return error.Busy;
        self.handoff = .{ .reply = held, .action = action };
        self.s.cancel.stop();
    }
    fn resumeAfterWarm(self: *Controller) anyerror!void {
        const outcome = self.finishWarm();
        var pending = self.handoff orelse return outcome;
        self.handoff = null;
        defer pending.deinit();
        const r = &pending.reply;
        outcome catch |err| {
            if (!self.out.broken) r.fail(@errorName(err)) catch {};
            return err;
        };
        const io = self.out.stream.?;
        if (self.change_abort != null or io.draining or io.eof or self.closing or os.signalStatus() != 0) return r.fail("Aborted");
        const result = switch (pending.action) {
            .input => |input| self.deliverInput(r, input.entry.message, input.delivery),
            .replace => |*candidate| self.install(r, candidate, .{}),
            .reload => self.reload(r),
        };
        result catch |err| try self.failCommand(r, err);
    }
    fn startWarm(self: *Controller) !void {
        if (self.warmIn() != 0) return;
        // Do not issue a billable request if the host has already lost its event pipe.
        try self.out.line(.{ .type = .cache_warm_start });
        self.job.startChange(.warm) catch |err| {
            self.s.warming.?.plan = null;
            return self.out.line(.{ .type = .cache_warm_end, .success = false, .errorMessage = @errorName(err) });
        };
        self.out.stream.?.started(false);
    }
    fn finishWarm(self: *Controller) !void {
        const result = self.job.finishChange() catch |err| {
            if (self.job.active()) return err;
            self.s.warming.?.plan = null;
            const fatal = err == error.SessionWriteOutcomeUnknown or err == error.SessionSyncFailed;
            self.out.line(.{ .type = .cache_warm_end, .success = false, .aborted = err == error.Aborted, .errorMessage = @errorName(err), .requestOutcomeUnknown = if (self.s.request_uncertain) @as(?bool, true) else null }) catch |delivery| return if (fatal) err else delivery;
            self.s.request_uncertain = false;
            if (fatal) return err;
            return;
        };
        defer result.deinit(self.s.gpa);
        self.s.warming.?.plan = null;
        try self.out.line(.{ .type = .entry_appended, .entry = wire.Raw{ .bytes = result.data.? } });
        try self.out.line(.{ .type = .cache_warm_end, .success = true });
    }
    fn pump(self: *Controller) !void {
        if (self.refreshing()) return self.finishAbort(self.resumeAfterWarm());
        if (self.change != null) return self.finishAbort(self.finishChange());
        // Do not admit another prompt between the last continuation decision and settlement.
        while (self.take() catch |err| return self.finishAbort(err)) |packet| {
            if (packet == .confirmation) return self.finishAbort(error.ApprovalUnavailable);
            if (packet == .before_claim) {
                if (!self.s.cancel.stopped()) self.out.stream.?.draining = false;
                self.job.release();
                return;
            }
            const e = packet.event;
            const may_wait = e.type == .entry_appended and e.entry.? != .custom_message;
            try self.deliver(e);
            if (may_wait) return; // An edit or route state may precede a long, cancellable wait.
            switch (e.type) {
                .turn_end, .entry_appended, .agent_end, .agent_settled, .compaction_end => continue,
                else => return,
            }
        }
        try self.finishAbort({});
        // A fully delivered settlement and joined worker need no later pipe-loss warning.
        self.s.request_uncertain = false;
    }
    fn drain(self: *Controller) !void {
        while (self.job.active()) try self.pump();
    }
    fn abort(self: *Controller) !void {
        self.out.stream.?.draining = true;
        self.s.abort();
        try self.cancelQuestion();
        try self.drain();
        if (self.s.warming) |w| w.plan = null;
    }
    fn start(self: *Controller, r: *Reply, m: msg.Message) !void {
        if (self.s.journal) |j| try j.check();
        const pending = try r.hold();
        errdefer pending.release();
        try self.job.start(m);
        self.preflight = pending;
        self.out.stream.?.started(false);
    }
    fn ask(self: *Controller, r: *Reply, request: Input) !void {
        if (self.question != null) return error.UiRequestPending;
        var bytes: [16]u8 = undefined;
        std.c.arc4random_buf(&bytes, bytes.len);
        const key = std.fmt.bytesToHex(bytes, .lower);
        const ticket = self.out.extensions.ticket orelse return error.SessionChanged;
        self.question = .{ .reply = try r.hold(), .key = key, .ticket = ticket };
        try self.out.line(.{ .type = .extension_ui_request, .id = &key, .method = .confirm, .title = request.confirm.title, .message = request.confirm.message });
    }
    fn finishQuestion(self: *Controller, answer: ?bool, respond: bool) !void {
        var pending = self.question orelse return;
        self.question = null;
        defer pending.reply.release();
        if (!self.out.extensions.current(pending.ticket)) {
            if (respond) try pending.reply.fail("SessionChanged");
            return;
        }
        const hooks = self.options.hooks;
        if (hooks.answer) |f| f(hooks.ctx.?, answer);
        if (!respond) return;
        if (answer == null) return pending.reply.fail("Cancelled");
        try pending.reply.disposition(.handled);
    }
    fn cancelQuestion(self: *Controller) !void {
        try self.finishQuestion(null, true);
    }
    fn ui(self: *Controller, id: ?Bytes, value: Value) !void {
        const q = self.question orelse return;
        if (!eq(id orelse return, &q.key)) return;
        if (wire.field(value, "cancelled")) |v| if (v == .bool and v.bool) return self.cancelQuestion();
        if (wire.field(value, "confirmed")) |v| if (v == .bool) return self.finishQuestion(v.bool, true);
    }
    fn submit(self: *Controller, a: Allocator, r: *Reply, kind: Kind, v: Value) !void {
        var text = try required(v, "message");
        const parts = try userBlocks(a, v, text);
        const expand = wire.field(v, "expandPromptTemplates") orelse Value{ .bool = true };
        if (expand != .bool) return error.InvalidExpansionOption;
        const behavior = try wire.str(v, "streamingBehavior");
        if (behavior) |b| if (kind != .prompt or (!eq(b, "steer") and !eq(b, "followUp"))) return error.InvalidStreamingBehavior;
        // started and handled tie for the largest disposition. Check before any input side effect.
        try r.checkData(.{ .disposition = .started });
        if (r.busy_generation) |generation| if (generation != self.s.generation) return error.SessionChanged;
        const hooks = self.options.hooks;
        if (hooks.input) |f| {
            const action = f(hooks.ctx.?, text);
            switch (action) {
                .pass => {},
                .rewrite => |replacement| text = replacement,
                .confirm => return self.ask(r, action),
                .handled => return r.disposition(.handled),
                .shutdown => {
                    if (self.refreshing()) self.s.abort();
                    self.closing = true;
                    return r.disposition(.handled);
                },
            }
        }
        const intent: ?ext.Behavior = if (kind == .follow_up or eq(behavior orelse "", "followUp")) .followUp else if (kind == .steer or behavior != null) .steer else null;
        const input = try self.out.filter(a, text, parts[1..], intent) orelse return r.disposition(.handled);
        if (r.busy_generation) |generation| if (generation != self.s.generation) return error.SessionChanged;
        const start_now = kind == .prompt and (!self.job.active() or self.refreshing()) and r.busy_generation == null;
        if (kind == .prompt and !start_now and behavior == null) return error.Busy;
        const m = try self.out.prepareInput(a, input, expand.bool);
        const delivery: ?Session.Delivery = if (start_now) null else if (kind == .follow_up or eq(behavior orelse "", "followUp")) .follow_up else .steer;
        if (self.refreshing()) {
            const entry = try msg.Entry.init(self.s.gpa, m);
            errdefer entry.pool.deinit();
            if (delivery) |mode| try self.s.checkQueued(mode, &entry);
            return self.interruptWarm(r, .{ .input = .{ .entry = entry, .delivery = delivery } });
        }
        try self.deliverInput(r, m, delivery);
    }
    fn deliverInput(self: *Controller, r: *Reply, m: msg.Message, delivery: ?Session.Delivery) !void {
        const mode = delivery orelse {
            self.disarm();
            return self.start(r, m);
        };
        try self.s.queue(mode, m);
        self.disarm();
        try r.disposition(.queued);
        try self.queueEvent(true);
    }

    fn replace(self: *Controller, a: Allocator, r: *Reply, path: ?Bytes, selection: ?branch.Selection) !void {
        if (self.preflight != null) return error.Busy;
        if (!try self.out.extensions.allowChange(if (selection != null) .fork else if (path != null) .switch_session else .new_session)) return r.success(.{ .cancelled = true });
        const hooks = self.options.hooks;
        if (selection) |target| {
            if (hooks.beforeFork) |before| if (!before(hooks.ctx.?, target)) return r.success(.{ .cancelled = true });
        } else if (hooks.beforeSwitch) |before| {
            if (!before(hooks.ctx.?)) return r.success(.{ .cancelled = true });
        }
        const defaults = self.options.defaults;
        const sources = &self.out.sources.?.current;
        var candidate = Replacement{ .root = try @import("platform/path.zig").Root.launch(self.s.cwd), .next = null, .history = .{}, .model = defaults.model, .thinking = defaults.thinking, .system = sources.default_system };
        var deferred = false;
        defer if (!deferred) candidate.deinit(self.s.gpa);
        if (self.s.journal) |old| candidate.next = try Journal.init(self.s.gpa, old.location, old.cwd, null);
        var forked: branch.Result = .{};
        if (selection) |target| {
            if (candidate.next) |*j| {
                forked = try branch.prepare(a, self.s.journal.?, j, target, &candidate.history);
            } else {
                forked = try views.memoryFork(a, self.out, target, &candidate.history);
                candidate.model = self.s.model.id;
                candidate.thinking = self.s.model.thinking;
                candidate.system = self.s.system;
            }
        } else if (path) |target| {
            _ = try candidate.next.?.restore(target, &candidate.history);
            try candidate.next.?.warnDamaged();
        }
        if (path != null or (selection != null and candidate.next != null)) {
            const j = &candidate.next.?;
            const saved = j.saved;
            if (!defaults.explicit_model) {
                candidate.model = try saved.resumeModel(self.transport, defaults.unscoped_model);
                candidate.thinking = defaults.unscoped_thinking;
            }
            if (!defaults.explicit_thinking and saved.provider != null and eq(@tagName(saved.provider.?), self.transport)) if (saved.thinking) |level| {
                candidate.thinking = @tagName(level);
            };
            if (!eq(candidate.model, defaults.model)) candidate.system = try @import("resource_state.zig").instructions(j.pool.allocator(), sources.prefix, self.transport, candidate.model, self.s.cwd);
        }
        candidate.virtual = try @import("models/virtual.zig").selection(self.s.router, self.transport, candidate.model, if (candidate.next) |*j| j.saved else null, defaults.explicit_model);
        candidate.extensions = try self.stage();
        try self.checkGeneration(candidate.extensions, candidate.system, &candidate.history);
        if (os.signalStatus() != 0) return error.Aborted;
        if (self.refreshing()) {
            std.debug.assert(selection == null);
            try self.interruptWarm(r, .{ .replace = candidate });
            deferred = true;
            return;
        }
        try self.install(r, &candidate, forked);
    }
    fn install(self: *Controller, r: *Reply, candidate: *Replacement, forked: branch.Result) !void {
        const hooks = self.options.hooks;
        try self.abort();
        try candidate.root.verify();
        if (candidate.next) |*j| try j.check();
        if (os.signalStatus() != 0) return error.Aborted;
        if (forked.conversation) {
            try self.s.journal.?.check();
            try candidate.next.?.publishFork(&.{});
        }
        // From here on the old runtime cannot be used to recover a failed binding.
        self.fatal = true;
        if (hooks.shutdown) |f| f(hooks.ctx.?);
        self.unload();
        self.s.sink = .{};
        if (hooks.detach) |f| f(hooks.ctx.?);
        try self.s.install(&candidate.history, if (candidate.next) |*j| j else null);
        self.s.model.id = candidate.model;
        scope.configureImages(self.options.models, &self.s.model);
        self.s.model.virtual = candidate.virtual;
        self.s.model.thinking = candidate.thinking;
        self.s.system = candidate.system;
        try self.queueEvent(false);
        self.activate(&candidate.extensions);
        try self.bind();
        self.fatal = false;
        try r.success(.{ .cancelled = false, .text = forked.text });
    }
    fn reload(self: *Controller, r: *Reply) !void {
        const sources = self.out.sources.?;
        if (self.s.busy() or self.s.pendingCount() != 0) return error.Busy;
        var next = self.stage() catch |err| {
            sources.invalidate(self.s);
            self.unload();
            return err;
        };
        defer next.deinit(self.s.gpa);
        sources.reload(self.s) catch |err| {
            self.unload();
            return err;
        };
        self.checkGeneration(next, self.s.system, &self.s.history) catch |err| {
            sources.invalidate(self.s);
            self.unload();
            return err;
        };
        self.activate(&next);
        self.out.extensions.bind();
        const catalog = sources.current.catalog;
        try r.success(.{ .count = catalog.invocations().len, .warnings = catalog.warnings });
    }
    fn execute(self: *Controller, a: Allocator, r: *Reply, kind: Kind, v: Value) !void {
        if (self.closing and kind != .abort) return error.ShuttingDown;
        if (!self.out.ready()) switch (kind) {
            .get_state, .get_messages, .get_entries, .get_last_assistant_text, .export_html, .rho_export_jsonl, .abort, .clear_queue, .rho_reload => {},
            else => return error.ResourceReloadRequired,
        };
        if (self.handoff != null) switch (kind) {
            .abort, .get_state, .get_messages, .get_entries, .get_last_assistant_text, .get_commands, .get_available_thinking_levels, .get_available_models => {},
            else => return error.Busy,
        };
        if (kind == .rho_reload) {
            if (r.id) |id| if (id.len > 4096) return error.InvalidReloadId;
            if (self.refreshing() and r.busy_generation == null and self.question == null and self.s.pendingCount() == 0) return self.interruptWarm(r, .reload);
        }
        if (self.change != null) switch (kind) {
            .abort, .get_state, .get_commands, .get_available_thinking_levels, .get_available_models => {},
            else => return error.Busy,
        };
        // Full tree reads and branch changes must not delay a question, drop
        // accepted input or take effect from a command overtaken by cancellation.
        switch (kind) {
            .compact, .get_tree, .get_session_stats, .export_html, .rho_export_jsonl, .set_session_name, .rho_navigate_tree, .rho_reload, .fork, .clone, .set_model, .cycle_model => if (self.job.active() or r.busy_generation != null or self.question != null or self.s.pendingCount() != 0) return error.Busy,
            else => {},
        }
        switch (kind) {
            .prompt, .steer, .follow_up => try self.submit(a, r, kind, v),
            .abort => {
                // A checkpoint can already be in fsync. Do not block state queries
                // or claim a cancellation outcome before that worker has joined.
                if (self.change_abort != null) return error.AlreadyAborting;
                if (self.change != null or self.auto_compacting or self.refreshing()) {
                    self.change_abort = try r.hold();
                    self.s.abort();
                    try self.cancelQuestion();
                    return;
                }
                try self.abort();
                try r.success(@as(?bool, null));
            },
            .set_auto_compaction => {
                if (self.job.active() or r.busy_generation != null) return error.Busy;
                const enabled = wire.field(v, "enabled") orelse return error.MissingField;
                if (enabled != .bool) return error.InvalidCompactionSettings;
                if (enabled.bool) try self.s.compaction.validate();
                self.disarm();
                self.s.compaction.enabled = enabled.bool;
                try r.success(@as(?bool, null));
            },
            .set_auto_retry => {
                if (self.job.active() or r.busy_generation != null) return error.Busy;
                const enabled = wire.field(v, "enabled") orelse return error.MissingField;
                if (enabled != .bool) return error.InvalidRetrySetting;
                self.s.retry_policy.enabled = enabled.bool;
                try r.success(@as(?bool, null));
            },
            .abort_retry => {
                _ = self.s.abortRetry();
                try r.success(@as(?bool, null));
            },
            .clear_queue => {
                const removed = try self.s.queueSnapshot(a, r);
                // A preflight may return its claim after clear, replacing the same number of inputs.
                try self.queueEvent(removed.steering.len != 0 or removed.followUp.len != 0);
                try r.success(removed);
            },
            .get_state => {
                var state = try views.state(a, self.out, self.job.active() and self.change == null and !self.refreshing(), self.preflight != null);
                if (self.s.warming != null) {
                    const delay = self.warmIn();
                    state.cacheWarming = .{ .state = if (self.refreshing()) .refreshing else if (delay != null) .scheduled else .inactive, .nextInMs = delay };
                }
                state.isCompacting = self.auto_compacting;
                if (self.change != null) switch (self.job.change.?.action) {
                    .warm => unreachable,
                    .stats => state.isReadingStats = true,
                    .export_file => state.isExporting = true,
                    .compact => state.isCompacting = true,
                    .tree => |tree| {
                        state.isNavigating = true;
                        state.isCompacting = tree.summary != null;
                    },
                };
                try r.success(state);
            },
            .export_html, .rho_export_jsonl => {
                const name = if (wire.field(v, "outputPath") != null) try required(v, "outputPath") else null;
                const meta = wire.field(v, "presentation") orelse Value{ .bool = false };
                if (meta != .bool) return error.InvalidExportFormat;
                const dest = try @import("store/export.zig").Destination.choose(a, self.out.sources.?.agent_path, name, if (kind == .export_html) .html else .jsonl, meta.bool);
                try r.checkData(.{ .path = dest.path });
                try self.startChange(r, .{ .export_file = dest });
            },
            .get_session_stats => try self.startChange(r, .stats),
            .get_tree => try r.success(try @import("rpc_tree.zig").build(a, self.out)),
            .set_session_name => {
                try self.s.rename(try cli.trimPipe(try required(v, "name")));
                try r.success(@as(?bool, null));
            },
            .rho_navigate_tree => {
                const summarize = wire.field(v, "summarize") orelse Value{ .bool = false };
                const customize = wire.field(v, "replaceInstructions") orelse Value{ .bool = false };
                if (summarize != .bool or customize != .bool) return error.InvalidSummaryOptions;
                const instructions = try wire.str(v, "customInstructions");
                if (!summarize.bool and (customize.bool or instructions != null)) return error.InvalidSummaryOptions;
                const label = if (wire.field(v, "label") != null) try cli.trimPipe(try required(v, "label")) else null;
                // Count the escaped request ID and response envelope; the worker
                // checks the exact returned data before committing a new branch.
                const overhead = try wire.encodedSize(.{ .type = .response, .id = r.id, .command = r.command, .success = true, .data = .{} }) - 2;
                try self.startChange(r, .{ .tree = .{ .id = try required(v, "entryId"), .label = label, .summary = if (summarize.bool) try cli.trimPipe(instructions orelse "") else null, .replace = customize.bool, .reply_budget = limits.max.frame -| overhead } });
            },
            .compact => try self.startChange(r, .{ .compact = try wire.str(v, "customInstructions") orelse "" }),
            .get_messages => try r.success(.{ .messages = try views.messages(a, self.s) }),
            .get_entries => try r.success(try views.entries(a, self.out, try wire.str(v, "since"))),
            .get_last_assistant_text => try r.success(.{ .text = if (try views.last(a, self.s)) |text| Value{ .string = text } else Value.null }),
            .rho_reload => {
                self.disarm();
                try self.reload(r);
            },
            .get_commands => {
                const data = .{ .commands = self.out.sources.?.current.catalog.invocations() };
                try r.checkData(data);
                try r.success(data);
            },
            .new_session, .switch_session => try self.replace(a, r, try @import("rpc_io.zig").target(a, v, kind == .new_session, self.s), null),
            .get_fork_messages => try r.success(.{ .messages = try views.forkMessages(a, self.out, self.job.active()) }),
            .fork, .clone => {
                const target: branch.Selection = if (kind == .clone) .{ .entryId = try views.currentId(a, self.out), .position = .at } else .{
                    .entryId = try required(v, "entryId"),
                    .position = if (wire.field(v, "position") != null) std.meta.stringToEnum(branch.Position, try required(v, "position")) orelse return error.InvalidForkPosition else .before,
                };
                try self.replace(a, r, null, target);
            },
            .set_steering_mode, .set_follow_up_mode => {
                const mode = std.meta.stringToEnum(cli.QueueMode, try required(v, "mode")) orelse return error.InvalidQueueMode;
                self.s.setQueueMode(if (kind == .set_steering_mode) .steer else .follow_up, mode == .all);
                try r.success(@as(?bool, null));
            },
            .get_available_models => {
                const models = try a.alloc(views.Model, self.options.models.len);
                for (models, self.options.models) |*model, entry| model.* = .{ .provider = self.transport, .id = entry.id };
                const data = .{ .models = models };
                try r.checkData(data);
                try r.success(data);
            },
            .set_model => {
                const provider = try required(v, "provider");
                const id = try required(v, "modelId");
                if (!eq(provider, self.transport)) return error.ProviderMismatch;
                for (self.options.models) |entry| {
                    if (!eq(entry.id, id)) continue;
                    const model = views.Model{ .provider = provider, .id = entry.id };
                    try r.checkData(model);
                    try self.out.sources.?.switchWithExtensions(self.s, entry, self.loaded);
                    return r.success(model);
                }
                return error.ModelNotFound;
            },
            .cycle_model => {
                const entry = scope.next(self.options.models, self.s.model.id) orelse return r.success(@as(Value, .null));
                const model = views.Model{ .provider = self.transport, .id = entry.id };
                const data = .{ .model = model, .thinkingLevel = entry.thinking, .isScoped = self.options.scoped };
                try r.checkData(data);
                try self.out.sources.?.switchWithExtensions(self.s, entry, self.loaded);
                try r.success(data);
            },
            .get_available_thinking_levels => try r.success(.{ .levels = std.enums.values(cli.Thinking) }),
            .set_thinking_level, .cycle_thinking_level => {
                if (self.job.active() or r.busy_generation != null) return error.Busy;
                if (kind == .set_thinking_level) {
                    const level = std.meta.stringToEnum(cli.Thinking, try required(v, "level")) orelse return error.InvalidThinkingLevel;
                    self.disarm();
                    self.s.model.thinking = @tagName(level);
                    try r.success(@as(?bool, null));
                } else {
                    const levels = std.enums.values(cli.Thinking);
                    const current = std.meta.stringToEnum(cli.Thinking, self.s.model.thinking) orelse return error.InvalidThinkingLevel;
                    self.disarm();
                    self.s.model.thinking = @tagName(levels[(@as(usize, @backingInt(current)) + 1) % levels.len]);
                    try r.success(.{ .level = self.s.model.thinking });
                }
            },
        }
    }
    // beforeContinuation excludes commands that would wait for the current event's owner.
    fn dispatchBuffered(self: *Controller) anyerror!void {
        const frame = self.out.stream.?.pop() orelse return error.MissingCommand;
        defer self.s.gpa.free(frame.payload);
        try self.command(frame.busy_generation, frame.payload, frame.retry_cancelled);
    }
    fn command(self: *Controller, busy_generation: ?u64, payload: Bytes, retry_cancelled: bool) !void {
        var pool = std.heap.ArenaAllocator.init(self.s.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        var reply: Reply = .{ .out = self.out, .id = null, .command = "parse", .busy_generation = busy_generation };
        const v = wire.parse(a, payload) catch |err| {
            if (err == error.OutOfMemory) return err;
            return reply.fail("Invalid JSON command");
        };
        reply.id = @import("rpc_io.zig").replyId(self.s.gpa, v) catch |err| {
            if (err == error.OutOfMemory) return err;
            return reply.fail("Invalid id");
        };
        reply.command = required(v, "type") catch return reply.fail("Missing command type");
        if (retry_cancelled) return reply.success(@as(?bool, null));
        if (eq(reply.command, "extension_ui_response")) return self.ui(reply.id, v);
        const kind = std.meta.stringToEnum(Kind, reply.command) orelse return reply.fail("Unsupported RPC command");
        self.execute(a, &reply, kind, v) catch |err| try self.failCommand(&reply, err);
    }
    fn failCommand(self: *Controller, reply: *Reply, err: anyerror) !void {
        if (err == error.WriteFailed or reply.answered) return err;
        try reply.fail(@errorName(err));
        if (self.fatal or err == error.OutOfMemory or err == error.SessionWriteOutcomeUnknown or err == error.SessionSyncFailed) return err;
    }
};

pub fn serve(out: *modes.Output, options: Options) !void {
    // Stalled stdout must not hold a tool or model open forever. Restore inherited flags on exit.
    const sys = @import("system");
    const flags = std.c.fcntl(1, sys.F_GETFL);
    if (flags < 0) return error.WriteFailed;
    const change = std.c.isatty(1) == 0 and flags & sys.O_NONBLOCK == 0;
    if (change and std.c.fcntl(1, sys.F_SETFL, @as(c_int, flags | sys.O_NONBLOCK)) < 0) return error.WriteFailed;
    defer if (change) {
        _ = std.c.fcntl(1, sys.F_SETFL, flags);
    };
    const s = out.session;
    s.check_tool_frames = options.hooks.factories.len != 0;
    defer s.check_tool_frames = false;
    var self: Controller = .{ .out = out, .s = s, .transport = s.model.provider, .job = .{ .session = s }, .options = options, .base = .{ .handlers = options.hooks.handlers, .registry = s.registry } };
    defer self.unload();
    defer self.reported.deinit(s.gpa);
    defer if (self.handoff) |*pending| pending.deinit();
    defer if (self.preflight) |r| r.release();
    defer if (self.change) |r| r.release();
    defer if (self.change_abort) |r| r.release();
    defer self.finishQuestion(null, false) catch {};
    const outcome = drive(&self);
    if (self.job.deinit()) |err| switch (err) {
        error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.StagingCleanupFailed, error.ProcessOutcomeUnknown, error.SessionWriteOutcomeUnknown, error.SessionSyncFailed => return err,
        else => {},
    };
    return outcome;
}

fn drive(self: *Controller) !void {
    const Stream = @import("rpc_io.zig").Stream;
    var io = Stream.init(self.s);
    defer io.deinit();
    self.out.stream = &io;
    defer self.out.stream = null;
    var initial = try self.stage();
    defer initial.deinit(self.s.gpa);
    try self.checkGeneration(initial, self.s.system, &self.s.history);
    self.activate(&initial);
    try self.bind();
    while (!self.closing or self.job.active() or self.question != null) {
        if (io.overloaded) {
            io.overloaded = false;
            try os.write(2, "rho: RPC input backlog full during output backpressure; cancelled active run\n");
        }
        switch (try self.job.wait(0, io.buffered(), self.warmIn())) {
            .timer => try self.startWarm(),
            .event => try self.pump(),
            .stop => break,
            .input => {
                if (io.count == 0 and !io.eof) io.receive() catch |err| {
                    if (err == error.Aborted) break;
                    return err;
                };
                if (io.count != 0) try self.dispatchBuffered() else if (io.eof) break;
            },
        }
    }
    // Closing the input of a one-shot read still expects its response.
    if (io.eof and io.finish_on_eof and self.change != null) return self.drain();
    try self.abort();
}

test {
    _ = views;
    _ = Run;
}
