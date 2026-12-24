//! Only the terminal owner can publish or apply an answer. A cancelled scan may finish last.
// Pi tui/src/components/editor.ts:requestAutocomplete, isAutocompleteRequestCurrent (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const Catalog = @import("../resources.zig").Catalog;
const Editor = @import("editor.zig").Editor;
const candidates = @import("candidates.zig");
const sessions = @import("../store/session_search.zig");
const Bytes = []const u8;

pub const Update = enum { none, waiting, menu, applied, empty, busy, too_many, large_directory, unavailable, invalid_query, search_limit };

// A blocked kernel lookup can outlive the CLI owner. Copy the policy's paths, never credentials.
fn ownFiles(a: std.mem.Allocator, files: tree.CredentialFiles) !tree.CredentialFiles {
    const policy = files.policy orelse return .{};
    const roots = try a.dupe(tree.CredentialFiles.Name, policy.roots);
    for (roots) |*entry| entry.directory = try a.dupe(u8, entry.directory);
    const names = try a.alloc([:0]const u8, policy.sidecars.len);
    for (names, policy.sidecars) |*name, source| name.* = try a.dupeSentinel(u8, source, 0);
    const saved = try a.create(tree.CredentialFiles.Policy);
    saved.* = .{ .roots = roots, .sidecars = names };
    return .{ .policy = saved };
}

const Job = struct {
    gpa: std.mem.Allocator,
    pool: std.heap.ArenaAllocator,
    id: u64 = 0,
    version: u64 = 0,
    text: Bytes = "",
    cursor: usize = 0,
    token: candidates.Token = undefined,
    request: ?struct { cwd: Bytes, agent: Bytes, options: sessions.Options } = null,
    anchor: ?candidates.SessionKey = null,
    whole_command: bool = false,
    items: []const candidates.Item = &.{},
    thread: ?std.Thread = null,
    cancel: os.Cancel = .{},
    phase: std.atomic.Value(enum(u8) { running, finished, abandoned }) = .init(.running),
    wake: c_int = -1,
    failure: ?anyerror = null,

    fn current(self: *const Job, id: u64, editor: *const Editor) bool {
        return self.id == id and !self.cancel.stopped() and self.version == editor.version and self.cursor == editor.cursor and std.mem.eql(u8, self.text, editor.text.items);
    }
    fn release(self: *Job) void {
        std.debug.assert(self.thread == null);
        if (self.wake >= 0) _ = std.c.close(self.wake);
        self.pool.deinit();
        self.gpa.destroy(self);
    }
    fn finishScan(self: *Job) void {
        // After this exchange only the party that observed the other's handoff owns the job.
        if (self.phase.swap(.finished, .acq_rel) == .abandoned) self.release();
    }
    fn scan(self: *Job, cwd: Bytes, files: tree.CredentialFiles, notify: c_int) void {
        // Closing the sole writer wakes poll without a blocking write or a periodic timer.
        defer _ = std.c.close(notify);
        defer self.finishScan();
        self.items = candidates.paths(self.pool.allocator(), self.token, cwd, files, &self.cancel) catch |err| {
            self.failure = err;
            return;
        };
        if (@hasDecl(@import("root"), "completionReady")) @import("root").completionReady(self.id);
    }
    fn launchSessions(self: *Job) !void {
        const pair = try os.signalPipe();
        self.wake = pair[0];
        errdefer _ = std.c.close(pair[1]);
        self.thread = try std.Thread.spawn(.{}, Job.scanSessions, .{ self, pair[1] });
    }
    fn scanSessions(self: *Job, notify: c_int) void {
        defer _ = std.c.close(notify);
        defer self.finishScan();
        const request = self.request.?;
        self.sessionItems(request.cwd, request.agent, request.options) catch |err| {
            self.failure = err;
        };
    }
    fn sessionItems(self: *Job, cwd: Bytes, agent: Bytes, options: sessions.Options) !void {
        const a = self.pool.allocator();
        const user = try @import("../store/directory.zig").Location.agent(a, cwd, agent) orelse return error.NoUserState;
        const hits = try sessions.search(a, self.gpa, user, cwd, options, &self.cancel);
        const items = try a.alloc(candidates.Item, @min(hits.len, 256));
        for (hits[0..items.len], items) |hit, *item| {
            const name = if (hit.name.len == 0) "(untitled)" else try std.json.Stringify.valueAlloc(a, hit.name, .{});
            item.* = .{ .value = if (options.all)
                try a.print("{s}  {s}  {s}", .{ name, hit.id, try std.json.Stringify.valueAlloc(a, hit.cwd, .{}) })
            else
                try a.print("{s}  {s}", .{ name, hit.id }) };
            item.session = .{ .id = hit.id, .cwd = hit.cwd };
        }
        self.items = items;
    }
};

/// The old slot can be winding down while the new one runs. Never reuse a live slot.
pub const Picker = struct {
    // Only slots 0 and 1 can run. A third scope change replaces the queued request.
    const queued = 2;
    slots: [queued + 1]?*Job = @splat(null),
    active: ?usize = null,
    sequence: u64 = 0,
    selected: usize = 0,
    browsed: bool = false,
    missing: bool = false,
    displayed: ?u64 = null,

    /// Exit only: never wait indefinitely for an uninterruptible, read-only filesystem call.
    pub fn deinit(self: *Picker) bool {
        var joined = true;
        for (self.slots) |maybe| if (maybe) |job| job.cancel.stop();
        for (self.slots) |maybe| {
            const job = maybe orelse continue;
            if (job.thread) |thread| {
                var fd = std.c.pollfd{ .fd = job.wake, .events = std.c.POLL.IN, .revents = 0 };
                if (job.phase.load(.acquire) == .running) _ = std.c.poll(@ptrCast(&fd), 1, 100);
                job.thread = null;
                if (job.phase.load(.acquire) == .finished) {
                    thread.join();
                } else {
                    joined = false;
                    thread.detach();
                    if (job.phase.swap(.abandoned, .acq_rel) == .running) continue;
                }
            }
            job.release();
        }
        self.* = .{};
        return joined;
    }
    pub fn dismiss(self: *Picker) void {
        const i = self.active orelse return;
        const job = self.slots[i].?;
        self.active = null;
        job.cancel.stop();
        if (job.thread == null) {
            self.slots[i] = null;
            job.release();
        }
    }
    pub fn waiting(self: *const Picker) bool {
        return self.active == queued or self.slots[self.active orelse return false].?.thread != null;
    }
    pub fn watch(self: *const Picker, i: usize, partial: bool) c_int {
        const job = self.slots[i] orelse return -1;
        return if (job.thread == null or (partial and self.active == i)) -1 else job.wake;
    }
    pub fn choices(self: *const Picker) []const candidates.Item {
        const job = self.slots[self.active orelse return &.{}].?;
        return if (job.thread == null) job.items else &.{};
    }
    pub fn sessionScope(self: *const Picker) ?bool {
        const job = self.slots[self.active orelse return null].?;
        return if (job.request) |request| request.options.all else null;
    }
    pub fn sessionLabel(self: *const Picker, editor: *const Editor) ?Bytes {
        const job = self.slots[self.active orelse return null].?;
        if (job.request == null or self.waiting() or self.missing or !job.current(self.sequence, editor) or self.selected >= job.items.len) return null;
        return job.items[self.selected].value;
    }
    pub fn draw(self: *Picker, term: *const @import("../platform/tty.zig").Terminal, gpa: std.mem.Allocator, width: usize) !void {
        try self.drawChoice(term, gpa, width);
        self.displayed = self.sequence;
    }
    fn drawChoice(self: *const Picker, term: *const @import("../platform/tty.zig").Terminal, gpa: std.mem.Allocator, width: usize) !void {
        if (self.missing) {
            const note = "Selection gone - use Up/Down";
            return term.write(note[0..@min(note.len, width)]);
        }
        const items = self.choices();
        const index = self.selected;
        var buf: [32]u8 = undefined;
        const counter = try std.fmt.bufPrint(&buf, "[{d}/{d}] ", .{ index + 1, items.len });
        const head = if (counter.len + 4 <= width) counter else "";
        try term.write(head);
        var label = Editor{ .gpa = gpa };
        defer label.deinit();
        try label.loadDraft(items[index].label orelse std.mem.trimEnd(u8, items[index].value, " "));
        label.cursor = 0;
        const room = width - head.len;
        var view = try label.window(room);
        if (view.end == label.text.items.len) return term.display(label.text.items, false);
        view = try label.window(room -| 1);
        try term.display(label.text.items[0..view.end], false);
        try term.write(">");
    }
    pub fn move(self: *Picker, up: bool) void {
        const n = self.choices().len;
        if (n == 0) return;
        self.browsed = true;
        if (self.missing) {
            self.missing = false;
            self.selected = if (up) n - 1 else 0;
            return;
        }
        self.selected = (self.selected + if (up) n - 1 else 1) % n;
    }
    pub fn reverseTab(self: *Picker) bool {
        if (self.displayed != self.sequence or self.choices().len == 0) return false;
        self.move(true);
        return true;
    }
    fn reserve(self: *Picker, editor: *Editor, token: candidates.Token, kind: enum { command, path, sessions }) !?*Job {
        self.dismiss();
        _ = try self.poll(editor, false);
        const i = for (self.slots[0..queued], 0..) |slot, n| {
            if (slot == null) break n;
        } else if (kind == .sessions) queued else return null;
        self.sequence = try std.math.add(u64, self.sequence, 1);
        // Asynchronous jobs must not depend on the editor's allocator or any session arena.
        const gpa = if (kind == .command) editor.gpa else std.heap.c_allocator;
        const job = try gpa.create(Job);
        job.* = .{ .gpa = gpa, .pool = std.heap.ArenaAllocator.init(gpa), .id = self.sequence, .version = editor.version, .cursor = editor.cursor, .token = token };
        self.slots[i] = job;
        self.active = i;
        self.selected = 0;
        self.browsed = false;
        self.missing = false;
        errdefer self.dismiss();
        const a = job.pool.allocator();
        job.text = try a.dupe(u8, editor.text.items);
        job.token.raw = job.text[job.cursor - token.raw.len .. job.cursor];
        return job;
    }
    pub fn startSessions(self: *Picker, editor: *Editor, cwd: Bytes, agent: Bytes, filter: sessions.Options) !Update {
        var scratch = std.heap.ArenaAllocator.init(editor.gpa);
        defer scratch.deinit();
        var anchor: ?candidates.SessionKey = null;
        if (self.active) |i| {
            const previous = self.slots[i].?;
            if (previous.request != null and previous.current(self.sequence, editor)) {
                const choices_now = self.choices();
                const key = if (!self.missing and self.selected < choices_now.len) choices_now[self.selected].session else previous.anchor;
                if (key) |identity| anchor = try identity.own(scratch.allocator());
            }
        }
        const job = (try self.reserve(editor, .{ .start = 0, .end = 0, .raw = "", .command = true }, .sessions)).?;
        errdefer self.dismiss();
        const a = job.pool.allocator();
        if (anchor) |key| job.anchor = try key.own(a);
        var options = filter;
        options.query = try a.dupe(u8, filter.query);
        job.request = .{ .cwd = try a.dupe(u8, cwd), .agent = try a.dupe(u8, agent), .options = options };
        if (self.active != queued) try job.launchSessions();
        return .waiting;
    }
    pub fn selectLocal(self: *Picker, editor: *Editor, s: *const @import("../session.zig").Session, kind: enum { tree, settings }, query: Bytes) !Update {
        if (editor.pastes.slots.items.len != 0 or query.len > 4096) return self.finish(.empty);
        const job = try self.reserve(editor, .{ .start = 0, .end = editor.text.items.len, .raw = "", .command = true }, .command) orelse return .busy;
        errdefer self.dismiss();
        job.whole_command = true;
        const a = job.pool.allocator();
        job.items = switch (kind) {
            .tree => blk: {
                const j = s.journal orelse return self.finish(.empty);
                if (j.file == null) return self.finish(.empty);
                try j.check();
                break :blk try candidates.branches(a, query, j.index.nodes.items, j.index.leaf());
            },
            .settings => try candidates.settings(a, query, s),
        };
        return self.publish(editor);
    }
    pub fn start(self: *Picker, editor: *Editor, catalog: ?Catalog, cwd: Bytes, files: tree.CredentialFiles) !Update {
        return self.startScoped(editor, catalog, cwd, files, &.{});
    }
    pub fn startScoped(self: *Picker, editor: *Editor, catalog: ?Catalog, cwd: Bytes, files: tree.CredentialFiles, scope: []const @import("../models/scope.zig").Member) !Update {
        const token = candidates.Token.parse(editor.text.items, editor.cursor) orelse return self.finish(.empty);
        const job = try self.reserve(editor, token, if (token.command) .command else .path) orelse return .busy;
        errdefer self.dismiss();
        const a = job.pool.allocator();
        if (job.token.model) {
            if (catalog == null or scope.len == 0) return self.finish(.unavailable);
            job.items = candidates.models(a, job.token, scope) catch |err| return self.failed(err);
            return self.publish(editor);
        }
        if (job.token.command) {
            job.items = candidates.slash(a, job.token, catalog) catch |err| return self.failed(err);
            return self.publish(editor);
        }
        if (catalog == null) return self.finish(.unavailable);
        const pair = try os.signalPipe();
        job.wake = pair[0];
        errdefer _ = std.c.close(pair[1]);
        job.thread = try std.Thread.spawn(.{}, Job.scan, .{ job, try a.dupe(u8, cwd), try ownFiles(a, files), pair[1] });
        return .waiting;
    }
    pub fn poll(self: *Picker, editor: *Editor, allow_publish: bool) !Update {
        var update: Update = .none;
        for (self.slots, 0..) |maybe, i| {
            const job = maybe orelse continue;
            const thread = job.thread orelse continue;
            if (self.active == i and !allow_publish) continue;
            if (job.phase.load(.acquire) != .finished) continue;
            thread.join();
            job.thread = null;
            if (job.wake >= 0) _ = std.c.close(job.wake);
            job.wake = -1;
            if (@hasDecl(@import("root"), "completionRetired")) @import("root").completionRetired(job.id);
            if (self.active != i) {
                self.slots[i] = null;
                job.release();
                continue;
            }
            update = try self.publish(editor);
        }
        if (self.slots[queued]) |job| {
            if (!job.current(self.sequence, editor)) return self.finish(.none);
            for (self.slots[0..queued], 0..) |slot, i| {
                if (slot != null) continue;
                self.slots[queued] = null;
                self.slots[i] = job;
                self.active = i;
                job.launchSessions() catch |err| return self.failed(err);
                return .waiting;
            }
        }
        return update;
    }
    fn finish(self: *Picker, update: Update) Update {
        self.dismiss();
        return update;
    }
    fn failed(self: *Picker, err: anyerror) !Update {
        return switch (err) {
            error.OutOfMemory => err,
            error.TooManyChoices => self.finish(.too_many),
            error.DirectoryTooLarge => self.finish(.large_directory),
            error.InvalidSessionRegex, error.SessionQueryTooLong => self.finish(.invalid_query),
            error.SessionSearchLimit, error.SessionRegexLimit => self.finish(.search_limit),
            error.Aborted => self.finish(.none),
            else => self.finish(.unavailable),
        };
    }
    fn publish(self: *Picker, editor: *Editor) !Update {
        const job = self.slots[self.active.?].?;
        if (!job.current(self.sequence, editor)) return self.finish(.none);
        if (job.failure) |err| return self.failed(err);
        if (job.request != null) {
            if (job.anchor) |key| {
                if (key.find(job.items)) |i| self.selected = i else self.missing = true;
            }
            return .menu;
        }
        if (job.items.len == 0) return self.finish(.empty);
        if (job.items.len == 1 and !job.token.command) return self.accept(editor);
        return .menu;
    }
    pub fn requiresReview(self: *const Picker) bool {
        return self.slots[self.active orelse return false].?.whole_command;
    }
    pub fn accept(self: *Picker, editor: *Editor) !Update {
        const job = self.slots[self.active orelse return .none].?;
        defer self.dismiss();
        if (job.request != null or job.thread != null or !job.current(self.sequence, editor) or self.selected >= job.items.len) return .none;
        const item = job.items[self.selected];
        const cursor = editor.cursor;
        if (job.whole_command) editor.cursor = editor.text.items.len;
        errdefer editor.cursor = cursor;
        try editor.complete(job.token.start, job.token.end, item.value, item.inside_quote);
        return .applied;
    }
    pub fn confirm(self: *Picker, editor: *Editor) !Update {
        const job = self.slots[self.active orelse return .none].?;
        if (job.thread != null or !job.current(self.sequence, editor) or self.selected >= job.items.len) return self.finish(.none);
        if (job.token.model and !self.browsed and @import("../local_models.zig").repository(job.token.raw)) return self.finish(.applied);
        return self.accept(editor);
    }
};

test "a settings query at the review cursor cancels intact and accepts the whole command" {
    const t = std.testing;
    var s = @import("../session.zig").Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined };
    defer s.deinit();
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    var picker: Picker = .{};
    defer _ = picker.deinit();
    try editor.loadDraft("/settings retry");
    try editor.edit(.home);
    try t.expectEqual(Update.menu, try picker.selectLocal(&editor, &s, .settings, "retry"));
    picker.dismiss();
    try t.expectEqual(0, editor.cursor);
    try t.expectEqualStrings("/settings retry", editor.text.items);
    try t.expectEqual(Update.menu, try picker.selectLocal(&editor, &s, .settings, "retry"));
    try t.expect(picker.requiresReview());
    try t.expectEqual(Update.applied, try picker.confirm(&editor));
    try t.expectEqualStrings("/settings retry on", editor.text.items);
    try t.expect(!s.retry_policy.enabled);
}

test "model confirmation preserves a typed repository until the user browses" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("/model org/mo");
    var picker: Picker = .{};
    defer _ = picker.deinit();
    const rows = [_]@import("../models/scope.zig").Member{
        .{ .id = "org/model:Q4", .thinking = .off },
        .{ .id = "org/model:Q8", .thinking = .off },
    };
    try t.expectEqual(Update.menu, try picker.startScoped(&editor, .{}, "/", .{}, &rows));
    try t.expect(!picker.reverseTab() and !picker.browsed and picker.selected == 0);
    _ = try picker.confirm(&editor);
    try t.expectEqualStrings("/model org/mo", editor.text.items);
    try t.expectEqual(Update.menu, try picker.startScoped(&editor, .{}, "/", .{}, &rows));
    picker.displayed = picker.sequence;
    try t.expect(picker.reverseTab());
    _ = try picker.confirm(&editor);
    try t.expectEqualStrings("/model org/model:Q8", editor.text.items);
    try editor.loadDraft("/model org/mo");
    try t.expectEqual(Update.menu, try picker.startScoped(&editor, .{}, "/", .{}, &rows));
    try t.expect(!picker.reverseTab());
    try editor.edit(.left);
    try editor.edit(.right);
    try t.expectEqual(Update.none, try picker.confirm(&editor));
    try t.expect(picker.active == null);
    try t.expectEqualStrings("/model org/mo", editor.text.items);
}

test "a read that outlives teardown owns the last reference and frees it on completion" {
    const t = std.testing;
    const Late = struct {
        gate: @import("../runtime.zig").Gate = .{},
        unblock: bool = false,
        finished: bool = false,
        cancelled: bool = false,

        fn wait(self: *@This(), job: *Job, notify: c_int) void {
            self.gate.lock();
            defer self.gate.unlock();
            for (0..300) |_| {
                if (self.unblock) break;
                self.gate.waitCancellable(null) catch break;
            }
            self.cancelled = job.cancel.stopped();
            job.finishScan();
            _ = std.c.close(notify);
            self.finished = true;
            self.gate.wake();
        }
    };
    var late: Late = .{};
    defer late.gate.deinit();
    var picker: Picker = .{};
    const job = try t.allocator.create(Job);
    job.* = .{ .gpa = t.allocator, .pool = std.heap.ArenaAllocator.init(t.allocator) };
    {
        errdefer job.release();
        const fds = try os.signalPipe();
        errdefer _ = std.c.close(fds[1]);
        job.wake = fds[0];
        job.thread = try std.Thread.spawn(.{}, Late.wait, .{ &late, job, fds[1] });
        picker.slots[0] = job;
    }
    const joined = picker.deinit();
    late.gate.lock();
    defer late.gate.unlock();
    late.unblock = true;
    late.gate.wake();
    while (!late.finished) late.gate.wait();
    try t.expect(!joined and late.cancelled);
}

test "a round trip to the same text and cursor cannot revive a completion" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("/he");
    var picker: Picker = .{};
    defer _ = picker.deinit();
    try t.expectEqual(Update.menu, try picker.start(&editor, .{}, "/", .{}));
    const first = picker.sequence;
    try editor.edit(.left);
    try editor.edit(.right);
    try t.expectEqual(Update.none, try picker.accept(&editor));
    try t.expectEqualStrings("/he", editor.text.items);
    try t.expectEqual(Update.menu, try picker.start(&editor, .{}, "/", .{}));
    const current = picker.slots[picker.active.?].?;
    try t.expect(!current.current(first, &editor));
    try editor.edit(.{ .text = "!" });
    try editor.edit(.undo);
    try t.expectEqual(Update.none, try picker.accept(&editor));
    try t.expectEqualStrings("/he", editor.text.items);
}

test "switching session scope retires a late result even when the editor does not change" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("/sessions notes");
    var picker: Picker = .{};
    defer _ = picker.deinit();
    const token = candidates.Token{ .start = 0, .end = 0, .raw = "", .command = true };
    const first = (try picker.reserve(&editor, token, .command)).?;
    first.request = .{ .cwd = "/", .agent = "", .options = .{} };
    first.items = &.{.{ .value = "old" }};
    const Late = struct {
        fn finish() void {}
    };
    first.thread = try std.Thread.spawn(.{}, Late.finish, .{});
    const next = (try picker.reserve(&editor, token, .command)).?;
    next.request = .{ .cwd = "/", .agent = "", .options = .{ .all = true } };
    next.items = &.{ .{ .value = "new" }, .{ .value = "selected" } };
    try t.expectEqual(Update.menu, try picker.publish(&editor));
    picker.move(false);
    first.finishScan();
    try t.expectEqual(Update.none, try picker.poll(&editor, true));
    try t.expectEqualStrings("selected", picker.sessionLabel(&editor).?);
    try t.expectEqualStrings("/sessions notes", editor.text.items);
}

test "session scope changes follow the project and ID, never the old row" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("/sessions notes");
    var picker: Picker = .{};
    defer _ = picker.deinit();
    const job = (try picker.reserve(&editor, .{ .start = 0, .end = 0, .raw = "", .command = true }, .command)).?;
    job.request = .{ .cwd = "/", .agent = "", .options = .{ .all = true } };
    job.anchor = .{ .cwd = "/here", .id = "same" };
    job.items = &.{
        .{ .value = "other", .session = .{ .cwd = "/there", .id = "same" } },
        .{ .value = "right", .session = job.anchor },
    };
    _ = try picker.publish(&editor);
    try t.expectEqualStrings("right", picker.sessionLabel(&editor).?);
    job.items = job.items[0..1];
    _ = try picker.publish(&editor);
    try t.expect(picker.sessionLabel(&editor) == null);
    picker.move(false);
    try t.expectEqualStrings("other", picker.sessionLabel(&editor).?);
}

test "two retiring scans coalesce rapid scope switches into the latest request" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("/sessions");
    var picker: Picker = .{};
    defer _ = picker.deinit();
    const Late = struct {
        fn finish() void {}
    };
    for ([_]bool{ false, true }) |all| {
        const job = (try picker.reserve(&editor, .{ .start = 0, .end = 0, .raw = "", .command = true }, .command)).?;
        job.request = .{ .cwd = "/", .agent = "", .options = .{ .all = all } };
        job.thread = try std.Thread.spawn(.{}, Late.finish, .{});
    }
    for ([_]bool{ false, true, false }) |all| {
        try t.expectEqual(Update.waiting, try picker.startSessions(&editor, "/", "", .{ .all = all }));
        try t.expect(picker.waiting() and picker.sessionScope() == all);
    }
    const last = picker.slots[Picker.queued].?;
    picker.slots[0].?.finishScan();
    picker.slots[1].?.finishScan();
    try t.expectEqual(Update.waiting, try picker.poll(&editor, true));
    try t.expect(picker.slots[picker.active.?] == last and last.thread != null);
    try t.expect(picker.slots[Picker.queued] == null);
}

test "the exact offered prefix is one undo step and cannot cut combining marks or a fold" {
    const t = std.testing;
    var editor: Editor = .{ .gpa = t.allocator };
    defer editor.deinit();
    try editor.loadDraft("e\u{301}b");
    try t.expectError(error.InvalidCompletion, editor.complete(1, editor.cursor, "x", false));
    try editor.edit(.{ .paste = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk" });
    try t.expectError(error.InvalidCompletion, editor.complete(0, editor.cursor, "x", false));
    try editor.loadDraft("/tree id");
    for (0..3) |_| try editor.edit(.left);
    var picker: Picker = .{};
    defer _ = picker.deinit();
    try t.expectEqual(Update.menu, try picker.start(&editor, .{}, "/", .{}));
    picker.move(false);
    try t.expectEqual(Update.applied, try picker.accept(&editor));
    try t.expectEqualStrings("/tree-summary id", editor.text.items);
    try editor.edit(.undo);
    try t.expectEqualStrings("/tree id", editor.text.items);
    try t.expectEqual(5, editor.cursor);
}

fn failedSelection(a: std.mem.Allocator) !void {
    var editor: Editor = .{ .gpa = a };
    defer editor.deinit();
    var picker: Picker = .{};
    defer _ = picker.deinit();
    try editor.loadDraft("/t");
    _ = try picker.start(&editor, .{}, "/", .{});
    _ = try picker.accept(&editor);
    try editor.edit(.undo);
    try std.testing.expectEqualStrings("/t", editor.text.items);
}

test "an allocation failure cannot leak the menu or its draft" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, failedSelection, .{});
}
