//! Incremental terminal input, independent of the read size and clock source.
// Pi tui/src/{stdin-buffer,keys}.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const limits = @import("../limits.zig");
const Bytes = []const u8;
pub const Key = union(enum) {
    text: Bytes,
    paste: Bytes,
    bad_paste,
    ambiguous_edit: u8,
    review_restored,
    confirm,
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
    undo,
    kitty,
    attributes,
    status,
};
const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
const status_prefix = "7501;?";
const State = enum { normal, esc, csi, possible_key, ss3, control, control_esc, pasting };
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
    paste: std.ArrayList(u8) = .empty,
    matched: usize = 0,
    paste_mode: PasteMode = .insert,
    prefix: usize = 0,
    cut: usize = 0,
    ambiguous_return: bool = false,
    deferred_cancel: bool = false,
    utf: [4]u8 = undefined,
    used: usize = 0,
    need: usize = 0,
    last: i64 = 0,
    stale: bool = false,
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
        self.pressed = null;
        self.stale = false;
        self.state = .normal;
        self.used = 0;
        self.prefix = 0;
        self.ambiguous_return = false;
        self.deferred_cancel = false;
        self.paste.clearRetainingCapacity();
    }
    pub fn interrupt(self: *Parser) void {
        if (self.state == .pasting) {
            if (self.paste_mode == .insert) self.paste_mode = .reject;
            return;
        }
        // The terminal can still be finishing a color reply after SIGINT cleared the editor.
        if (self.palette != null and ((self.state == .control and self.osc) or self.state == .control_esc or
            (self.state == .csi and self.len != 0 and self.sequence[0] == '?')))
        {
            self.pressed = null;
            self.stale = true;
            return;
        }
        const prefix = switch (self.state) {
            .esc => 1,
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
    fn begin(self: *Parser, state: State) void {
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
    /// The owner invokes expiry during poll. No asynchronous timer survives a handoff.
    pub fn expire(self: *Parser, now: i64, sink: anytype) !void {
        try self.expireBefore(now, sink, null);
    }
    fn expireBefore(self: *Parser, now: i64, sink: anytype, next: ?u8) !void {
        const gap = now - self.last;
        if (gap < 35) return;
        // Only a possible asynchronous reply earns extra time, not unrelated typing.
        if (self.state == .esc and gap < 150) if (self.palette) |p| {
            if ((p.automatic or p.pending != null) and (next == null or next == '[')) return;
            if (p.pending != null and next == ']') return;
        };
        // Only an ESC received after handoff can still be in control_esc here.
        if (self.stale and self.state == .control_esc) {
            self.stale = false;
            self.begin(.esc);
        }
        if (!self.stale and self.state == .esc) {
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
    }
    // The next read can finish an old key (ESC + CR, CSI-u, even a paste).
    // Resetting here could turn its suffix into a fresh submit.
    pub fn discardPartial(self: *Parser) void {
        self.stale_view = self.handoff == .view;
        self.pressed = null; // No held key belongs to the newly focused draft.
        // In an unfinished OSC, an ESC already seen belongs to the old stream.
        // Its ST or key suffix must be discarded. An ESC read later starts a new key.
        if (self.state == .control_esc) self.begin(.esc);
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
        if (self.state == .pasting) self.paste_mode = .ignore;
    }
    const Ignore = struct {
        parser: *Parser,
        pub fn key(self: @This(), k: Key) !void {
            self.parser.discardKey(k);
        }
    };

    pub fn feed(self: *Parser, input: Bytes, now: i64, sink: anytype) !void {
        if (self.palette != null and self.state == .esc and input.len != 0) try self.expireBefore(now, sink, input[0]);
        var start: usize = 0;
        while (self.stale and start < input.len) : (start += 1) {
            const byte = input[start];
            // Editing controls can clear the draft even while an old OSC is
            // incomplete. Its text, CR and LF remain quarantined until ST/BEL or a new key.
            if (self.state == .control) if (control(byte)) |key| switch (key) {
                .enter, .confirm, .newline, .escape, .pause => {}, // payload, introducer or SUB
                else => try sink.key(key),
            };
            // A new ESC or editing control delimits a fresh key, not a suffix
            // of the old key. Never break an unfinished bracketed paste here.
            if (self.state == .control_esc) {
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
            try self.parse(input[start..][0..1], now, Ignore{ .parser = self });
            self.trackStale();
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
                    '[' => self.begin(.csi),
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
        const start = self.sequence[0];
        if (start == ']') {
            // Wait for ST only after a solicited prefix. A literal "]0,1[" is ordinary text.
            for ([_]Bytes{ status_prefix, "10;", "11;", "4;" }, 0..) |prefix, i| {
                if (i != 0 and (self.palette == null or self.palette.?.pending == null)) break;
                if (!std.mem.startsWith(u8, prefix, self.sequence[1..self.len]) or byte != prefix[self.len - 1]) continue;
                self.add(byte);
                if (self.len == 1 + prefix.len) {
                    self.osc = i != 0;
                    self.begin(.control);
                    if (self.osc) for (prefix) |b| self.add(b);
                }
                return true;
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
            if (navigation(byte) != null or (params.len != 0 and (byte == 'u' or byte == '~' or (params[0] == '?' and (byte == 'c' or byte == 'n'))))) {
                if (byte == '~' and std.mem.eql(u8, params, "200")) {
                    self.beginPaste(.ignore);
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
        self.state = .normal;
        if (self.deferred_cancel) {
            self.deferred_cancel = false;
            if (self.unknownBase() or (self.returned_by != null and self.returned_by.?.code == physical(start))) {
                self.check_submission = true;
            } else try sink.key(.escape);
        } else try sink.key(.{ .ambiguous_edit = start });
        try sink.key(.{ .text = self.sequence[0..self.len] });
        // A literal [, ] or O can itself be the beginning of another held Option repeat.
        if (self.len == 1 and byte == 0x1b) self.optionKey(start, null);
        return false;
    }
    fn endControl(self: *Parser, sink: anytype) !void {
        self.state = .normal;
        if (!self.osc) return;
        const body = self.sequence[0..self.len];
        if (std.mem.startsWith(u8, body, status_prefix)) return sink.key(.status);
        if (!self.full) if (self.palette) |reports| reports.osc(body);
    }
    fn dispatch(self: *Parser, params: Bytes, final: u8, sink: anytype) !void {
        if (final == 'c' and std.mem.startsWith(u8, params, "?")) {
            for (params[1..]) |b| if (!std.ascii.isDigit(b) and b != ';') return;
            if (self.palette) |reports| reports.fence();
            return sink.key(.attributes);
        }
        if (final == 'n' and std.mem.startsWith(u8, params, "?997;")) {
            const reports = self.palette orelse return;
            if (std.mem.eql(u8, params, "?997;1")) reports.appearance(.dark);
            if (std.mem.eql(u8, params, "?997;2")) reports.appearance(.light);
            return;
        }
        if (final == 'u' and std.mem.startsWith(u8, params, "?")) return sink.key(.kitty);
        if (final == '~' and std.mem.eql(u8, params, "200")) {
            self.beginPaste(.insert);
            return;
        }
        if (final == 'u') return kitty(self, params, sink);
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
        8, 127 => .backspace,
        9 => .tab,
        10 => .newline,
        11 => .kill,
        13 => .enter,
        14 => .history_next,
        16 => .history_previous,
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
        .enter, .confirm, .tab, .escape, .transcript, .search, .interrupt, .eof, .pause => return,
        else => {},
    };
    try sink.key(key);
}
fn modified(parser: *Parser, cp: u21, shifted: ?u21, base: ?u21, encoded: u21, repeated: bool, sink: anytype) !void {
    if (encoded == 0) return;
    parser.key_code = physical(cp);
    defer parser.key_code = null;
    // Even an unbound chord can end a run of identical closing characters.
    if (parser.returned_by) |last| {
        if (last.key == .text and last.code != parser.key_code) parser.returned_by = null;
    }
    const flags = (encoded - 1) & ~@as(u21, 192);
    const ch = if (cp > 127) base orelse cp else cp;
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
        if (flags == 4) return keyEvent(action, repeated, sink);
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

const Probe = struct {
    index: usize = 0,
    wanted: []const Key,
    pub fn key(self: *Probe, v: Key) !void {
        try std.testing.expect(self.index < self.wanted.len);
        try std.testing.expectEqualDeep(self.wanted[self.index], v);
        self.index += 1;
    }
};

test "an expired repeat of an Option chord cannot cancel or exit the restored editor" {
    var p: Parser = .{ .gpa = std.testing.allocator, .in_view = true };
    defer p.deinit();
    var sink: Probe = .{ .wanted = &.{ .review_restored, .review_restored, .review_restored } };
    try p.feed("\x1b\x04", 0, &sink);
    p.in_view = false;
    p.discardPartial();
    for ([_]i64{ 100, 200, 300 }, [_]Bytes{ "\x04", "d", "D" }) |at, tail| {
        try p.feed("\x1b", at, &sink);
        try p.expire(at + 50, &sink);
        try p.feed(tail, at + 60, &sink);
        try std.testing.expect(p.held(.eof));
    }
    try std.testing.expectEqual(sink.wanted.len, sink.index);
}

test "an unmatched suffix delivers a deferred editor Escape before fresh text" {
    for ([_]Bytes{ "n", "[g", "OK", "]0" }) |text| {
        var p: Parser = .{ .gpa = std.testing.allocator, .encoding = .csi };
        defer p.deinit();
        p.discardKey(.eof);
        p.encoding = .legacy;
        var sink: Probe = .{ .wanted = if (text.len == 1) &.{ .escape, .{ .text = text } } else &.{ .escape, .{ .text = text[0..1] }, .{ .text = text[1..] } } };
        try p.feed("\x1b", 10, &sink);
        try p.expire(60, &sink);
        try p.feed(text, 70, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "Kitty repeats still edit and scroll but cannot confirm or switch focus" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var sink: Probe = .{ .wanted = &.{ .enter, .{ .text = "x" }, .{ .text = "x" }, .page_up, .page_up, .enter } };
    try p.feed("\x1b[13;1:1u\x1b[13;1:2u\x1b[13;1:3u\x1b[57414;1:2u\x1b[109;5:2u\x1b[9;1:2u\x1b[57369;1:2u\x1b[27;1:2u", 0, &sink);
    try p.feed("x\x1b[120;1:2u\x1b[120;1:3u\x1b[120;1:2u\x1b[5~\x1b[57354;1:2u\x1b[13;1:1u", 1, &sink);
    try std.testing.expectEqual(sink.wanted.len, sink.index);
}

test "split viewport keys stay distinct from releases and from bracketed paste text" {
    const bytes = "\x1b[17~\x1b[5~\x1b[6~\x1b[57369u\x1b[57369;1:3u\x1b[200~\x1b[17~\x1b[201~";
    for (0..bytes.len + 1) |cut| {
        var p = Parser{ .gpa = std.testing.allocator };
        defer p.deinit();
        var sink = Probe{ .wanted = &.{ .transcript, .page_up, .page_down, .transcript, .{ .paste = "\x1b[17~" } } };
        try p.feed(bytes[0..cut], 0, &sink);
        try p.feed(bytes[cut..], 1, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "CSI, OSC, aborted replies, UTF-8, bracketed paste and Kitty alternate layout survive any cut" {
    const raw = "\x1b]7501;?\x1b\\\x1b[?7u\x1b[?1;2c\x1b]11;blah\x18A\x1bPxyz\x1a月\x1b[200~x\r\ny🍎\x1b[201~\x1b[1089::99;5u\x1b[99;5:3u\x1b[13;2u\x1b[D\r";
    const keys = [_]Key{ .status, .kitty, .attributes, .{ .text = "A" }, .{ .text = "月" }, .{ .paste = "x\r\ny🍎" }, .interrupt, .newline, .left, .enter };
    for (0..raw.len + 2) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &keys };
        if (cut <= raw.len) {
            try p.feed(raw[0..cut], 0, &q);
            try p.feed(raw[cut..], 1, &q);
        } else for (raw, 0..) |_, i| try p.feed(raw[i .. i + 1], @intCast(i), &q);
        try p.expire(500, &q);
        try std.testing.expectEqual(keys.len, q.index);
    }
}

test "OSC colors and scheme reports are not keys at any split, and stay literal inside paste" {
    const raw = "\x1b]10;rgb:0/0/0\x07\x1b]11;#ff8844\x1b\\\x1b[?1;2c\x1b[?997;2n";
    for (0..raw.len + 1) |cut| {
        var reports: @import("../platform/colors.zig").Reports = .{ .automatic = true };
        reports.start();
        try std.testing.expect(reports.request(0));
        var p: Parser = .{ .gpa = std.testing.allocator, .palette = &reports };
        defer p.deinit();
        var sink: Probe = .{ .wanted = &.{ .{ .paste = raw }, .attributes, .{ .text = "x" } } };
        try p.feed(paste_start ++ raw ++ paste_end, 10, &sink);
        try std.testing.expect(reports.current.scheme == null and reports.pending.?.seen == 0);
        try p.feed(raw[0..cut], 12, &sink);
        try p.feed(raw[cut..], 20, &sink);
        try p.feed("x", 21, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
        try std.testing.expectEqual([3]u8{ 255, 136, 68 }, reports.current.bg.?);
        try std.testing.expect(reports.current.scheme == .light and reports.refresh);
    }
}

test "a dismissed escape quarantines split keys and late replies without consuming new text" {
    for ([_]Bytes{ "\r", "\n", "\x08", "\x7f", "[13u", "[13;1:1u", "[27;1;13~", "[200~old\r\x1b[201~", "[A", "[1D", "[1;2C", "OF", "O1D", "[Z", "OP", "[1;2Q", "[I", "[O", "OM", "[?7u", "[?1;2c", "]7501;?\x1b\\" }) |suffix| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var sink: Probe = .{ .wanted = &.{ .escape, .{ .text = "x" } } };
        try p.feed("\x1b", 0, &sink);
        try p.expire(50, &sink);
        p.dismissedEscape();
        p.discardPartial();
        for (suffix) |byte| try p.feed(&.{byte}, 51, &sink);
        try p.feed("x", 60, &sink);
        try std.testing.expectEqual(sink.wanted.len, sink.index);
    }
}

test "draft handoff drops only the incomplete key across every byte boundary" {
    for ([_]Bytes{ "\x1b\r", "\x1b[13u", "\x1b[27;2;13~", "月", "\x1b[200~old\r/quit\r\x1b[201~" }) |sequence| {
        for (1..sequence.len) |cut| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = &.{ .{ .text = "x" }, .enter } };
            try p.feed(sequence[0..cut], 0, &q);
            p.discardPartial();
            try p.expire(200, &q);
            try p.feed(sequence[cut..], 201, &q);
            try p.feed("x\r", 202, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "an ESC before the handoff still owns its suffix after an unterminated OSC" {
    for ([_]Bytes{ "[13u", "[27;1;13~", "\r", "\\" }) |suffix| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{.{ .text = "x" }} };
        try p.feed("\x1b]7501;?\x1b", 0, &q);
        p.discardPartial();
        try p.expire(40, &q);
        for (suffix) |byte| try p.feed(&.{byte}, 50, &q);
        try p.feed("x", 70, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "only editing controls cross an incomplete OSC, not payload, CR or LF" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .history_previous, .history_next, .clear, .undo, .home, .eof, .backspace, .kill, .interrupt, .{ .text = "x" } } };
    try p.feed("\x1b]7501;?", 0, &q);
    p.discardPartial();
    try p.feed("\x10\x0e\x15\x1f\x01\x04\x7f\x0b\x03junk\r\n\x07x", 42, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "a fresh ESC after a stale OSC admits ST only inside the key deadline" {
    for ([_]i64{ 34, 35, 36 }) |delay| {
        for ([_]bool{ false, true }) |poll| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = if (delay < 35) &.{.{ .text = "x" }} else &.{ .escape, .{ .text = "\\" }, .{ .text = "x" } } };
            try p.feed("\x1b]7501;?", 0, &q);
            p.discardPartial();
            try p.feed("\x1b", 100, &q);
            if (poll) try p.expire(100 + delay, &q);
            try p.feed("\\x", 100 + delay, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "a new clear is not the terminator of a stale key" {
    for ([_]Bytes{ "\x1b", "\x1b[117;", "\x1bO", "\xe6\x9c", "\x1b]7501;?" }) |prefix| {
        for ([_]Bytes{ "\x1b[117;5u", "\x1b[27;5;117~", "\x15" }) |clear| {
            var p: Parser = .{ .gpa = std.testing.allocator };
            defer p.deinit();
            var q: Probe = .{ .wanted = &.{ .clear, .enter } };
            try p.feed(prefix, 0, &q);
            p.discardPartial();
            for (clear) |byte| try p.feed(&.{byte}, 100, &q);
            if (std.mem.startsWith(u8, prefix, "\x1b]") and clear.len == 1) try p.feed("old payload\r\x07", 100, &q);
            try p.feed("\r", 101, &q);
            try std.testing.expectEqual(q.wanted.len, q.index);
        }
    }
}

test "modifyOtherKeys and CSI-u agree on cancellation, EOF and Alt+Enter" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .interrupt, .eof, .newline, .newline, .eof, .interrupt } };
    try p.feed("\x1b[27;5;99~\x1b[27;5;100~\x1b[27;3;13~\x1b[13;3u\x1b[100;5u\x1b[99;5u", 10, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "oversized paste discards even control characters through a fragmented terminator" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "x" } } };
    try p.feed("\x1b[200~", 0, &q);
    const part: [65536]u8 = @splat('a');
    for (0..limits.max.frame / part.len) |_| try p.feed(&part, 1, &q);
    try p.feed("x\r\n\x03\x04\x1b[20", 2, &q);
    try p.feed("1~x", 3, &q);
    try std.testing.expectEqual(q.wanted.len, q.index);
}

test "an interrupt while pasting never turns a pending suffix into commands" {
    for (1..paste_start.len) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "x" } } };
        try p.feed(paste_start[0..cut], 0, &q);
        p.interrupt();
        try p.expire(100, &q);
        try p.feed(paste_start[cut..], 101, &q);
        try p.feed("do not submit\r\n\x1b[201~x", 102, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
    for (0..paste_end.len) |cut| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var q: Probe = .{ .wanted = &.{ .bad_paste, .{ .text = "y" } } };
        try p.feed("\x1b[200~", 0, &q);
        try p.feed(paste_end[0..cut], 1, &q);
        p.interrupt();
        if (cut == 0) try p.feed("do not submit\r\n", 2, &q);
        try p.feed(paste_end[cut..], 3, &q);
        try p.feed("y", 4, &q);
        try std.testing.expectEqual(q.wanted.len, q.index);
    }
}

test "a lone escape expires once; resetting cancels the pending key and unterminated paste" {
    var p: Parser = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    var q: Probe = .{ .wanted = &.{ .escape, .{ .text = "a" } } };
    try p.feed("\x1b", 10, &q);
    try p.expire(44, &q);
    try std.testing.expectEqual(0, q.index);
    try p.expire(45, &q);
    try p.feed("\x1b[200~\na", 100, &q);
    p.reset();
    try p.feed("a\x1b", 120, &q);
    p.reset();
    try p.expire(300, &q);
    try std.testing.expectEqual(2, q.index);
}
