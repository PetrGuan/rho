//! Incremental terminal input, independent of the read size and clock source.
// Pi tui/src/{stdin-buffer,keys}.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const limits = @import("../limits.zig");
const replies = @import("color_reply.zig");
const Bytes = []const u8;
pub const Key = union(enum) {
    text: Bytes,
    paste: Bytes,
    bad_paste,
    ambiguous_edit: u8,
    review_restored,
    report_guard,
    report_timeout,
    confirm,
    queue_steer,
    queue_follow,
    restore_queue,
    enter,
    newline,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    up,
    down,
    history_previous,
    history_next,
    transcript,
    search,
    search_next,
    search_previous,
    page_up,
    page_down,
    clear,
    kill,
    interrupt,
    eof,
    pause,
    escape,
    tab,
    backtab,
    undo,
    kitty,
    attributes,
    status,
};
const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
const status_prefix = "7501;?";
const State = enum { normal, esc, csi, possible_key, ss3, control, control_esc, expired_st, cancelled_st, old_st, interrupted, pasting };
const PasteMode = enum { insert, reject, ignore };
pub const Encoding = enum { legacy, modify_other, csi, event };

pub const Parser = struct {
    gpa: std.mem.Allocator,
    palette: ?*@import("../platform/colors.zig").Reports = null,
    state: State = .normal,
    sequence: [128]u8 = undefined,
    len: usize = 0,
    full: bool = false,
    osc: bool = false,
    // A CSI-encoded Ctrl+C can interrupt a solicited OSC between any two bytes.
    suspended_osc: [128]u8 = undefined,
    suspended_len: ?usize = null,
    suspended_st: bool = false,
    suspended_at: ?i64 = null,
    suspended_cancelled: bool = false,
    osc_press: ?u21 = null,
    literal_from: ?usize = null,
    paste: std.ArrayList(u8) = .empty,
    matched: usize = 0,
    paste_mode: PasteMode = .insert,
    prefix: usize = 0,
    cut: usize = 0,
    signal_len: usize = 0,
    ambiguous_return: bool = false,
    deferred_cancel: bool = false,
    utf: [4]u8 = undefined,
    used: usize = 0,
    need: usize = 0,
    last: i64 = 0,
    stale: bool = false,
    reject_stale_paste: bool = false,
    stale_view: bool = false,
    pressed: ?u21 = null,
    encoding: Encoding = .legacy,
    key_code: ?u21 = null,
    in_view: bool = false,
    handoff: enum { none, draft, view } = .none,
    // Not a parsing prefix: consecutive untagged actions can outlive an ESC timeout.
    returned_by: ?struct { key: ?std.meta.Tag(Key), encoding: ?Encoding, code: ?u21, suffix: ?u8 = null } = null,
    check_submission: bool = false,

    // A lost press may repeat, but suppressing arbitrary fresh text is unsafe.
    fn lostPress(self: *Parser) void {
        if (self.handoff == .view or self.stale) self.check_submission = true;
    }
    /// A discarded press may still be held after the handoff, regardless of read boundaries.
    pub fn discardKey(self: *Parser, k: Key) void {
        if (k == .backtab) return;
        // A timed-out prefix may still be a split reverse Tab. Keep the actual exit key.
        if (k == .escape and self.handoff == .view and self.returned_by != null and self.prefix == 1 and self.cut == 1) return;
        // Typeahead can also end the run of identical q presses that closed the view.
        if (self.returned_by != null and self.returned_by.?.key == .text) _ = self.held(k);
        if (self.encoding == .event) return;
        // A held Shift/Option+Enter may repeat as Enter after the modifier is released.
        if (k == .newline and (self.handoff == .view or (self.stale and self.stale_view))) self.check_submission = true;
        switch (k) {
            .enter => self.check_submission = true,
            .text => self.lostPress(),
            .paste, .bad_paste, .transcript, .attributes, .kitty, .status, .ambiguous_edit, .review_restored => {},
            else => self.returned_by = .{ .key = std.meta.activeTag(k), .encoding = self.encoding, .code = self.key_code },
        }
    }
    fn endSearchHold(self: *Parser) void {
        if (self.returned_by != null and self.returned_by.?.key == .search) self.returned_by = null;
    }
    pub fn held(self: *Parser, k: Key) bool {
        const last = self.returned_by orelse return false;
        switch (k) {
            .attributes, .kitty, .status, .ambiguous_edit, .review_restored => return false,
            else => {},
        }
        const same_key = if (k == .text)
            k.text.len == 1 and k.text[0] == last.code
        else
            last.code == null or self.key_code == null or last.code == self.key_code;
        if (same_key and self.encoding != .event and (last.encoding == null or self.encoding == last.encoding) and std.meta.activeTag(k) == last.key) {
            if (k == .escape) self.dismissedEscape();
            // A suppressed cancel could also mean the user expects an empty editor.
            if (!self.in_view and (k == .escape or k == .interrupt or k == .eof or k == .text)) self.check_submission = true;
            // Navigation may repeat in a view. Toggling Find again would route the
            // following query to list shortcuts instead of the search editor.
            return !self.in_view or k == .search;
        }
        self.returned_by = null;
        return false;
    }

    pub fn deinit(self: *Parser) void {
        self.paste.deinit(self.gpa);
    }
    pub fn reset(self: *Parser) void {
        self.suspended_len = null;
        self.osc_press = null;
        self.literal_from = null;
        self.pressed = null;
        self.stale = false;
        self.reject_stale_paste = false;
        self.state = .normal;
        self.used = 0;
        self.prefix = 0;
        self.ambiguous_return = false;
        self.deferred_cancel = false;
        self.paste.clearRetainingCapacity();
    }
    fn possibleTerminator(self: *const Parser) bool {
        return self.state == .possible_key and self.sequence[self.len - 1] == 27;
    }
    fn restorePrefix(self: *Parser) void {
        if (self.state == .possible_key and (self.sequence[0] == ']' or std.mem.startsWith(u8, self.sequence[0..self.len], "[?"))) self.state = .esc;
        if (self.state == .expired_st or self.state == .cancelled_st) self.state = .control_esc;
        if (self.state == .interrupted) self.state = .esc;
        if (self.state != .esc or self.len == 0) return;
        self.osc = self.sequence[0] == ']';
        self.state = if (self.osc) .control else .csi;
        if (self.osc and self.sequence[self.len - 1] == 27) {
            self.state = .control_esc;
            self.len -= 1;
        }
        self.len -= 1;
        std.mem.copyForwards(u8, self.sequence[0..self.len], self.sequence[1..][0..self.len]);
    }
    // The final ESC of a candidate OSC is either ST or the start of an old key.
    // It must not start a second cancellation timer or shed a paste introducer.
    fn holdTerminator(self: *Parser) void {
        self.reset();
        self.state = .old_st;
        self.stale = true;
        self.stale_view = false;
        self.reject_stale_paste = true;
    }
    fn expireTerminator(self: *Parser, now: i64, sink: anytype) !void {
        if (self.stale or now - self.last < 150 or self.len == 0) return;
        // A plausible color can wait for ST, but an active run cannot keep starting effects.
        if (self.state == .control_esc and self.expectsSt()) {
            self.state = .expired_st;
            return sink.key(.report_timeout);
        }
        if (self.state == .esc and self.sequence[0] == ']') {
            // The initial Escape still owes a cancel. Preserve the possible OSC for
            // a late ST, but on mismatch replay all text typed after that Escape.
            try self.cancelEscape(sink);
            if (self.state == .interrupted) self.signal_len = 0;
            if (self.state == .cancelled_st) self.literal_from = 0;
            return sink.key(.report_guard);
        }
        if (self.state != .interrupted and self.state != .possible_key) return;
        if (self.sequence[self.len - 1] != 27) return;
        try sink.key(.report_guard);
        if (self.state == .interrupted and self.sequence[0] == ']') {
            self.restorePrefix();
            self.state = .cancelled_st;
            self.literal_from = self.signal_len;
            return;
        }
        self.state = .esc;
        self.restorePrefix();
        self.holdTerminator();
    }
    pub fn interrupt(self: *Parser) void {
        self.restorePrefix();
        if (self.state == .pasting) {
            if (self.paste_mode == .insert) self.paste_mode = .reject;
            return;
        }
        if (self.palette != null and (self.state == .control_esc or self.state == .old_st)) {
            self.reset();
            self.state = .cancelled_st;
            return;
        }
        const osc = self.state == .control and self.osc;
        if (!self.full and (osc or self.state == .csi)) {
            if (replies.interrupted(self.palette, &self.sequence, self.len, osc)) |count| {
                self.reset();
                self.state = .interrupted;
                self.signal_len = count;
                self.len = count;
                return;
            }
        }
        const prefix = switch (self.state) {
            .esc, .old_st => 1,
            .csi => if (std.mem.startsWith(u8, "200", self.sequence[0..self.len])) 2 + self.len else 0,
            .possible_key => if (std.mem.startsWith(u8, "[200", self.sequence[0..self.len])) 1 + self.len else 0,
            else => self.prefix,
        };
        self.reset();
        self.prefix = prefix;
        self.cut = prefix;
    }
    fn beginPaste(self: *Parser, mode: PasteMode) void {
        self.state = .pasting;
        self.matched = 0;
        self.paste_mode = mode;
        self.paste.clearRetainingCapacity();
    }
    fn canSuspendOsc(self: *const Parser) bool {
        return self.osc and !self.full and self.palette != null and replies.possibleOsc(self.palette, self.sequence[0..self.len]);
    }
    fn suspendOsc(self: *Parser, state: State) void {
        const len = self.len;
        self.begin(state);
        self.suspended_len = len;
        self.suspended_st = state == .esc;
        self.suspended_at = self.last;
        self.suspended_cancelled = false;
        @memcpy(self.suspended_osc[0..len], self.sequence[0..len]);
    }
    fn resumeOsc(self: *Parser) void {
        self.len = self.suspended_len orelse return;
        self.literal_from = null;
        self.state = if (self.suspended_st) .cancelled_st else .control;
        @memcpy(self.sequence[0..self.len], self.suspended_osc[0..self.len]);
        self.suspended_len = null;
    }
    fn begin(self: *Parser, state: State) void {
        self.suspended_len = null;
        self.literal_from = null;
        if (state == .control) self.osc_press = null;
        self.state = state;
        self.len = 0;
        self.full = false;
    }
    fn add(self: *Parser, b: u8) void {
        if (self.len < self.sequence.len) {
            self.sequence[self.len] = b;
            self.len += 1;
        } else self.full = true;
    }
    fn expectsSt(self: *const Parser) bool {
        const p = self.palette orelse return false;
        return self.osc and !self.full and p.expectsOsc(self.sequence[0..self.len]);
    }
    fn pendingCsi(self: *const Parser) bool {
        return self.state == .csi and self.suspended_len != null and self.suspended_at != null;
    }
    pub fn waitingForEscape(self: *const Parser) bool {
        return !self.stale and (self.state == .esc or (self.state == .control_esc and self.palette != null) or self.pendingCsi());
    }
    pub fn consumedTimeout(self: *Parser) void {
        if (self.state == .csi) self.suspended_cancelled = true else self.state = .cancelled_st;
    }
    fn expireCsi(self: *Parser, now: i64, sink: anytype) !void {
        if (!self.stale and self.pendingCsi() and now - self.suspended_at.? >= 150) {
            self.suspended_at = null;
            try sink.key(.report_timeout);
        }
    }
    /// The owner invokes expiry during poll. No asynchronous timer survives a handoff.
    pub fn expire(self: *Parser, now: i64, sink: anytype) !void {
        try self.expireCsi(now, sink);
        if (now - self.last < 35) return;
        try self.expireTerminator(now, sink);
        // A palette reply can outlive focus. Wait for ST or classify a non-ST suffix in feed.
        if (self.state == .control_esc and (self.stale or self.palette != null) and !self.expectsSt()) {
            // Keep the OSC through the same grace period as a standalone Escape.
            if ((!self.stale or self.osc_press != null) and now - self.last < 150 and self.canSuspendOsc()) return;
            self.stale = false;
            self.begin(.esc);
        }
        if (self.state == .esc and self.suspended_len != null and now - self.last < 150) return;
        if (!self.stale and (self.state == .esc or (self.state == .interrupted and self.len > self.signal_len))) _ = try self.afterGap(now, "", sink);
    }
    fn afterGap(self: *Parser, now: i64, input: Bytes, sink: anytype) !usize {
        const interrupted = self.state == .interrupted;
        // Once cancelled, a possible OSC keeps its bounded prefix until BEL/ST or mismatch.
        const gap = if (interrupted and (self.sequence[0] == ']' or self.len == self.signal_len)) 0 else now - self.last;
        const answer = replies.probe(self.palette, gap, &self.sequence, &self.len, input);
        if (answer.decision == .wait) {
            if (interrupted and answer.taken != 0) self.last = now;
            return answer.taken;
        }
        if (answer.decision == .literal and answer.taken < input.len) {
            const next = input[answer.taken];
            if (next == 3) {
                self.restorePrefix();
                return answer.taken;
            }
            if (next == '[' and self.len >= 2 and self.sequence[0] == ']' and self.sequence[self.len - 1] == 27) {
                // Defer literal replay until the CSI distinguishes Ctrl+C from e.g. Enter.
                self.restorePrefix();
                self.last = now;
                self.suspendOsc(.csi);
                self.literal_from = if (interrupted) self.signal_len else 0;
                if (!interrupted) try sink.key(.escape);
                return answer.taken + 1;
            }
        }
        const saved = self.sequence;
        const len = self.len;
        self.len = 0;
        const from = if (interrupted and answer.decision == .literal) self.signal_len else 0;
        if (interrupted) {
            self.state = if (answer.decision == .literal) .normal else .esc;
        } else if (answer.decision == .literal) try self.cancelEscape(sink);
        // A plausible fragment replayed as text might now prefix a local slash command.
        if (answer.decision == .report or (len > from and (interrupted or gap >= 150 or len == saved.len))) try sink.key(.report_guard);
        if (len > from) {
            // A rejected prefix must not be claimed again by lateKey after cancellation.
            const palette = self.palette;
            defer self.palette = palette;
            if (answer.decision == .literal) self.palette = null;
            try self.parse(saved[from..len], now, sink);
        }
        return answer.taken;
    }
    fn cancelEscape(self: *Parser, sink: anytype) !void {
        self.interrupt();
        // A held Option/CSI key can start another ESC-prefixed repeat. Wait for its
        // suffix without cancelling the restored draft or forgetting the held key.
        if (self.returned_by) |last| {
            if (!self.in_view and self.handoff == .none and (last.encoding != .legacy or last.suffix != null)) {
                self.deferred_cancel = true;
                return self.dismissedEscape();
            }
        }
        try sink.key(.escape);
    }
    // The next read can finish an old key (ESC + CR, CSI-u, even a paste).
    // Resetting here could turn its suffix into a fresh submit.
    pub fn discardPartial(self: *Parser) void {
        self.restorePrefix();
        self.stale_view = self.handoff == .view;
        self.pressed = null; // No held key belongs to the newly focused draft.
        // In an unfinished OSC, an ESC already seen belongs to the old stream.
        // Its ST or key suffix must be discarded. An ESC read later starts a new key.
        if (self.state == .control_esc) self.state = .old_st;
        // An expired Escape already closed the view. Keep its CR/paste guards, not a stale key.
        if (self.ambiguous_return and !self.pendingKey()) return;
        self.trackStale();
    }
    pub fn partial(self: *const Parser) bool {
        return self.state != .normal or self.used != 0 or self.prefix != 0;
    }
    /// After Escape expires the old paste guard is not a key waiting for its final byte.
    pub fn pendingKey(self: *const Parser) bool {
        return self.state != .normal or self.used != 0 or self.prefix > self.cut;
    }
    /// Dismissing a menu or view keeps the draft. Save the ambiguity of a timed-out
    /// ESC until the next bytes distinguish text from a delayed terminal sequence.
    pub fn dismissedEscape(self: *Parser) void {
        self.ambiguous_return = self.prefix == 1 and self.cut == 1;
    }
    fn trackStale(self: *Parser) void {
        self.stale = self.partial();
        if (self.state == .pasting) {
            self.paste_mode = if (self.reject_stale_paste) .reject else .ignore;
            if (self.reject_stale_paste) self.stale = false;
        }
        if (!self.stale) self.reject_stale_paste = false;
    }
    const Ignore = struct {
        parser: *Parser,
        report: ?*?Key = null,
        pub fn key(self: @This(), k: Key) !void {
            if (self.report) |dest| switch (k) {
                .attributes, .kitty, .status => {
                    dest.* = k;
                    return;
                },
                else => {},
            };
            if (k != .report_guard) self.parser.discardKey(k);
        }
    };

    pub fn feed(self: *Parser, input: Bytes, now: i64, sink: anytype) !void {
        try self.expireCsi(now, sink);
        try self.expireTerminator(now, sink);
        if (self.state == .expired_st and input.len != 0) self.state = .control_esc;
        var start: usize = 0;
        while (self.stale and start < input.len) : (start += 1) {
            const byte = input[start];
            if (self.state == .old_st) {
                if (byte == 27 and self.osc_press != null and self.expectsSt()) {
                    self.stale = false;
                    self.state = .cancelled_st;
                    break;
                }
                if (byte == '[' and self.canSuspendOsc()) {
                    self.suspendOsc(.csi);
                    continue;
                }
                if (byte == '\\' and self.expectsSt()) {
                    try sink.key(.report_guard);
                    try self.endControl(sink);
                    self.trackStale();
                    continue;
                }
                if (byte == '\\' and self.palette != null) {
                    self.reset();
                    break;
                }
                self.begin(.esc);
            }
            // Editing controls can clear the draft even while an old OSC is
            // incomplete. Its text, CR and LF remain quarantined until ST/BEL or a new key.
            if (self.state == .control) if (control(byte)) |key| switch (key) {
                .enter, .confirm, .newline, .escape, .pause => {}, // payload, introducer or SUB
                else => try sink.key(key),
            };
            // A new ESC or editing control delimits a fresh key, not a suffix
            // of the old key. Never break an unfinished bracketed paste here.
            if (self.state == .control_esc) {
                // A fresh CSI can be the release of the key that ended the old view.
                if (byte == '[' and self.osc_press != null and self.canSuspendOsc()) {
                    self.stale = false;
                    break;
                }
                if (byte == '\\' and self.expectsSt() and now - self.last >= 35) try sink.key(.report_guard);
                try self.expire(now, sink);
                if (!self.stale) break;
            }
            if (self.state == .control_esc and byte != '\\') {
                self.reset();
                self.begin(.esc);
                // Two fresh control keys are distinct; ESC+Enter alone is Alt+Enter.
                if (self.state == .esc and control(byte) != null and byte != '\r' and byte != '\n') {
                    self.reset();
                    try sink.key(.escape);
                }
                break;
            }
            if (self.state != .pasting and self.state != .control and byte != '\r' and byte != '\n' and byte != 25 and (control(byte) != null or (self.used != 0 and byte & 0xc0 != 0x80))) {
                self.reset();
                break;
            }
            // A focus handoff retires key events, not this terminal's pending negotiations.
            var report: ?Key = null;
            try self.parse(input[start..][0..1], now, Ignore{ .parser = self, .report = if (self.palette != null) &report else null });
            self.trackStale();
            if (report) |event| try sink.key(event);
        }
        // A stale OSC can have handed the same read back with a new ESC pending.
        if (self.state == .interrupted) {
            start += try self.afterGap(now, input[start..], sink);
        } else if (!self.stale and now - self.last >= 35) {
            if (self.palette != null and self.state == .control_esc and start < input.len and input[start] != 3) {
                if ((input[start] == '\\' or input[start] == 27) and self.expectsSt()) {
                    try sink.key(.report_guard);
                } else if (input[start] == '[' and self.canSuspendOsc()) {
                    // A delayed key must not submit an old draft or release a pending effect.
                    try sink.key(.report_timeout);
                } else self.begin(.esc);
            }
            if (self.possibleTerminator() and start < input.len and input[start] != '\\' and input[start] != 3) try self.replayLate(sink);
            if (self.palette != null and self.state == .esc) {
                if (self.suspended_len != null and start < input.len and input[start] == '[') {
                    try sink.key(.report_guard);
                } else start += try self.afterGap(now, input[start..], sink);
            }
        }
        if (start < input.len) try self.parse(input[start..], now, sink);
    }
    fn optionKey(self: *Parser, byte: u8, key: ?Key) void {
        // A q that closed the list can also be the delayed suffix of Option+q.
        if (self.handoff == .view) if (self.returned_by) |*last| {
            if (last.key == .text and last.code == byte) {
                last.suffix = byte;
                return;
            }
        };
        self.returned_by = .{
            .key = if (key) |k| std.meta.activeTag(k) else null,
            .encoding = null,
            .code = if (byte > 0 and byte <= 26 and byte != '\r' and byte != '\n') byte - 1 + 'a' else physical(byte),
            .suffix = byte,
        };
    }
    // A shifted symbol (e.g. ! vs 1) does not identify the base key without a layout.
    fn unknownBase(self: *const Parser) bool {
        const last = self.returned_by orelse return false;
        const b = last.suffix orelse return false;
        return b >= 32 and b != 127 and !std.ascii.isAlphabetic(b);
    }
    fn parse(self: *Parser, input: Bytes, now: i64, sink: anytype) !void {
        self.last = now;
        for (input) |byte| {
            // Raw Ctrl+C cancels the action, never turns a framed reply's tail into keys.
            if (byte == 3 and !self.stale and self.palette != null and self.state != .normal and self.state != .pasting) {
                self.literal_from = null;
                self.restorePrefix();
                if (self.state == .control_esc) self.state = .cancelled_st;
                if (self.state == .esc and self.handoff == .none) {
                    self.interrupt();
                    if (self.in_view) self.dismissedEscape();
                } else if (self.state == .csi and !std.mem.startsWith(u8, self.sequence[0..self.len], "?")) self.interrupt();
                if (self.state == .normal or self.state == .control or self.state == .cancelled_st or self.state == .csi) {
                    try sink.key(.interrupt);
                    continue;
                }
            }
            // The first ESC belongs to ST; the second may introduce a whole key, including release.
            if (byte == 27 and (self.state == .control_esc or self.state == .cancelled_st) and self.expectsSt()) {
                self.suspendOsc(.esc);
                try sink.key(.report_guard);
                continue;
            }
            if (self.state == .cancelled_st) {
                if (byte == '\\' and self.expectsSt()) {
                    try sink.key(.report_guard);
                    try self.endControl(sink);
                    continue;
                }
                if (self.literal_from) |from| {
                    self.suspendOsc(.csi);
                    self.literal_from = from;
                    self.suspended_cancelled = true;
                    if (byte == '[') continue;
                    try self.replayLiteral(sink);
                }
                self.reset();
                if (byte == '[' or byte == 'O') {
                    if (byte == '[' and self.canSuspendOsc()) self.suspendOsc(.possible_key) else self.begin(.possible_key);
                    self.reject_stale_paste = true;
                    self.add(byte);
                    continue;
                }
            }
            if (self.deferred_cancel and self.ambiguous_return and byte != '[' and byte != 'O' and byte != ']') {
                self.deferred_cancel = false;
                self.ambiguous_return = false;
                self.prefix = 0;
                // Home and Ctrl+A have the same editor action but only Ctrl+A can
                // repeat as 0x01. Option+Ctrl+D can repeat as either 0x04 or 'd'.
                const code = if (byte > 0 and byte <= 26) byte - 1 + 'a' else physical(byte);
                if (self.returned_by) |*last| {
                    const option = last.key != .text or last.suffix != null;
                    if (option and (last.suffix == byte or last.code == code or last.code == byte)) {
                        if (last.key != .text) last.encoding = null;
                        self.check_submission = true;
                        try sink.key(.review_restored);
                        continue;
                    }
                }
                if (self.unknownBase() and byte >= 32 and byte != 127) {
                    self.check_submission = true;
                    self.ambiguous_return = true;
                } else try sink.key(.escape);
            }
            const after_escape = self.ambiguous_return;
            if (after_escape) {
                self.ambiguous_return = false;
                self.prefix = 0;
                // Legacy Option+Enter and Option+Backspace have a one-byte suffix.
                const line_break = byte == '\r' or byte == '\n';
                if (line_break or byte == 8 or byte == 127) {
                    if (line_break) self.discardKey(.enter);
                    self.optionKey(byte, if (line_break) .newline else .backspace);
                    continue;
                }
                if (byte == '[' or byte == 'O' or byte == ']') {
                    self.begin(.possible_key);
                    self.add(byte);
                    continue;
                }
                // A recall replaces the entire draft, so guard its result, not the outgoing copy.
                if (control(byte)) |key| switch (key) {
                    .interrupt, .eof, .pause, .confirm => {
                        // Don't let a late Option chord clear a draft or exit a memory session.
                        self.optionKey(byte, key);
                        try sink.key(.review_restored);
                        continue;
                    },
                    .undo, .history_previous, .history_next => {
                        try sink.key(key);
                        self.optionKey(byte, key);
                        try sink.key(.review_restored);
                        continue;
                    },
                    else => {},
                };
                // Legacy Option+letter looks exactly like fresh text after a timed-out Esc.
                if (byte != 0x1b) try sink.key(.{ .ambiguous_edit = byte });
            }
            if (self.state == .possible_key and try self.lateKey(byte, sink)) {
                if (self.state != .possible_key and self.deferred_cancel) {
                    self.check_submission = true;
                    self.deferred_cancel = false;
                }
                continue;
            }
            if (self.prefix != 0) {
                if (self.prefix == 1 and byte == '\\' and self.palette != null and self.palette.?.pending != null) try sink.key(.report_guard);
                // A timed-out bare ESC can be the first byte of an asynchronous reply.
                if (self.palette != null and ((self.prefix == 1 and byte == ']' and self.palette.?.pending != null) or (self.prefix == 2 and byte == '?'))) {
                    self.prefix = 0;
                    self.begin(.possible_key);
                    if (byte == '?') self.add('[');
                    self.add(byte);
                    continue;
                }
                if (byte == paste_start[self.prefix]) {
                    self.prefix += 1;
                    if (self.prefix == paste_start.len) {
                        self.prefix = 0;
                        self.beginPaste(.reject);
                    }
                    continue;
                }
                // If this wasn't a paste after all, keep only characters typed after cancellation.
                if (self.prefix > self.cut) try sink.key(.{ .text = paste_start[self.cut..self.prefix] });
                self.prefix = 0;
            }
            if (self.state == .pasting) {
                // Even an over-budget paste owns its input through the closing marker.
                if (self.paste_mode == .insert) {
                    if (self.paste.items.len == limits.max.frame + paste_end.len) self.paste_mode = .reject else try self.paste.append(self.gpa, byte);
                }
                self.matched = if (byte == paste_end[self.matched]) self.matched + 1 else @intFromBool(byte == paste_end[0]);
                if (self.matched == paste_end.len) {
                    self.state = .normal;
                    if (self.paste_mode == .ignore) continue;
                    if (self.paste_mode == .reject) {
                        try sink.key(.bad_paste);
                    } else {
                        const data = self.paste.items[0 .. self.paste.items.len - paste_end.len];
                        if (!std.unicode.utf8ValidateSlice(data)) try sink.key(.bad_paste) else try sink.key(.{ .paste = data });
                    }
                    self.paste.clearRetainingCapacity();
                }
                continue;
            }
            if (self.used > 0) {
                if (byte & 0xc0 == 0x80) {
                    self.utf[self.used] = byte;
                    self.used += 1;
                    if (self.used == self.need) {
                        const bytes = self.utf[0..self.used];
                        self.used = 0;
                        const cp = std.unicode.utf8Decode(bytes) catch continue;
                        if (!self.stale) self.pressed = cp;
                        try sink.key(.{ .text = bytes });
                    }
                    continue;
                }
                self.used = 0;
            }
            // A control swallowed inside an unfinished escape can still repeat after focus
            // changes. Paste payload has already been handled above and is never a key.
            const crossing = self.in_view or self.handoff != .none or self.stale;
            if (crossing and self.state != .normal) if (control(byte)) |key| switch (key) {
                .escape => {}, // Starts a new sequence.
                // Even if ESC would map CR to a newline, a held key can next emit a bare CR.
                .enter => if (self.handoff == .view or (self.stale and self.stale_view)) self.discardKey(key),
                else => if (self.state == .esc) self.optionKey(byte, key) else self.discardKey(key),
            };
            if (self.state != .normal and (byte == 0x18 or byte == 0x1a)) {
                self.state = .normal;
                continue;
            }
            if (self.state == .control_esc) {
                if (byte == '\\') {
                    try self.endControl(sink);
                    continue;
                }
                if (byte == '[' and self.canSuspendOsc()) {
                    self.suspendOsc(.csi);
                    continue;
                }
                self.begin(.esc);
            }
            if (self.state == .control) {
                switch (byte) {
                    0x07 => try self.endControl(sink),
                    0x1b => self.state = .control_esc,
                    else => self.add(byte),
                }
                continue;
            }
            if (byte == 0x1b) {
                if (self.state == .esc) try sink.key(.escape);
                self.begin(.esc);
                continue;
            }
            switch (self.state) {
                .esc => switch (byte) {
                    '[' => self.state = .csi,
                    'O' => self.begin(.ss3),
                    ']', 'P', '_', '^', 'X' => {
                        self.osc = byte == ']';
                        self.begin(.control);
                    },
                    '\r', '\n' => {
                        self.state = .normal;
                        try sink.key(.newline);
                        if (crossing) self.optionKey(byte, .newline);
                    },
                    else => {
                        if (byte >= 32 and byte != 127) {
                            self.lostPress();
                            if (crossing) self.optionKey(byte, null);
                        }
                        self.state = .normal;
                    },
                },
                .csi, .ss3 => {
                    if (byte >= 0x40 and byte <= 0x7e) {
                        if (self.state == .ss3 and !self.stale) self.endSearchHold();
                        self.state = .normal;
                        if (self.full) self.lostPress() else try self.dispatch(self.sequence[0..self.len], byte, sink);
                    } else if (byte >= 0x20 and byte <= 0x3f) self.add(byte) else self.state = .normal;
                },
                .normal => {
                    // The first press and a later repeat may both split after the ESC.
                    defer if (after_escape) self.optionKey(byte, control(byte));
                    if (!self.stale) {
                        self.pressed = byte;
                        self.endSearchHold(); // Includes unbound control bytes, not escape replies.
                    }
                    if (byte >= 128) {
                        self.need = std.unicode.utf8ByteSequenceLength(byte) catch continue;
                        self.utf[0] = byte;
                        self.used = 1;
                    } else if (byte >= 32 and byte != 127) {
                        try sink.key(.{ .text = &.{byte} });
                    } else if (self.in_view and byte == 7) {
                        try sink.key(.search_next);
                    } else if (control(byte)) |action| try sink.key(action);
                },
                else => unreachable,
            }
        }
    }
    // A late suffix must not turn a local slash command into model input. Replay
    // non-keys (e.g. OK, [go] or [123]) as text, then parse the mismatching byte.
    fn lateKey(self: *Parser, byte: u8, sink: anytype) !bool {
        defer if (self.state != .possible_key) {
            self.suspended_len = null;
            self.reject_stale_paste = false;
        };
        const start = self.sequence[0];
        if (start == ']' or (start == '[' and (if (self.len == 1) byte else self.sequence[1]) == '?')) {
            if (self.len < self.sequence.len) {
                self.sequence[self.len] = byte;
                switch (replies.classify(self.palette, self.sequence[0 .. self.len + 1])) {
                    .literal => {},
                    .wait => {
                        self.len += 1;
                        return true;
                    },
                    .report => {
                        self.state = .normal;
                        if (self.palette != null) {
                            try sink.key(.report_guard);
                            if (start == '[') {
                                try self.dispatch(self.sequence[1..self.len], byte, sink);
                            } else if (std.mem.startsWith(u8, self.sequence[1..self.len], status_prefix)) {
                                try sink.key(.status);
                            } else self.palette.?.osc(self.sequence[1 .. self.len - @intFromBool(byte == '\\')]);
                        }
                        return true;
                    },
                }
            }
        } else {
            if (self.len < self.sequence.len and (std.ascii.isDigit(byte) or byte == ';' or byte == ':' or byte == '?')) {
                self.add(byte);
                return true;
            }
            self.state = .normal;
            const params = self.sequence[1..self.len];
            // Navigation, Shift+Tab, function keys, focus reports and keypad Enter
            // are terminal input even when there is no editor binding for them.
            if (std.mem.findScalar(u8, if (start == '[') "EIOPQRSZ" else "EMPQRS", byte) != null) return true;
            if (navigation(byte) != null or (params.len != 0 and (byte == 'u' or byte == '~'))) {
                if (byte == '~' and std.mem.eql(u8, params, "200")) {
                    self.beginPaste(if (self.reject_stale_paste) .reject else .ignore);
                } else {
                    // Decode exactly as for a stale CSI split after the introducer.
                    const stale = self.stale;
                    self.stale = true;
                    defer self.stale = stale;
                    try self.dispatch(params, byte, Ignore{ .parser = self });
                }
                return true;
            }
        }
        try self.replayLate(sink);
        // A literal [, ] or O can itself be the beginning of another held Option repeat.
        if (self.len == 1 and byte == 0x1b) self.optionKey(start, null);
        return false;
    }
    fn replayLate(self: *Parser, sink: anytype) !void {
        const start = self.sequence[0];
        const escape = self.possibleTerminator();
        if (escape) self.len -= 1;
        self.state = .normal;
        if (self.deferred_cancel) {
            self.deferred_cancel = false;
            if (self.unknownBase() or (self.returned_by != null and self.returned_by.?.code == physical(start))) {
                self.check_submission = true;
            } else try sink.key(.escape);
        } else try sink.key(.{ .ambiguous_edit = start });
        try sink.key(.{ .text = self.sequence[0..self.len] });
        if (escape) self.begin(.esc);
    }
    fn endControl(self: *Parser, sink: anytype) !void {
        self.state = .normal;
        self.osc_press = null;
        self.literal_from = null;
        if (!self.osc) return;
        const body = self.sequence[0..self.len];
        if (std.mem.startsWith(u8, body, status_prefix)) return sink.key(.status);
        if (!self.full) if (self.palette) |reports| reports.osc(body);
    }
    fn replayLiteral(self: *Parser, sink: anytype) !void {
        const from = self.literal_from orelse return;
        self.literal_from = null;
        const len = self.suspended_len orelse return;
        if (from == 0) try sink.key(.{ .text = "]" }) else try sink.key(.report_guard);
        const start = from -| 1;
        if (start < len) try sink.key(.{ .text = self.suspended_osc[start..len] });
    }
    fn dispatch(self: *Parser, params: Bytes, final: u8, sink: anytype) !void {
        defer self.suspended_len = null;
        if (std.mem.startsWith(u8, params, "?") or (final != 'u' and !(final == '~' and std.mem.startsWith(u8, params, "27;")))) try self.replayLiteral(sink);
        if (std.mem.startsWith(u8, params, "?")) switch (replies.csi(params, final) orelse return self.lostPress()) {
            .attributes => {
                if (self.palette) |reports| reports.fence();
                return sink.key(.attributes);
            },
            .kitty => return sink.key(.kitty),
            .dark, .light => |scheme| return if (self.palette) |reports| reports.appearance(if (scheme == .dark) .dark else .light),
        };
        if (final == '~' and std.mem.eql(u8, params, "200")) {
            self.beginPaste(if (self.suspended_len != null and self.suspended_cancelled) .reject else .insert);
            return;
        }
        if (final == 'u') return kitty(self, params, sink);
        if (final == 'Z' and (params.len == 0 or std.mem.eql(u8, params, "1;2"))) {
            return modified(self, 9, null, null, 2, false, sink);
        }
        var groups = std.mem.splitScalar(u8, params, ';');
        const first = groups.next().?;
        const code: u21 = if (final == '~') blk: {
            if (std.mem.cutPrefix(u8, params, "27;")) |pair| {
                const args = std.mem.cutScalar(u8, pair, ';') orelse return;
                self.encoding = .modify_other;
                defer self.encoding = .legacy;
                return modified(self, decimal(args[1]) orelse return, null, null, decimal(args[0]) orelse return, false, sink);
            }
            if (!self.stale) self.endSearchHold();
            break :blk switch (decimal(first) orelse return) {
                1, 7 => 57356,
                3 => 57349,
                4, 8 => 57357,
                5 => 57354,
                6 => 57355,
                17 => 57369,
                else => return self.lostPress(),
            };
        } else blk: {
            if (first.len != 0 and !std.mem.eql(u8, first, "1")) return self.lostPress();
            // Include keypad center and unbound function keys, but not focus reports (I/O).
            if (!self.stale and std.mem.findScalar(u8, "EPQRSZ", final) != null) self.endSearchHold();
            break :blk navigation(final) orelse return self.lostPress();
        };
        const attrs = groups.next() orelse "1";
        if (groups.next() != null) return;
        return kittyEvent(self, code, null, null, attrs, sink);
    }
};

fn navigation(final: u8) ?u21 {
    return switch (final) {
        'A' => 57352,
        'B' => 57353,
        'C' => 57351,
        'D' => 57350,
        'H' => 57356,
        'F' => 57357,
        else => null,
    };
}

fn control(b: u8) ?Key {
    return switch (b) {
        1 => .home,
        3 => .interrupt,
        4 => .eof,
        5 => .end,
        6 => .queue_follow,
        8, 127 => .backspace,
        9 => .tab,
        10 => .newline,
        11 => .kill,
        13 => .enter,
        14 => .history_next,
        16 => .history_previous,
        18 => .restore_queue,
        20 => .queue_steer,
        21 => .clear,
        25 => .confirm,
        26 => .pause,
        27 => .escape,
        31 => .undo,
        else => null,
    };
}
fn decimal(s: Bytes) ?u21 {
    if (s.len == 0) return null;
    for (s) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(u21, s, 10) catch null;
}
fn kitty(parser: *Parser, params: Bytes, sink: anytype) !void {
    var groups = std.mem.splitScalar(u8, params, ';');
    var codes = std.mem.splitScalar(u8, groups.next().?, ':');
    const cp = decimal(codes.next().?) orelse return;
    const shifted = decimal(codes.next() orelse "");
    const base = decimal(codes.next() orelse "");
    return kittyEvent(parser, cp, shifted, base, groups.next() orelse "1", sink);
}
fn physical(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}
fn kittyEvent(parser: *Parser, cp: u21, shifted: ?u21, base: ?u21, attributes: Bytes, sink: anytype) !void {
    var mods = std.mem.splitScalar(u8, attributes, ':');
    const encoded = decimal(mods.next().?) orelse return;
    const event = decimal(mods.next() orelse "1") orelse return;
    if (cp == 9 and encoded != 0 and (encoded - 1) & ~@as(u21, 192) == 1) {
        if (event != 1) return;
        return modified(parser, cp, shifted, base, encoded, false, sink);
    }
    if ((event == 2 or event == 3) and parser.osc_press == cp and parser.suspended_len != null) {
        parser.resumeOsc();
        if (event == 3) parser.osc_press = null;
    } else if (event != 1) try parser.replayLiteral(sink);
    switch (event) {
        1 => if (!parser.stale) {
            parser.pressed = cp;
        },
        2 => if (parser.pressed != cp) return,
        3 => {
            if (parser.pressed == cp) parser.pressed = null;
            if (parser.returned_by) |last| {
                if (last.code == physical(cp)) parser.returned_by = null;
            }
            return;
        },
        else => return,
    }
    parser.encoding = if (std.mem.findScalar(u8, attributes, ':') != null) .event else .csi;
    defer parser.encoding = .legacy;
    try modified(parser, cp, shifted, base, encoded, event == 2, sink);
}
fn keyEvent(action: ?Key, repeated: bool, sink: anytype) !void {
    const key = action orelse return;
    // A held key can outlive the view, menu or confirmation that received its press.
    if (repeated) switch (key) {
        .enter, .confirm, .queue_steer, .queue_follow, .restore_queue, .tab, .backtab, .escape, .transcript, .search, .interrupt, .eof, .pause => return,
        else => {},
    };
    try sink.key(key);
}
fn modified(parser: *Parser, cp: u21, shifted: ?u21, base: ?u21, encoded: u21, repeated: bool, sink: anytype) !void {
    if (encoded == 0) return;
    const flags = (encoded - 1) & ~@as(u21, 192);
    if (cp == 9 and flags == 1) {
        try parser.replayLiteral(sink);
        if (parser.in_view or parser.handoff != .none or parser.stale) return;
        return keyEvent(.backtab, repeated, sink);
    }
    parser.key_code = physical(cp);
    defer parser.key_code = null;
    // Even an unbound chord can end a run of identical closing characters.
    if (parser.returned_by) |last| {
        if (last.key == .text and last.code != parser.key_code) parser.returned_by = null;
    }
    const ch = if (cp > 127) base orelse cp else cp;
    if (flags != 4 or (physical(ch) != 'c' and ch != 3)) try parser.replayLiteral(sink);
    if (parser.in_view and !parser.stale) {
        if (flags == 5 and physical(ch) == 'f') return keyEvent(.search, repeated, sink);
        parser.endSearchHold();
        if ((flags == 4 or flags == 5) and physical(ch) == 'g') return sink.key(if (flags == 4) .search_next else .search_previous);
    }
    // A released modifier can change a repeat into ordinary text or Enter, even if
    // the original chord has no binding. Classify before filtering by modifiers.
    if (parser.encoding != .event and (flags != 0 or cp == 10 or cp == 13 or cp == 57414)) parser.lostPress();
    const function: ?Key = switch (cp) {
        57349 => .delete,
        57350 => .left,
        57351 => .right,
        57352 => .up,
        57353 => .down,
        57354 => .page_up,
        57355 => .page_down,
        57356 => .home,
        57357 => .end,
        57369 => .transcript,
        else => null,
    };
    if (function) |key| {
        if (flags == 0) return keyEvent(key, repeated, sink);
        if (parser.in_view or parser.handoff != .none or parser.stale) parser.discardKey(key);
        return;
    }
    if (flags & 4 != 0) {
        if (ch > 127) return;
        const code: u8 = @intCast(ch);
        const action = if (std.ascii.isAlphabetic(code)) control(std.ascii.toLower(code) - 'a' + 1) else if (code == '_' or code == '-') Key.undo else if (code < 32) control(code) else null;
        if (flags == 4) {
            if (action != null and action.? == .interrupt and parser.suspended_len != null) {
                // A timed-out press is ignored by the UI, but its release still interrupts the OSC.
                if (parser.encoding == .event) parser.osc_press = cp;
                parser.resumeOsc();
                if (parser.suspended_cancelled) return;
            }
            return keyEvent(action, repeated, sink);
        }
        // Dropping Shift/Option can change both the binding and its wire encoding.
        if (parser.encoding != .event and (parser.in_view or parser.handoff != .none or parser.stale)) {
            if (action) |key| if (key != .enter) {
                parser.returned_by = .{ .key = std.meta.activeTag(key), .encoding = null, .code = parser.key_code };
            };
        }
        return;
    }
    if ((cp == 13 or cp == 57414) and flags <= 3) return keyEvent(if (flags != 0) .newline else .enter, repeated, sink);
    if (flags > 1) return;
    if (cp < 32 or cp == 127) return keyEvent(control(@intCast(cp)), repeated, sink);
    if (cp >= 57344 and cp <= 63743) return;
    const printable = if (flags == 1) shifted orelse cp else cp;
    if (printable < 32 or printable == 127) return;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(printable, &buf) catch return;
    try sink.key(.{ .text = buf[0..n] });
}

test {
    _ = replies;
    _ = @import("input_test.zig");
}
