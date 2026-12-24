//! Main-screen interactive mode. Only the owner reads the terminal or renders events.
// Pi modes/interactive/interactive-mode.ts and tui/src/terminal.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const tty = @import("../platform/tty.zig");
const modes = @import("../modes.zig");
const events = @import("../protocol/events.zig");
const msg = @import("../protocol/message.zig");
const cli = @import("../cli.zig");
const Run = @import("../run_channel.zig").Run;
const input = @import("input.zig");
const Editor = @import("editor.zig").Editor;
const commands = @import("commands.zig");
const completion = @import("completion.zig");
const deferred = @import("compaction_queue.zig");
const View = @import("transcript.zig").View;
const approval = @import("../tools/approval.zig");
const reports = @import("reports.zig");
const Bytes = []const u8;

pub const help = "Both streams on a TTY start interactive mode. /help lists keys; Ctrl+C cancels, Ctrl+D exits.\n      --use-theme NAME   Interactive only: system, light, dark, custom name or LIGHT/DARK for this run\n      --theme PATH.json  Load an additional theme; --no-themes skips default directories\n";
const guide = "Enter send  ·  Alt/Shift+Enter newline  ·  ↑/↓ rows  ·  Ctrl+P/N history  ·  Ctrl+_ undo\r\nTab complete command or path  ·  ↑/↓ select  ·  Enter/Tab insert  ·  Esc dismiss\r\nF6 read-only history  ·  / find  ·  PgUp/PgDn scroll  ·  Enter inspect  ·  ? keys\r\n/sessions [--named] [--recent] [--all] [query]  ·  /tree-all includes context edits\r\n/model [ID]  ·  Tab searches the local --models scope\r\nCtrl+C cancel  ·  Ctrl+Z suspend  ·  Ctrl+D exit  ·  /new  /tree [ID]  /tree-summary ID  /compact [focus]  /reload  /theme [NAME]  /session  /bug  /export [NAME]  /quit\r\n";
const selectors = "/settings [query]  ·  /tree [query] + Tab  ·  Enter inserts, Esc cancels\r\n";

fn visible(text: Bytes, max: usize) Bytes {
    if (text.len <= max) return text;
    var end = max;
    while (end != 0 and text[end] & 0xc0 == 0x80) end -= 1;
    if (end > 0 and text[end] == '\n' and text[end - 1] == '\r') end -= 1;
    return text[0..end];
}

const Dialog = struct {
    question: *approval.Question,
    code: [8]u8,
    typed: [8]u8 = undefined,
    len: usize = 0,
    invalid: bool = false,
};

const Ui = struct {
    out: *modes.Output,
    term: *tty.Terminal,
    reporter: reports.Reports,
    theme: @import("theme.zig").Controller = .{},
    run: Run,
    parser: input.Parser,
    editor: Editor,
    picker: completion.Picker = .{},
    view: View,
    review_on_submit: bool = false,
    rest: []const Bytes,
    redraw: bool = true,
    stopping: bool = false,
    pause: bool = false,
    streamed: bool = false,
    completed: bool = false,
    started: bool = false,
    held: bool = false,
    warned: bool = false,
    rejected: bool = false,
    hold_enter: bool = false,
    cursor_only: bool = false,
    plain_columns: usize = 0,
    dialog: ?Dialog = null,
    queued: deferred.Queue = .{},
    unsent: [2]@import("../input_queue.zig").Queue = @splat(.{}),
    compacting: bool = false,
    compact_handoff: bool = false,
    queue_visible: ?u64 = null,
    tools: @import("tool_status.zig").Status = .{},

    fn banner(self: *Ui) !void {
        const t = self.term;
        const model = self.out.session.model;
        try t.highlight();
        try t.write("ρ Rho");
        if (t.color) try t.write("\x1b[0m");
        try t.write("  ·  ");
        if (model.id.len == 0) try t.write("no model; see rho --help") else {
            try t.display(model.provider, false);
            try t.write("/");
            try t.display(model.id, false);
        }
        try t.write(if (self.out.session.journal == null) "  ·  memory" else "  ·  session log");
        if (self.out.session.writes) |scope| {
            if (scope.allowed.count() != 0) try t.write(if (scope.policy.files) "  ·  ask before file changes" else "  ·  file writes allowed");
            if (scope.shell) try t.write(if (scope.policy.shell) "  ·  ask before Bash" else "  ·  unrestricted shell allowed");
        }
        try t.write("\r\n");
        try t.display(self.out.session.cwd, false);
        try t.write("  ·  /help\r\n");
    }
    fn preview(self: *Ui, from: usize, to: usize, columns: usize, multiline: bool) !void {
        const text = self.editor.text.items;
        var start = from;
        for (self.editor.pastes.slots.items) |slot| {
            if (slot.at < from) continue;
            if (slot.at >= to) break;
            try self.term.draft(text[start..slot.at], multiline);
            try self.term.write(slot.block.badge(columns));
            start = slot.at + 1;
        }
        try self.term.draft(text[start..to], multiline);
    }
    fn draw(self: *Ui) !void {
        if (self.stopping or self.pause) return;
        const t = self.term;
        const text = self.editor.text.items;
        const previous_accent = t.accent;
        const changed = try t.updateColors();
        if (changed) self.theme.rebuild(t.palette.current);
        if ((self.run.active() and !self.compacting) or (!self.redraw and !changed)) return;
        if (t.color) {
            const choices = self.picker.choices();
            const preview_text = if (choices.len != 0 and self.picker.sessionScope() == null) choices[self.picker.selected].value else if (self.theme.dismissed == self.editor.version) "" else text;
            const accent = self.theme.preview(preview_text, self.out.sources.?.current.catalog.themes);
            if (!self.redraw and std.meta.eql(t.accent, accent)) return;
            t.accent = accent;
        }
        const cursor_only = self.cursor_only and !changed and std.meta.eql(previous_accent, t.accent) and self.plain_columns != 0 and self.picker.active == null and
            !self.parser.in_view and self.parser.handoff == .none and self.plain_columns == t.columns();
        self.cursor_only = false;
        self.redraw = false;
        if (cursor_only) {
            var buf: [24]u8 = undefined;
            return t.write(try std.fmt.bufPrint(&buf, "\x1b[{d}G", .{self.editor.cursor + 3}));
        }
        self.plain_columns = 0;
        if (self.parser.in_view) return self.view.paint(t, self.out.session);
        if (t.ansi) {
            try t.highlight();
            try t.write("\r\x1b[2K");
        } else {
            if (text.len > 0) try self.newline();
            if (self.editor.review == null) {
                try t.write(if (self.compacting) ": " else "> ");
                return self.preview(0, visible(text, 4096).len, 4096, false);
            }
        }
        self.queue_visible = null;
        const cols = t.columns();
        if (cols < 4) {
            if (self.picker.active != null) self.hold_enter = true;
            self.picker.dismiss();
            try t.write(">");
            if (t.color) try t.write("\x1b[0m");
            return;
        }
        try t.write(if (self.compacting) ": " else "> ");
        if (t.color) try t.write("\x1b[0m");
        if (self.picker.choices().len != 0) return self.picker.draw(t, self.editor.gpa, cols - 3);
        if (self.picker.sessionScope() != null) {
            const label: Bytes = if (self.picker.waiting()) "Searching sessions..." else "No matching sessions";
            return t.write(label[0..@min(label.len, cols - 3)]);
        }
        const cursor = self.editor.cursor;
        const view = try self.editor.window(cols - 3);
        self.queue_visible = if (self.compacting and t.ansi) self.editor.version else null;
        if (t.ansi and self.editor.activeReview() == null and text.len <= cols - 3) {
            for (text) |ch| {
                if (ch < 32 or ch > 126) break;
            } else self.plain_columns = cols;
        }
        try t.write(view.prefix);
        if (view.before) try t.write("?");
        try self.preview(view.start, cursor, cols - 3, false);
        if (view.end > cursor or view.after or view.suffix.len != 0) {
            if (t.ansi) try t.write("\x1b7");
            try self.preview(cursor, view.end, cols - 3, false);
            if (view.after) try t.write("?");
            try t.write(view.suffix);
            if (t.ansi) try t.write("\x1b8");
        }
    }
    fn updatePicker(self: *Ui, result: anyerror!completion.Update) !void {
        const update = result catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.LimitExceeded => {
                self.hold_enter = true;
                return self.rejectEdit(false);
            },
            else => completion.Update.unavailable,
        };
        if (update == .none or update == .waiting) return;
        self.redraw = true;
        // Even a failed lookup can have an Enter queued for the expected menu.
        if (update != .menu) self.hold_enter = true;
        switch (update) {
            .empty => try self.term.write("\r\n[No completions]\r\n"),
            .busy => try self.term.write("\r\n[Completion busy]\r\n"),
            .too_many => try self.term.write("\r\n[Too many completions · type a longer prefix]\r\n"),
            .large_directory => try self.term.write("\r\n[Directory too large · scan limit 4096 entries]\r\n"),
            .invalid_query => try self.term.write("\r\n[Invalid session regex or query too long · nothing sent]\r\n"),
            .search_limit => try self.term.write("\r\n[Session search limit reached · no results published]\r\n"),
            .unavailable => try self.term.write("\r\n[Completion unavailable]\r\n"),
            else => {},
        }
    }
    fn newline(self: *Ui) !void {
        try self.term.write("\r\n");
    }
    fn sessions(self: *Ui, command: Bytes, scope: ?bool) !void {
        try self.newline();
        if (!self.term.ansi or self.term.columns() < 4) return self.term.write("[Use --list-sessions on this terminal]\r\n");
        const agent = self.out.sources.?.agent_path orelse return self.term.write("[No user state]\r\n");
        var options = @import("../store/session_search.zig").Options.command(command["/sessions".len..]) catch
            return self.term.write("[Use /sessions [--named] [--recent] [--all] [query]]\r\n");
        if (scope) |all| options.all = all;
        self.redraw = true;
        try self.term.write(if (options.all) "[All projects" else "[Current project");
        try self.term.write(" · Tab changes scope · ↑/↓ browse · Enter shows ID · Esc returns]\r\n");
        try self.updatePicker(self.picker.startSessions(&self.editor, self.out.session.cwd, agent, options));
    }
    fn launch(self: *Ui, text: Bytes, images: []const msg.Block, draft: bool) !void {
        const a = self.out.session.gpa;
        var input_pool = std.heap.ArenaAllocator.init(a);
        defer input_pool.deinit();
        const value = try self.out.filter(input_pool.allocator(), text, images, null) orelse return;
        const message = try self.out.prepareInput(input_pool.allocator(), value, true);
        if (self.term.ansi) try self.term.write("\r\x1b[2K");
        try self.term.write("> ");
        const shown = if (draft) self.editor.text.items else text;
        const part = visible(shown, 4096);
        if (draft) try self.preview(0, part.len, 4096, true) else try self.term.draft(part, true);
        if (shown.len > part.len) try self.term.write(" …");
        try self.newline();
        self.completed = false;
        self.warned = false;
        self.started = false;
        self.held = false;
        try self.reporter.set(.working);
        try self.run.start(message);
    }
    fn beginCompaction(self: *Ui) !void {
        self.compacting = true;
        if (!self.hasUnsent()) self.queued.begin();
        self.queue_visible = null;
        self.redraw = true;
        if (self.term.ansi and self.queued.state == .collecting) try self.term.write("[Ctrl+T steer · Ctrl+F follow-up · Enter keeps draft]\r\n");
    }
    fn enqueue(self: *Ui, k: input.Key) !void {
        if (!self.compacting or self.queued.state != .collecting or self.queue_visible != self.editor.version or
            self.redraw or self.hold_enter or self.parser.stale or self.rejected or self.review_on_submit or
            self.editor.activeReview() != null or self.editor.pastes.slots.items.len != 0 or self.out.session.cancel.stopped()) return;
        const text = self.editor.text.items;
        const command = try cli.trimPipe(text);
        if (command.len == 0) return;
        self.redraw = true;
        if (try commands.builtin(command) != null) return self.term.write("\r\n[Local command kept · submit when idle]\r\n");
        const behavior: @import("../extensions.zig").Behavior = if (k == .queue_steer) .steer else .followUp;
        self.queued.add(self.editor.gpa, .{ .text = text, .behavior = behavior, .ticket = self.out.extensions.ticket.? }) catch |err| switch (err) {
            error.LimitExceeded => return self.term.write("\r\n[Queue full · draft kept]\r\n"),
            else => return err,
        };
        self.editor.reset();
        self.held = false;
        try self.term.write(if (behavior == .steer) "\r\n[Queued steer]\r\n" else "\r\n[Queued follow-up]\r\n");
    }
    pub fn deliver(self: *Ui, item: deferred.Intent, running: bool) !bool {
        if (!self.out.extensions.current(item.ticket)) return error.SessionChanged;
        var pool = std.heap.ArenaAllocator.init(self.editor.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const filtered = try self.out.filter(a, item.text, &.{}, item.behavior) orelse return false;
        const message = try self.out.prepareInput(a, filtered, true);
        if (running) {
            try self.out.session.queueDraft(if (item.behavior == .steer) .steer else .follow_up, message, item.text);
        } else {
            try self.reporter.set(.working);
            try self.run.start(message);
            self.completed = false;
            self.started = false;
            self.warned = false;
        }
        return true;
    }
    fn hasUnsent(self: *const Ui) bool {
        return self.queued.state == .restore or self.unsent[0].available().len != 0 or self.unsent[1].available().len != 0;
    }
    fn recoverQueue(self: *Ui) !void {
        self.queued.hold();
        const s = self.out.session;
        // Only detach after join: the worker may still commit a claimed prefix.
        if (!self.run.active() and s.pendingCount() != 0) {
            for (&self.unsent, [_]*@import("../input_queue.zig").Queue{ &s.steering, &s.follow_up }) |*saved, source| {
                if (source.available().len == 0) continue;
                std.debug.assert(saved.items.items.len == 0 and source.claimed == 0);
                saved.clear(s.gpa);
                saved.* = source.*;
                source.* = .{ .mode = saved.mode };
            }
            s.initial_steers = 0;
        }
        if (self.hasUnsent())
            try self.term.write("[Unsent input · Ctrl+R in an empty draft to review]\r\n");
    }
    fn restoreQueue(self: *Ui) !void {
        if (self.run.active() or self.editor.text.items.len != 0 or self.parser.stale or self.hold_enter) return;
        const target = if (self.unsent[0].available().len != 0) &self.unsent[0] else &self.unsent[1];
        if (target.available().len != 0) {
            const item = target.available()[0];
            try self.editor.loadDraft(item.draft orelse @import("../input_queue.zig").Queue.text(item.message));
            target.drop(target.items.orderedRemove(0));
        } else if (self.queued.state == .restore) {
            try self.editor.loadDraft(self.queued.items.items[0].text);
            self.queued.remove(self.editor.gpa);
        } else return;
        self.parser.handoff = .draft;
        self.review_on_submit = true;
        self.redraw = true;
    }
    fn endCompaction(self: *Ui, success: bool, retry: bool) !void {
        self.compacting = false;
        self.compact_handoff = true;
        self.hold_enter = true;
        if (self.parser.partial()) self.review_on_submit = true;
        self.queue_visible = null;
        if (self.term.ansi) try self.term.write("\r\x1b[2K");
        if (self.queued.state != .collecting) return;
        if (!success or self.stopping or self.pause or self.out.session.cancel.stopped()) return self.recoverQueue();
        self.queued.finish(retry, self.editor.gpa, self) catch return self.recoverQueue();
    }
    fn resumeQueue(self: *Ui) !void {
        if (self.stopping or self.pause or self.out.session.cancel.stopped() or self.out.session.pendingCount() != 0) return self.recoverQueue();
        self.queued.drain(self.editor.gpa, self, false) catch return self.recoverQueue();
    }
    fn treeProblem(self: *const Ui, id: Bytes, summarize: bool) ?error{ InMemorySession, UnsavedSession, EntryNotFound } {
        const j = self.out.session.journal orelse return error.InMemorySession;
        if (j.file == null) return error.UnsavedSession;
        if (id.len == 0 and summarize) return error.EntryNotFound;
        return null;
    }
    fn tree(self: *Ui, id: Bytes, summarize: bool, all: bool) !void {
        if (self.treeProblem(id, summarize)) |err| return err;
        const t = self.term;
        const j = self.out.session.journal.?;
        if (id.len == 0) {
            try j.check();
            return @import("tree_list.zig").draw(t, j, all);
        }
        self.warned = false;
        try self.run.startChange(.{ .tree = .{ .id = id, .summary = if (summarize) "" else null } });
        try self.reporter.set(.working);
        try t.write(if (summarize) "[Summarizing branch · Ctrl+C to cancel]\r\n" else "[Selecting branch · Ctrl+C to cancel]\r\n");
    }
    fn finishChange(self: *Ui) !void {
        const action = self.run.change.?.action;
        const compact = action == .compact;
        self.redraw = true;
        self.parser.handoff = if (action == .tree) .draft else .none;
        const result = self.run.finishChange() catch |err| {
            if (compact) try self.endCompaction(false, false);
            if (self.run.change_usage) |usage| {
                var buf: [96]u8 = undefined;
                const reasoning = usage.reasoning orelse 0;
                try self.term.write(if (usage.overflowed orelse false) "[Summary usage exceeds counter range]\r\n" else if (usage.totalTokens != 0)
                    try std.fmt.bufPrint(&buf, "[Summary usage reported: {d} tokens]\r\n", .{usage.totalTokens})
                else if (reasoning > 0)
                    try std.fmt.bufPrint(&buf, "[Summary usage: {d} reasoning tokens; total unknown]\r\n", .{reasoning})
                else
                    "[Summary usage: no nonzero total reported]\r\n");
            }
            if (self.run.fatalChange(action, err)) return err;
            if (self.out.session.request_uncertain) {
                try self.term.display(modes.request_warning, true);
                self.warned = true;
                self.out.session.request_uncertain = false;
            }
            try self.reporter.set(if (err == error.Aborted) .idle else .@"error");
            if (err == error.Aborted) return self.term.write("[Cancelled]\r\n");
            try self.term.write(if (compact) "[Compaction: " else if (action == .stats) "[Session stats: " else if (action == .export_file) "[Export: " else "[Tree: ");
            try self.term.write(@errorName(err));
            return self.term.write("]\r\n");
        };
        defer result.deinit(self.out.session.gpa);
        if (action == .export_file) {
            try self.reporter.set(.idle);
            try self.term.write("[Exported locally: ");
            try self.term.display(result.data.?, false);
            return self.term.write("]\r\n");
        }
        if (result.stats) |snapshot| {
            try self.reporter.set(.idle);
            var pool = std.heap.ArenaAllocator.init(self.out.session.gpa);
            defer pool.deinit();
            const a = pool.allocator();
            const stats = snapshot.data;
            const tok = stats.tokens;
            const cost = if (stats.cost == .null) "unknown" else try a.print("{d} ({s})", .{ stats.cost.float, if (stats.totalFromProvider) @as(Bytes, "reported") else "not fully reported" });
            try self.term.write(try a.print("[Session: {d} messages, {d} tool calls · {d} tokens{s} (in {d}, out {d}, read {d}, write {d}) · cost {s}]\r\n", .{ stats.totalMessages, stats.toolCalls, tok.total, if (tok.overflowed == true) @as(Bytes, " (capped)") else "", tok.input, tok.output, tok.cacheRead, tok.cacheWrite, cost }));
            if (stats.cacheWaste) |w| {
                const extra = if (w.missedCost == .null) "unknown" else try a.print("{d}", .{w.missedCost.float});
                try self.term.write(try a.print("[Possible cache misses: {d} · {d} tokens{s} · estimated extra cost {s}]\r\n", .{ w.missCount, w.missedTokens, if (w.overflowed == true) @as(Bytes, " (capped)") else "", extra }));
            }
            return;
        }
        try self.reporter.sync(false);
        if (compact) {
            try self.endCompaction(true, false);
            try self.reporter.set(.done);
            try self.term.write("[Compacted · original entries kept]\r\n");
            return self.resumeQueue();
        }
        try self.reporter.set(.idle);
        if (result.data != null) try self.term.write("[Branch summary saved]\r\n");
        if (result.draft) |text| try self.editor.loadDraft(text);
        if (@hasDecl(@import("root"), "barrier") and self.parser.state == .esc) @import("root").barrier("RHO_TEST_DRAFT_FD");
        try self.term.write(if (result.draft == null) "[Branch selected]\r\n" else "[Draft restored, not sent. Review before Enter.]\r\n");
    }
    fn submit(self: *Ui) !void {
        // Navigation after a held toggle may have recalled a different draft.
        if (self.review_on_submit) try self.editor.edit(.review_restored);
        const expanded = try self.editor.expanded();
        defer if (expanded) |bytes| self.editor.gpa.free(bytes);
        const text = expanded orelse self.editor.text.items;
        const command = try cli.trimPipe(text);
        self.redraw = true;
        if (command.len == 0) {
            if (self.review_on_submit) return; // An empty draft may still have undo history.
            self.editor.reset();
            return self.newline();
        }
        const action = try commands.builtin(command);
        // Entry IDs are opaque. Review and dispatch consume the same single separating space.
        const target: ?Bytes = if (action == .@"tree-all") "" else if (action == .tree or action == .@"tree-summary") blk: {
            const argument = text[std.mem.findScalar(u8, text, '/').? + 1 + @tagName(action.?).len ..];
            break :blk std.mem.cutPrefix(u8, argument, " ") orelse "";
        } else null;
        if (expanded != null and (command[0] == '/' or self.editor.activeReview() != null)) {
            const first = @intFromPtr(command.ptr) - @intFromPtr(text.ptr);
            try self.editor.reveal(text, first, command.len);
            if (command[0] != '/') self.editor.cursor = 0;
        }
        if (self.editor.review != null and self.editor.reviewed == .pending) {
            const catalog = if (self.out.sources) |src| src.current.catalog else @import("../resources.zig").Catalog{};
            const intent = try commands.Intent.resolve(action, if (self.out.ready()) catalog else null, text);
            if (command[0] == '/') self.editor.cursor = self.editor.review.?.start;
            self.editor.rows.preferred = null;
            self.editor.typing = false;
            self.parser.handoff = .draft;
            try self.term.write(if (expanded != null) "\r\n[Paste expanded" else "\r\n[Review draft");
            try self.term.write(if (self.editor.review.?.reason == .focus) " · Ctrl+Y to confirm: " else " · next Enter: ");
            var notice = intent.notice();
            if (target != null and intent != .unavailable) if (self.treeProblem(target.?, action == .@"tree-summary")) |err| {
                notice = switch (err) {
                    error.InMemorySession, error.UnsavedSession => "built-in command requires a saved session",
                    error.EntryNotFound => "branch summary requires an entry ID",
                };
            };
            try self.term.write(notice);
            try self.term.write(" · nothing sent]\r\n");
            if (target) |id| {
                if (id.len > 1024) return self.term.write("[Branch ID exceeds 1024 bytes · edit before submitting]\r\n");
                const quoted = try approval.encode(self.editor.gpa, id, true);
                defer self.editor.gpa.free(quoted);
                try self.term.write("Branch ID: ");
                try self.term.display(quoted, false);
                try self.newline();
            }
            // Preserve the verb even if the editable row itself cannot fit it.
            if (command[0] == '/' and self.term.columns() < 32) {
                var it = std.unicode.Utf8View.initUnchecked(visible(command, 128)).iterator();
                while (it.i < it.bytes.len) {
                    const at = it.i;
                    if (cli.whitespace(it.nextCodepoint().?)) {
                        it.i = at;
                        break;
                    }
                }
                try self.term.display(command[0..it.i], false);
                try self.newline();
            }
            self.editor.reviewed = .shown;
            self.review_on_submit = self.editor.review.?.reason == .focus;
            return;
        }
        if (self.editor.reviewed == .shown) self.editor.reviewed = .pending;
        if (!self.out.ready() and !commands.offline(action)) return self.term.write("\r\n[Resources unavailable · fix and /reload or restart]\r\n");
        if (action == .quit or action == .exit) {
            self.stopping = true;
            return;
        }
        if (self.hasUnsent() and action != null) return self.recoverQueue();
        if (action == .bug) {
            try self.newline();
            if (command.len != "/bug".len) return self.term.write("[Use /bug without arguments · draft kept · nothing sent]\r\n");
            self.editor.reset();
            const s = self.out.session;
            const report = try @import("../bug_report.zig").Report.preview(s.gpa, &s.history);
            defer s.gpa.free(report);
            try self.term.write("[Local report · visible messages only · nothing sent]\r\n");
            try self.term.write(report);
            return self.term.write("\r\n");
        }
        if (action == .share) {
            self.editor.reset();
            return self.term.write("\r\n[Sharing unavailable · use /export for a local copy · nothing sent]\r\n");
        }
        if (action == .model) {
            try self.newline();
            const s = self.out.session;
            const id = commands.modelId(text);
            if (id.len == 0) {
                try self.term.write("[Current model: ");
                try self.term.display(s.model.id, false);
                self.editor.reset();
                return self.term.write(" · /model ID selects from --models]\r\n");
            }
            const opts = self.reporter.options;
            if (opts.base_url == null or !std.mem.eql(u8, s.model.provider, "local")) return self.term.write("[Local endpoint required · model unchanged]\r\n");
            for (opts.scoped_models) |entry| {
                if (!std.mem.eql(u8, entry.id, id)) continue;
                self.out.sources.?.switchModel(s, entry) catch |err| {
                    if (err == error.OutOfMemory or err == error.Aborted) return err;
                    return self.term.write("[Model switch failed · model unchanged]\r\n");
                };
                self.editor.reset();
                try self.reporter.sync(true);
                try self.term.write("[Selected local model: ");
                try self.term.display(entry.id, false);
                return self.term.write("]\r\n");
            }
            return self.term.write("[Not in --models · model unchanged]\r\n");
        }
        if (action == .theme) {
            try self.newline();
            try self.theme.select(self.term, command, self.out.sources.?.current.catalog.themes);
            self.editor.reset();
            return;
        }
        if (action == .reload) {
            self.editor.reset();
            try self.newline();
            const sources = self.out.sources.?;
            self.out.reload() catch |err| {
                if (!sources.ready) {
                    self.reporter.resources_ok = false;
                    try self.reporter.clear();
                }
                if (err == error.OutOfMemory or err == error.Aborted) return err;
                try self.term.write("[Reload failed: ");
                try self.term.write(@errorName(err));
                return self.term.write("]\r\n");
            };
            const catalog = sources.current.catalog;
            if (!try self.theme.configure(self.term, sources.current.theme, sources.current.true_color, catalog.themes)) try self.term.write("[Theme unavailable · using system]\r\n");
            self.reporter.resources_ok = catalog.skill_commands or self.reporter.options.no_skills;
            try self.reporter.sync(true);
            try self.term.display(catalog.warnings, true);
            return self.term.write("[Resources reloaded]\r\n");
        }
        if (action == .@"export") {
            const tail = try cli.trimPipe(command["/export".len..]);
            try self.newline();
            const s = self.out.session;
            var pool = std.heap.ArenaAllocator.init(s.gpa);
            defer pool.deinit();
            const dest = @import("../store/export.zig").Destination.choose(pool.allocator(), self.out.sources.?.agent_path, if (tail.len == 0) null else tail, null, false) catch |err| {
                if (err == error.OutOfMemory or err == error.Aborted) return err;
                return self.term.write(try pool.allocator().print("[Export: {s} · draft kept]\r\n", .{@errorName(err)}));
            };
            try self.run.startChange(.{ .export_file = dest });
            self.editor.reset();
            try self.reporter.set(.working);
            return self.term.write("[Exporting raw branch locally, including hidden entries · Ctrl+C to cancel]\r\n");
        }
        if (action == .session) {
            try self.newline();
            try self.run.startChange(.stats);
            self.editor.reset();
            try self.reporter.set(.working);
            return self.term.write("[Reading session stats · Ctrl+C to cancel]\r\n");
        }
        if (action == .sessions) return self.sessions(command, null);
        if (action == .settings) {
            const value = try cli.trimPipe(command["/settings".len..]);
            if (std.meta.stringToEnum(commands.Setting, value)) |setting| {
                setting.apply(self.out.session) catch return self.term.write("\r\n[Setting unchanged · check configuration]\r\n");
                self.editor.reset();
                try self.term.write("\r\n[For this run: ");
                try self.term.write(@tagName(setting));
                return self.term.write("]\r\n");
            }
            if (!self.term.ansi or self.term.columns() < 4) return self.term.write("\r\n[Settings menu needs an ANSI terminal]\r\n");
            return self.updatePicker(self.picker.selectLocal(&self.editor, self.out.session, .settings, value));
        }
        if (action == .compact) {
            try self.newline();
            self.warned = false;
            try self.run.startChange(.{ .compact = try cli.trimPipe(command[8..]) });
            self.editor.reset();
            try self.reporter.set(.working);
            try self.term.write("[Compacting · Ctrl+C to cancel]\r\n");
            return self.beginCompaction();
        }
        if (target) |id| {
            try self.newline();
            self.tree(id, action == .@"tree-summary", action == .@"tree-all") catch |err| switch (err) {
                error.OutOfMemory, error.TerminalLost, error.TerminalStalled, error.Aborted => return err,
                else => {
                    try self.term.write("[Tree: ");
                    try self.term.write(@errorName(err));
                    try self.term.write("]\r\n");
                },
            };
            self.editor.reset();
            return;
        }
        if (action == .help) {
            try self.newline();
            try self.term.write(guide);
            try self.term.write(selectors);
        } else if (action == .new) {
            try self.out.session.reset();
            self.out.extensions.invalidate();
            try self.reporter.clear();
            try self.reporter.set(.idle);
            try self.out.bind();
            try self.newline();
            try self.term.write("New session\r\n");
        } else self.launch(text, &.{}, true) catch |err| {
            if (err == error.MissingPrompt) return self.term.write("\r\n[Empty expansion · draft kept]\r\n");
            if (err != error.LimitExceeded) return err;
            return self.term.write("\r\n[Expansion too large · draft kept]\r\n");
        };
        try self.editor.remember();
    }
    fn leaveView(self: *Ui) !void {
        try self.term.leaveView();
        self.view.close();
        self.parser.in_view = false;
        self.parser.check_submission = false; // The old view's inner layers did not hand off this draft.
        self.editor.typing = false;
        // A released modifier can turn any held exit chord into plain text.
        self.editor.guardCommand(null);
        self.redraw = true;
        self.parser.handoff = .view;
    }
    fn cancel(self: *Ui) !void {
        self.cursor_only = false;
        if (self.parser.in_view) {
            // SIGINT can return focus while a previously handled view key is still held.
            self.review_on_submit = true;
            return self.leaveView();
        }
        self.picker.dismiss();
        self.rest = &.{};
        if (self.dialog != null) {
            self.out.session.abort();
            try self.decide(false);
            return;
        }
        if (self.run.active()) {
            self.out.session.abort();
        } else {
            self.review_on_submit = false;
            self.parser.check_submission = false;
            self.parser.returned_by = null;
            self.editor.reset();
            self.redraw = true;
            try self.newline();
        }
    }
    fn ask(ctx: *anyopaque, q: *approval.Question) !void {
        const self: *Ui = @ptrCast(@alignCast(ctx));
        try self.run.ask(q);
    }
    fn live(ctx: *anyopaque) bool {
        const self: *Ui = @ptrCast(@alignCast(ctx));
        return tty.connected(self.term.fd);
    }
    fn showQuestion(self: *Ui, q: *approval.Question) !void {
        try self.tools.clear(self.term);
        if (self.stopping or self.pause or !live(self) or self.out.session.cancel.stopped()) {
            self.run.release();
            return;
        }
        var nonce: [4]u8 = undefined;
        c.arc4random_buf(&nonce, nonce.len);
        const code = std.fmt.bytesToHex(nonce, .lower);
        self.dialog = .{ .question = q, .code = code };
        try self.reporter.set(.blocked);
        try self.term.write(if (q.shell) "\r\n[Rho permission: unrestricted Bash as you, NOT confined to the project]\r\n" else "\r\n[Rho permission: change file at this path, including overwrite]\r\n");
        try self.term.display(q.operation, false);
        try self.term.write("\r\nCheck the full request. Marked pastes rejected; raw input cannot prove typing.\r\nAllow once: type ");
        try self.term.write(&code);
        try self.term.write(" then Enter. Enter alone denies: ");
    }
    fn decide(self: *Ui, allow: bool) !void {
        const dialog = self.dialog orelse return;
        const yes = allow and live(self) and !self.out.session.cancel.stopped();
        try self.term.write(if (yes) "\r\n[Allowed once]\r\n" else "\r\n[Denied]\r\n");
        try self.reporter.set(.working);
        dialog.question.allow = yes;
        self.dialog = null;
        self.run.release();
    }
    fn answer(self: *Ui, k: input.Key) !void {
        const d = &self.dialog.?;
        switch (k) {
            .enter => return self.decide(!d.invalid and d.len == d.code.len and std.mem.eql(u8, &d.code, &d.typed)),
            .escape, .interrupt => return self.cancel(),
            .eof, .pause => {
                if (k == .eof) self.stopping = true else self.pause = true;
                self.rest = &.{};
                return self.cancel();
            },
            .text => |s| {
                if (s.len != 1 or d.len == d.code.len or !std.ascii.isHex(s[0])) {
                    d.invalid = true;
                    return;
                }
                d.typed[d.len] = s[0];
                d.len += 1;
                try self.term.write("*");
            },
            .backspace => if (d.len != 0) {
                d.len -= 1;
                try self.term.write("\x08 \x08");
            },
            .attributes, .kitty => try self.term.negotiate(k == .kitty),
            .status => try self.reporter.negotiated(),
            else => d.invalid = true,
        }
    }
    pub fn key(self: *Ui, k: input.Key) !void {
        if (self.stopping or self.pause) return;
        const motion = k == .left or k == .right or k == .home or k == .end;
        const cursor_only = motion and self.plain_columns != 0 and (!self.redraw or self.cursor_only) and
            self.picker.active == null and self.dialog == null and !self.run.active() and !self.parser.in_view;
        self.cursor_only = false;
        if (k == .report_guard or k == .report_timeout) {
            if (k == .report_timeout and self.run.active()) {
                self.parser.consumedTimeout();
                try self.cancel();
            }
            if (self.dialog) |*d| d.invalid = true;
            // Even an empty line can recover an old command through undo or recall.
            self.review_on_submit = true;
            self.editor.reviewed = .pending;
            return;
        }
        if (self.dialog != null) return self.answer(k);
        // An unbound reverse Tab must not change the view's exit guard or a held key.
        if (k == .backtab) {
            if (!self.parser.in_view and self.parser.handoff == .none and !self.parser.stale and self.picker.reverseTab()) self.redraw = true;
            return;
        }
        // A recall can replace a guarded draft with an older, even empty snapshot.
        if (!self.parser.in_view and (self.parser.check_submission or k == .review_restored or
            (self.editor.reviewed == .pending and self.editor.review != null and self.editor.review.?.reason == .focus))) self.review_on_submit = true;
        self.parser.check_submission = false;
        if (self.hold_enter and k == .enter) {
            if (self.held or self.compacting or self.compact_handoff) self.review_on_submit = true;
            return;
        }
        if (k == .confirm and (self.parser.handoff != .none or self.hold_enter or self.parser.in_view or self.picker.active != null)) return self.parser.discardKey(k);
        if (self.parser.handoff == .view) switch (k) {
            .pause, .attributes, .kitty, .status => {},
            else => {
                self.parser.discardKey(k);
                if (k == .escape) self.parser.dismissedEscape();
                return;
            },
        };
        if ((self.run.change != null and self.run.change.?.action == .tree) or self.parser.handoff != .none) switch (k) {
            .interrupt, .escape, .pause, .eof, .attributes, .kitty, .status => {},
            else => return,
        };
        if (self.parser.held(k)) return;
        if (self.parser.in_view) switch (k) {
            .pause, .attributes, .kitty, .status => {},
            .ambiguous_edit, .review_restored => return,
            else => {
                if (k == .text and self.view.finder == null) self.parser.pressed = null;
                if (k == .escape) self.parser.dismissedEscape();
                // A signal can return focus without the next key releasing a held navigation key.
                if (k != .enter) self.parser.discardKey(k);
                if (try self.view.input(k, self.out.session, self.term.size())) {
                    // A q after closing Find can be part of a query, not an intended exit.
                    if (self.view.finder != null or (self.view.searched and k == .text)) self.review_on_submit = true;
                    if (self.parser.encoding != .event) {
                        if (k == .text) self.parser.returned_by = .{ .key = .text, .encoding = self.parser.encoding, .code = 'q' };
                        if ((self.view.previous == .opened and k == .transcript) or
                            (self.view.previous == .back and k != .transcript)) self.review_on_submit = true;
                    }
                    return self.leaveView();
                }
                self.redraw = true;
                return;
            },
        } else if (k == .transcript or k == .page_up or k == .page_down) {
            if (self.picker.active != null or self.run.active() or !self.term.ansi or self.hold_enter or self.parser.stale or k == .page_down) {
                self.parser.pressed = null;
                return;
            }
            try self.view.open(self.out.session);
            if (k == .page_up) {
                self.parser.discardKey(k);
                _ = try self.view.input(k, self.out.session, self.term.size());
            }
            try self.term.enterView();
            self.parser.in_view = true;
            self.redraw = true;
            return;
        }
        // The same held Enter can repeat after the queue drains. An ambiguous focus
        // change requires a different, explicit key for the exact previewed draft.
        const confirming = self.editor.reviewed == .shown and self.editor.review.?.reason == .focus;
        if (k == .confirm) {
            if (confirming and !self.run.active() and !self.rejected and !self.parser.stale) {
                self.review_on_submit = false;
                try self.submit();
            }
            return;
        }
        if (k == .enter and confirming and self.picker.active == null) return;
        if (self.picker.active != null and k != .kitty and k != .attributes and k != .status) {
            if (self.picker.sessionScope()) |all| {
                if (k == .tab) {
                    const expanded = try self.editor.expanded();
                    defer if (expanded) |bytes| self.editor.gpa.free(bytes);
                    return self.sessions(try cli.trimPipe(expanded orelse self.editor.text.items), !all);
                }
                if (k == .enter and !self.picker.waiting()) {
                    if (self.redraw or self.picker.missing) return;
                    if (self.picker.sessionLabel(&self.editor)) |label| {
                        try self.newline();
                        try self.term.display(label, false);
                        try self.newline();
                        self.editor.reset();
                    }
                    self.picker.dismiss();
                    self.hold_enter = true;
                    self.redraw = true;
                    return;
                }
            }
            if (k == .escape or (k == .enter and self.picker.waiting())) {
                if (k == .escape) {
                    self.parser.dismissedEscape();
                    self.theme.dismissed = self.editor.version;
                    self.editor.guardCommand(null);
                }
                self.hold_enter = true;
                self.picker.dismiss();
                self.redraw = true;
                return;
            }
            if (k == .tab or k == .enter) {
                if (self.picker.waiting() or self.redraw) return;
                if (self.picker.requiresReview()) self.review_on_submit = true;
                return self.updatePicker(if (k == .enter) self.picker.confirm(&self.editor) else self.picker.accept(&self.editor));
            }
            if (k == .up or k == .down) {
                // A pending picker owns its navigation keys too; never recall and send history.
                if (!self.picker.waiting()) {
                    self.picker.move(k == .up);
                    self.redraw = true;
                }
                return;
            }
            if (k != .interrupt and k != .pause) self.hold_enter = true;
            self.picker.dismiss();
            self.redraw = true;
        }
        switch (k) {
            .queue_steer, .queue_follow => return self.enqueue(k),
            .restore_queue => return self.restoreQueue(),
            .tab => {
                if (!self.term.ansi or self.run.active() or self.rejected or self.parser.stale or self.term.columns() < 4) return;
                const s = self.out.session;
                const sources = self.out.sources orelse return;
                const catalog = if (sources.ready) sources.current.catalog else null;
                const text = self.editor.text.items;
                if (sources.ready and self.editor.cursor == text.len) {
                    if (std.mem.cutPrefix(u8, text, "/tree ")) |query| return self.updatePicker(self.picker.selectLocal(&self.editor, s, .tree, query));
                    if (std.mem.cutPrefix(u8, text, "/settings ")) |query| return self.updatePicker(self.picker.selectLocal(&self.editor, s, .settings, query));
                }
                return self.updatePicker(self.picker.startScoped(&self.editor, catalog, s.cwd, s.credential_files, self.reporter.options.scoped_models));
            },
            .interrupt, .escape => return self.cancel(),
            .pause => {
                self.pause = true;
                self.rest = &.{};
                self.out.session.abort();
                return;
            },
            .eof => {
                if (self.run.active() or self.editor.text.items.len == 0) {
                    self.stopping = true;
                    self.rest = &.{};
                    self.out.session.abort();
                } else if (self.parser.handoff == .none and !self.parser.stale) {
                    // An old Ctrl+D must not delete the slash of a newly revealed local command.
                    try self.editor.edit(.delete);
                    self.redraw = true;
                }
                return;
            },
            .kitty, .attributes => return self.term.negotiate(k == .kitty),
            .status => return self.reporter.negotiated(),
            .ambiguous_edit => |byte| return self.editor.guardCommand(byte),
            .bad_paste => return self.rejectEdit(false),
            .enter => {
                if (self.run.active()) {
                    self.held = true;
                    if (self.parser.encoding != .event) self.review_on_submit = true;
                    self.rejected = false;
                    return;
                }
                if (self.rejected) {
                    self.rejected = false;
                    return;
                }
                return self.submit();
            },
            else => {},
        }
        if (k == .up or k == .down) self.editor.rows.resize(self.term.columns() -| 3);
        self.editor.edit(k) catch |err| switch (err) {
            error.LimitExceeded => return self.rejectEdit(false),
            error.TooManyPastes => return self.rejectEdit(true),
            else => return err,
        };
        self.cursor_only = cursor_only and self.editor.activeReview() == null;
        self.rejected = false;
        self.redraw = true;
    }
    fn rejectEdit(self: *Ui, too_many: bool) !void {
        if (!self.rejected) try self.term.write(if (too_many) "\r\n[Limit: 256 folded pastes; remove a block to continue, draft kept]\r\n" else "\r\n[Input cancelled, invalid or over 8 MiB; edit rejected, draft kept]\r\n");
        self.rejected = true;
        self.redraw = true;
    }
    fn render(self: *Ui, e: events.Event) !void {
        const t = self.term;
        switch (e.type) {
            .compaction_start => {
                try t.write("[Compacting context · Ctrl+C cancels]\r\n");
                try self.beginCompaction();
            },
            .compaction_end => {
                try self.endCompaction(e.result != null and e.errorMessage == null and e.aborted != true, e.willRetry == true);
                if (e.errorMessage) |reason| {
                    try t.write("[Compaction: ");
                    try t.display(reason, false);
                    try t.write("]\r\n");
                } else if (e.result != null) {
                    try self.reporter.sync(false);
                    try t.write(if (e.willRetry == true) "[Context compacted · retrying]\r\n" else "[Context compacted]\r\n");
                }
            },
            .auto_retry_start => {
                var buf: [128]u8 = undefined;
                try t.write(try std.fmt.bufPrint(&buf, "[Request not accepted · retry {d}/{d} in {d} ms · Ctrl+C cancels]\r\n", .{ e.attempt.?, e.maxAttempts.?, e.delayMs.? }));
            },
            .agent_start => {
                self.started = true;
                try t.write("[working · Ctrl+C to cancel]\r\n");
            },
            .message_start => if (e.message.?.role == .assistant) {
                self.streamed = false;
            },
            .message_update => {
                const delta = e.assistantMessageEvent.?;
                if (delta.type != .text_delta) return;
                if (!self.streamed) try t.write("ρ ");
                try t.display(delta.delta.?, true);
                self.streamed = true;
            },
            .entry_appended, .turn_end => try self.reporter.sync(false),
            .message_end => {
                const m = e.message.?;
                if (m.role == .user) self.queued.committed(self.editor.gpa, self) catch try self.recoverQueue();
                // Only turn_end confirms the whole batch has committed its results.
                if (m.role == .toolResult) return;
                if (m.stopReason == .toolUse) try self.reporter.clear() else try self.reporter.sync(false);
                if (m.role != .assistant) return;
                if (self.streamed) try self.newline();
                if (self.streamed and e.textReplaced == true) try t.write("[Final text updated]\r\n");
                if (!self.streamed or e.textReplaced == true) for (m.content) |part| {
                    const text = part.visibleText() orelse continue;
                    try t.write("ρ ");
                    try t.display(text, true);
                    try self.newline();
                };
                if (m.stopReason == .@"error") {
                    try t.write("Error: ");
                    try t.display(visible(m.errorMessage orelse "model request failed", 512), false);
                    try self.newline();
                }
                if (m.stopReason == .length) try t.write("[Output truncated]\r\n");
                if (m.requestOutcomeUnknown orelse false) {
                    try t.display(modes.request_warning, true);
                    self.warned = true;
                }
                self.completed = m.stopReason == .stop;
            },
            .tool_execution_start, .tool_execution_update, .tool_execution_end => try self.tools.render(self.editor.gpa, t, e),
            .agent_settled => {
                if (e.errorMessage) |why| {
                    try t.display(why, false);
                    try self.newline();
                }
                const aborted = e.aborted orelse false;
                if (aborted) {
                    self.completed = false;
                    try t.write("[Cancelled]\r\n");
                }
                try self.reporter.set(if (aborted) .idle else if (self.completed) .done else .@"error");
            },
            else => {},
        }
    }
    // Releasing a borrowed event can start tools or a second positional prompt. Resolve
    // a possible cancel first, without spinning on a readable worker pipe.
    fn waitingForEscape(self: *const Ui) bool {
        // A finished projection has no next action. Its draft handoff must own the suffix.
        return self.run.change == null and self.parser.waitingForEscape() and !self.stopping and !self.pause and !self.out.session.cancel.stopped();
    }
    fn event(self: *Ui) !void {
        if (self.run.change != null) return self.finishChange();
        const e = self.run.next() catch |err| blk: {
            try self.tools.clear(self.term);
            if (self.run.active() or (self.started and !self.run.recoverable(err))) return err;
            self.completed = false;
            try self.reporter.set(if (err == error.Aborted) .idle else .@"error");
            try self.term.write(if (err == error.Aborted) "[Cancelled]" else @errorName(err));
            try self.newline();
            break :blk null;
        };
        if (e) |packet| {
            if (packet == .confirmation) return self.showQuestion(packet.confirmation);
            if (packet == .before_claim) return self.run.release();
            const item = packet.event;
            try self.render(item);
            const sink: events.Sink = .{ .listeners = self.out.listeners };
            try sink.emit(item);
            self.run.release();
            return;
        }
        try self.tools.clear(self.term);
        self.tools.reset(self.editor.gpa);
        if (self.out.session.request_uncertain and !self.warned) {
            try self.term.display(modes.request_warning, true);
            self.warned = true;
        }
        self.out.session.request_uncertain = false;
        if (!self.completed) self.rest = &.{};
        if (self.compacting) try self.endCompaction(false, false);
        if (self.completed) try self.resumeQueue() else try self.recoverQueue();
        if (self.run.active()) return;
        if (self.hasUnsent()) self.rest = &.{};
        if (self.rest.len > 0 and self.review_on_submit) {
            self.rest = &.{};
            try self.term.write("[Ambiguous Escape · remaining command-line prompts not sent · review and re-enter manually]\r\n");
        }
        try self.launchRemaining();
        if (self.run.active()) return;
        if (self.held and self.editor.text.items.len > 0) try self.term.write("[Draft kept · Enter to review]\r\n");
        self.redraw = true;
    }
    fn launchRemaining(self: *Ui) !void {
        while (!self.run.active() and self.rest.len != 0 and !self.stopping and !self.pause) {
            const text = self.rest[0];
            self.rest = self.rest[1..];
            try self.launch(text, &.{}, false);
        }
    }
    fn loop(self: *Ui, initial: Bytes, images: []const msg.Block) !void {
        const source = &self.out.sources.?.current;
        const available = try self.theme.configure(self.term, source.theme, source.true_color, source.catalog.themes);
        try self.term.start();
        if (self.term.color) self.parser.palette = &self.term.palette;
        if (!available) try self.term.write("[Theme unavailable · using system]\r\n");
        if (self.out.session.writes) |scope| if (scope.policy.files or scope.policy.shell) {
            scope.policy.host = .{ .ctx = self, .ask = ask, .alive = live };
        };
        try self.out.bind();
        try self.reporter.refresh();
        try self.banner();
        if (initial.len > 0 or images.len > 0) try self.launch(initial, images, false);
        try self.launchRemaining();
        var buf: [16384]u8 = undefined;
        while (os.signalStatus() == 0 and (!self.stopping or self.run.active())) {
            if (tty.interrupted.swap(false, .acq_rel) and self.parser.handoff != .view) {
                // On view exit the handoff still needs the old key prefix to discard its tail.
                if (!self.parser.in_view) self.parser.interrupt();
                try self.cancel();
            }
            if (tty.pause_requested.swap(false, .acq_rel)) {
                self.parser.returned_by = null; // SIGTSTP cannot be a repeat of a terminal byte.
                try self.key(.pause);
            }
            if (self.pause and !self.run.active()) {
                // Suspension hands the input device back to the shell, ending this byte stream.
                self.parser.reset();
                self.parser.returned_by = null;
                try self.newline();
                try self.term.pause();
                if (os.signalStatus() != 0) break;
                self.pause = false;
                if (self.parser.in_view) {
                    try self.term.enterView();
                    self.view.last = null;
                }
                try self.reporter.refresh();
                self.redraw = true;
            }
            if (tty.resized.swap(false, .acq_rel)) {
                self.cursor_only = false;
                self.view.last = null; // A coalesced resize can clip cells and end at the old size.
                self.editor.rows.preferred = null; // Coalesced resizes can return to the old width.
                self.editor.rows.resize(self.term.columns() -| 3);
                self.redraw = true;
            }
            if (self.parser.in_view and try self.view.advance(self.out.session)) self.redraw = true;
            try self.term.cursor(!self.parser.in_view and self.parser.handoff == .none and (!self.run.active() or self.dialog != null or self.compacting));
            try self.draw();
            // A delayed Enter can be in a later read. Keep parsing (especially
            // bracketed paste) without submitting until the displayed draft owns fresh input.
            if ((self.parser.handoff != .none or self.hold_enter) and !self.stopping and !self.pause) {
                // An old Alt+Enter may already finish in the first drain read, before EAGAIN.
                if (self.parser.handoff == .draft and self.parser.partial()) self.parser.discardPartial();
                const got = c.read(self.term.fd, &buf, buf.len);
                if (got > 0) {
                    try self.parser.feed(buf[0..@intCast(got)], os.nowMs(.MONOTONIC), self);
                    continue;
                }
                if (got < 0 and c.errno(got) == .INTR) continue;
                if (got == 0 or c.errno(got) != .AGAIN) return error.TerminalLost;
                // Resolve a second bare ESC on the old side of the handoff. Otherwise the
                // next fresh text (even "OK", an apparent SS3 key) can disappear.
                if (self.parser.handoff != .none and (self.parser.handoff != .view or self.parser.state != .esc)) {
                    self.parser.discardPartial();
                    try self.term.cursor(true);
                    self.parser.handoff = .none;
                }
                // Completion protects submission only. Preserve edits and pastes following Tab.
                if (self.hold_enter and !self.parser.pendingKey()) {
                    self.hold_enter = false;
                    self.compact_handoff = false;
                    if (@hasDecl(@import("root"), "completionDrained")) @import("root").completionDrained();
                }
            }
            var fds = [_]c.pollfd{
                .{ .fd = if (self.stopping or self.pause) -1 else self.term.fd, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = if (self.run.active() and !self.waitingForEscape()) self.run.fds[0] else -1, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = self.picker.watch(0, self.parser.partial()), .events = c.POLL.IN, .revents = 0 },
                .{ .fd = self.picker.watch(1, self.parser.partial()), .events = c.POLL.IN, .revents = 0 },
            };
            const n = c.poll(&fds, fds.len, if (self.view.searching()) 0 else 50);
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.TerminalLost;
            }
            if (os.signalStatus() != 0) break;
            if (tty.interrupted.load(.acquire) or tty.pause_requested.load(.acquire)) continue;
            if (fds[0].revents != 0) {
                const got = c.read(self.term.fd, &buf, buf.len);
                if (got == 0) return error.TerminalLost;
                if (got < 0) {
                    if (c.errno(got) != .AGAIN and c.errno(got) != .INTR) return error.TerminalLost;
                } else try self.parser.feed(buf[0..@intCast(got)], os.nowMs(.MONOTONIC), self);
            } else try self.parser.expire(os.nowMs(.MONOTONIC), self);
            if (fds[1].revents != 0 and !self.waitingForEscape()) try self.event();
            // A split escape sequence or paste may already be moving or replacing the draft.
            try self.updatePicker(self.picker.poll(&self.editor, !self.parser.partial() and fds[0].revents == 0));
        }
        if (self.stopping and os.signalStatus() == 0) try self.reporter.clear();
        if (!self.parser.in_view) try self.newline();
    }
};

pub fn serve(out: *modes.Output, initial: Bytes, images: []const msg.Block, rest: []const Bytes, options: *const cli.Options) !u8 {
    var term = try tty.Terminal.open();
    defer term.close();
    const gpa = out.session.gpa;
    var self: Ui = .{ .out = out, .term = &term, .reporter = try reports.Reports.init(out.session, &term, options), .run = .{ .session = out.session }, .parser = .{ .gpa = gpa }, .editor = .{ .gpa = gpa }, .view = .{ .scratch = .{ .gpa = gpa } }, .rest = rest };
    defer self.view.deinit();
    defer self.queued.deinit(gpa);
    defer for (&self.unsent) |*saved| saved.clear(gpa);
    defer self.tools.reset(gpa);
    defer self.reporter.deinit();
    defer self.editor.deinit();
    defer self.parser.deinit();
    const result = self.loop(initial, images);
    out.session.abort();
    const stopped = term.stop();
    const joined = self.picker.deinit();
    const worker_error = self.run.deinit();
    if (out.session.writes) |scope| scope.policy.host = null;
    if (out.session.request_uncertain and !self.warned) tty.diagnostic(modes.request_warning);
    out.session.request_uncertain = false;
    if (worker_error) |err| switch (err) {
        error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.StagingCleanupFailed, error.ProcessOutcomeUnknown, error.SessionWriteOutcomeUnknown, error.SessionSyncFailed => return err,
        else => {},
    };
    try stopped;
    try result;
    if (!joined) return error.CompletionShutdownTimeout;
    return 0;
}

test {
    _ = commands;
    _ = completion;
    _ = View;
    _ = input;
    _ = Editor;
    _ = reports;
    _ = @import("theme.zig");
}
