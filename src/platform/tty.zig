//! One foreground owner. Recoverable errors, signals, suspension and normal exit
//! all leave through the same idempotent termios restore.
// Pi tui/src/terminal.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("../platform.zig");
const kitty_graphics = @import("kitty.zig");
const colors = @import("colors.zig");
const Bytes = []const u8;
extern "c" fn atexit(handler: *const fn () callconv(.c) void) c_int;
var active: ?*Terminal = null;
var registered = false;
fn onExit() callconv(.c) void {
    if (active) |term| term.stop() catch {};
}

const signals = [_]c.SIG{ .INT, .TSTP, .WINCH };
pub var interrupted: std.atomic.Value(bool) = .init(false);
pub var pause_requested: std.atomic.Value(bool) = .init(false);
pub var resized: std.atomic.Value(bool) = .init(false);
fn flag(sig: c.SIG) callconv(.c) void {
    switch (sig) {
        .INT => interrupted.store(true, .release),
        .TSTP => pause_requested.store(true, .release),
        .WINCH => resized.store(true, .release),
        else => {},
    }
}

fn sameDevice(a: c_int, b: c_int) bool {
    var left: c.Stat = undefined;
    var right: c.Stat = undefined;
    return c.fstat(a, &left) == 0 and c.fstat(b, &right) == 0 and c.S.ISCHR(left.mode) and c.S.ISCHR(right.mode) and left.rdev == right.rdev;
}
fn foreground(fd: c_int) bool {
    const group = sys.tcgetpgrp(fd);
    return group == sys.getpgrp() or (group < 0 and c.errno(-1) == .NOTTY and c.isatty(fd) != 0);
}
fn apply(fd: c_int, attr: *const sys.struct_termios) !void {
    while (sys.tcsetattr(fd, sys.TCSANOW, attr) != 0) if (c.errno(-1) != .INTR) return error.TerminalModeFailed;
}

fn independent(fd: c_int) !c_int {
    var name: [std.posix.PATH_MAX]u8 = undefined;
    if (sys.ttyname_r(fd, &name, name.len) != 0) return error.MissingTerminal;
    // Keep O_NONBLOCK off the shell's own file descriptions.
    const output = try std.posix.openatZ(c.AT.FDCWD, @ptrCast(&name), .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true, .NOFOLLOW = true, .NOCTTY = true }, 0);
    errdefer _ = c.close(output);
    if (!sameDevice(fd, output)) return error.TerminalMismatch;
    return output;
}

pub fn diagnostic(text: Bytes) void {
    if (c.isatty(2) == 0 or !sameDevice(1, 2)) return @import("listing.zig").finalError(text);
    const fd = independent(2) catch return;
    defer _ = c.close(fd);
    const tty: Terminal = .{ .fd = fd, .ansi = false, .color = false };
    tty.output(text, 100, .total) catch {};
}

pub fn supportsControls() bool {
    const term = if (c.getenv("TERM")) |s| std.mem.span(s) else "";
    return term.len != 0 and !std.mem.eql(u8, term, "dumb");
}

pub fn canAsk() bool {
    return supportsControls() and sys.tcgetpgrp(0) == sys.getpgrp();
}

pub fn connected(fd: c_int) bool {
    return promptReady(fd, false);
}

pub fn promptReady(fd: c_int, require_idle: bool) bool {
    if (!os.terminal_owned.load(.seq_cst) or os.signalStatus() != 0 or interrupted.load(.acquire) or pause_requested.load(.acquire)) return false;
    var poll = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&poll, 1, 0) < 0 or poll[0].revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL) != 0) return false;
    return (!require_idle or poll[0].revents & c.POLL.IN == 0) and sys.tcgetpgrp(fd) == sys.getpgrp();
}

test "a failed final termios restore cannot leave the terminal owner stuck" {
    const t = std.testing;
    var lost = Terminal{ .fd = -1, .ansi = false, .color = false, .raw = true };
    for (signals, &lost.handlers) |sig, *prior| std.posix.sigaction(sig, null, prior);
    active = &lost;
    os.terminal_owned.store(true, .seq_cst);
    defer os.terminal_owned.store(false, .seq_cst);
    try t.expectError(error.TerminalModeFailed, lost.closeHidden());
    try t.expect(active == null and !os.terminal_owned.load(.seq_cst));
}

test "a failed notification disable stays armed for final display cleanup" {
    var term: Terminal = .{ .fd = -1, .ansi = true, .color = true, .negotiated = true };
    term.palette = .{ .live = true, .automatic = true };
    try std.testing.expectError(error.TerminalLost, term.watchColors(false));
    const pipe = try os.signalPipe();
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    term.fd = pipe[1];
    term.resetDisplay();
    var buf: [192]u8 = undefined;
    const n = c.read(pipe[0], &buf, buf.len);
    try std.testing.expect(n > 0 and std.mem.find(u8, buf[0..@intCast(n)], colors.disable) != null);
}

pub fn replaced(ch: u21) bool {
    return switch (ch) {
        0...8, 11...31, 0x7f...0x9f, 0x2028...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

pub const Size = struct { columns: usize = 80, rows: usize = 24 };
// Kitty keyboard stacks are per screen. Pop before switching back to the main screen.
const exit_view = "\x1b[?2026l\x1b[0m\x1b[?7h\x1b[<u\x1b[?2004l\x1b[?1049l";

pub const Terminal = struct {
    fd: c_int,
    ansi: bool,
    color: bool,
    palette: colors.Reports = .{},
    accent: colors.Accent = .{ .ansi = 5 },
    saved: sys.struct_termios = undefined,
    handlers: [signals.len]c.Sigaction = undefined,
    raw: bool = false,
    negotiated: bool = false,
    cursor_hidden: bool = false,
    alternate: bool = false,
    graphics: kitty_graphics.Layer = .{},
    keyboard: bool = false,
    modify_keys: bool = false,
    status_supported: bool = false,
    status_pending: bool = false,
    pending_attributes: bool = false,

    pub fn open() !Terminal {
        if (!sameDevice(0, 1)) return error.TerminalMismatch;
        const fd = try independent(1);
        errdefer _ = c.close(fd);
        if (!sameDevice(0, fd) or !foreground(fd)) return error.BackgroundTerminal;
        const ansi = supportsControls();
        var tty: Terminal = .{ .fd = fd, .ansi = ansi, .color = ansi and c.getenv("NO_COLOR") == null };
        const action: c.Sigaction = .{ .handler = .{ .handler = flag }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for (signals, &tty.handlers) |sig, *prior| std.posix.sigaction(sig, &action, prior);
        return tty;
    }
    pub fn close(self: *Terminal) void {
        self.stop() catch {};
        if (active == self) {
            self.resetDisplay();
            // After a permanent restore failure the closing descriptor can no longer own input.
            self.raw = false;
            active = null;
            os.terminal_owned.store(false, .seq_cst);
        }
        for (signals, &self.handlers) |sig, *prior| std.posix.sigaction(sig, prior, null);
        _ = c.close(self.fd);
    }
    pub fn start(self: *Terminal) !void {
        return self.acquire(false);
    }
    /// No terminal queries, queued typeahead, history or echo during a login prompt.
    pub fn startHidden(self: *Terminal) !void {
        if (sys.tcgetpgrp(self.fd) != sys.getpgrp() or self.raw) return error.BackgroundTerminal;
        self.ansi = false;
        try self.acquire(true);
    }
    pub fn closeHidden(self: *Terminal) !void {
        if (self.raw) self.output("\r\n", 50, .total) catch {};
        const restored = self.stop();
        self.close();
        // Uninstall the prompt's handlers before consuming any final signals.
        const stop_requested = interrupted.swap(false, .acq_rel);
        const suspend_requested = pause_requested.swap(false, .acq_rel);
        try restored;
        if (stop_requested or suspend_requested) return error.Aborted;
    }
    fn acquire(self: *Terminal, resuming: bool) !void {
        if (self.raw) return;
        if (active != null) return error.TerminalBusy;
        if (!registered) {
            if (atexit(onExit) != 0) return error.TerminalModeFailed;
            registered = true;
        }
        if (!foreground(self.fd)) return error.BackgroundTerminal;
        if (sys.tcgetattr(self.fd, &self.saved) != 0) return error.TerminalModeFailed;
        var attr = self.saved;
        sys.cfmakeraw(&attr);
        os.terminal_owned.store(true, .seq_cst);
        errdefer os.terminal_owned.store(false, .seq_cst);
        try apply(self.fd, &attr);
        self.raw = true;
        active = self;
        errdefer self.stop() catch {};
        // On fg, drop bytes queued while the shell owned input. TCSAFLUSH would
        // also wait for blocked output; use TCSANOW + input-only flush instead.
        if (resuming) while (sys.tcflush(self.fd, sys.TCIFLUSH) != 0) {
            if (c.errno(-1) != .INTR) return error.TerminalModeFailed;
        };
        if (self.ansi) {
            self.negotiated = true;
            self.keyboard = false;
            self.modify_keys = false;
            self.pending_attributes = true;
            try self.cursor(false);
            const override = if (c.getenv("RHO_PROGRAM_STATUS")) |raw| std.mem.span(raw) else "";
            self.status_supported = std.mem.eql(u8, override, "1");
            self.status_pending = !self.status_supported and !std.mem.eql(u8, override, "0");
            try self.write(if (!self.status_pending) "\x1b[?2004h\x1b[>7u\x1b[?u" else "\x1b[?2004h\x1b[>7u\x1b[?u\x1b]7501;?\x1b\\");
            if (self.color) {
                self.palette.start();
                if (self.palette.automatic) try self.write(colors.enable);
                if (self.palette.request(os.nowMs(.MONOTONIC))) try self.write(colors.query);
            } else try self.write("\x1b[c");
        }
    }
    pub fn watchColors(self: *Terminal, automatic: bool) !void {
        if (self.palette.automatic == automatic) return;
        // Keep cleanup armed from the first enable byte through the final disable byte.
        if (self.palette.live and !automatic) try self.write(colors.disable);
        self.palette.automatic = automatic;
        if (self.palette.live and automatic) {
            self.palette.refresh = true;
            try self.write(colors.enable);
        }
    }
    pub fn updateColors(self: *Terminal) !bool {
        if (!self.palette.live) return false;
        if (!self.palette.refresh and !self.palette.changed) {
            const batch = &(self.palette.pending orelse return false);
            if (batch.seen == batch.applied) return false;
        }
        const now = os.nowMs(.MONOTONIC);
        if (self.palette.request(now)) try self.write(colors.query);
        return self.palette.updated(now);
    }
    pub fn highlight(self: *const Terminal) !void {
        var buf: [24]u8 = undefined;
        if (self.color) try self.write(self.accent.bold(&buf));
    }
    pub fn stop(self: *Terminal) !void {
        if (!self.raw) return;
        // Restore kernel state before a potentially blocked write. All display cleanup
        // shares one short deadline, well inside the repeated-termination watchdog.
        try apply(self.fd, &self.saved);
        self.raw = false;
        active = null;
        self.resetDisplay();
        // Darwin sets PENDIN on raw -> canonical. Do not give queued replies to the shell.
        if (foreground(self.fd)) _ = sys.tcflush(self.fd, sys.TCIFLUSH);
        os.terminal_owned.store(false, .seq_cst);
    }
    fn resetDisplay(self: *Terminal) void {
        if (self.negotiated) {
            self.negotiated = false;
            var cleanup: kitty_graphics.Cleanup = undefined;
            var buf: [192 + @sizeOf(kitty_graphics.Cleanup)]u8 = undefined;
            const bytes = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}{s}\x1b[<u\x1b[?2004l\x1b[0m", .{
                if (self.alternate) self.graphics.deletions(&cleanup, null) else "",
                if (self.alternate) @as(Bytes, exit_view ++ "\r\n") else "",
                if (self.palette.live and self.palette.automatic) @as(Bytes, colors.disable) else "",
                if (self.status_supported) @as(Bytes, "\x1b]7501;state=clear:app=rho\x1b\\") else "",
                if (self.cursor_hidden) @as(Bytes, "\x1b[?25h") else "",
                if (self.modify_keys) @as(Bytes, "\x1b[>4;0m") else "",
            }) catch unreachable;
            self.output(bytes, 100, .total) catch {};
            self.graphics = .{};
            self.palette.stop();
            self.alternate = false;
            self.status_supported = false;
            self.status_pending = false;
            self.cursor_hidden = false;
            self.pending_attributes = false;
        }
    }
    pub fn enterView(self: *Terminal) !void {
        if (!self.raw or !self.ansi or self.alternate) return error.TerminalModeFailed;
        try self.cursor(false);
        self.alternate = true;
        // A terminal's ambiguous or joined glyph widths need not agree with wcwidth_l.
        try self.write("\x1b[?1049h\x1b[?7l\x1b[?25l\x1b[?2004h\x1b[>7u");
    }
    pub fn leaveView(self: *Terminal) !void {
        if (!self.alternate) return;
        try self.graphics.erase(self, null);
        try self.write(exit_view ++ "\x1b[?2004h");
        self.alternate = false;
    }
    pub fn pause(self: *Terminal) !void {
        try self.stop();
        if (os.signalStatus() != 0) return;
        if (c.kill(sys.getpid(), .STOP) != 0) return error.SuspendFailed;
        const start_ms = os.nowMs(.MONOTONIC);
        while (!foreground(self.fd)) {
            if (os.signalStatus() != 0 or os.nowMs(.MONOTONIC) - start_ms >= 2000) return error.BackgroundTerminal;
            var none: [0]c.pollfd = .{};
            _ = c.poll(&none, 0, 20);
        }
        if (os.signalStatus() == 0) try self.acquire(true);
    }
    pub fn cursor(self: *Terminal, show: bool) !void {
        if (!self.ansi or self.cursor_hidden != show) return;
        try self.write(if (show) "\x1b[?25h" else "\x1b[?25l");
        self.cursor_hidden = !show;
    }
    pub fn size(self: *const Terminal) Size {
        var w: sys.struct_winsize = undefined;
        if (sys.ioctl(self.fd, sys.TIOCGWINSZ, &w) != 0) return .{};
        return .{ .columns = if (w.ws_col == 0) 80 else @min(4096, w.ws_col), .rows = if (w.ws_row == 0) 24 else @min(256, w.ws_row) };
    }
    pub fn columns(self: *const Terminal) usize {
        return self.size().columns;
    }
    pub fn negotiate(self: *Terminal, kitty: bool) !void {
        if (!self.ansi) return;
        if (kitty) {
            self.keyboard = true;
            if (self.modify_keys) {
                try self.write("\x1b[>4;0m");
                self.modify_keys = false;
            }
        } else if (self.pending_attributes) {
            self.pending_attributes = false;
            if (!self.keyboard) {
                self.modify_keys = true;
                try self.write("\x1b[>4;2m");
            }
        }
    }
    pub fn write(self: *const Terminal, bytes: Bytes) !void {
        return self.output(bytes, 1000, .total);
    }
    pub fn writePreview(self: *const Terminal, bytes: Bytes) !void {
        return self.output(bytes, 1000, .preview);
    }
    fn output(self: *const Terminal, bytes: Bytes, budget: i64, policy: enum { total, preview }) !void {
        var rest = bytes;
        var deadline: ?i64 = null;
        while (rest.len > 0) {
            const n = c.write(self.fd, rest.ptr, rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                if (policy == .preview) deadline = null;
                continue;
            }
            if (n == 0) return error.TerminalLost;
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    if (self.raw and os.signalStatus() != 0) return error.Aborted;
                    if (deadline == null) deadline = os.nowMs(.MONOTONIC) + budget;
                    if (os.nowMs(.MONOTONIC) >= deadline.?) return if (policy == .preview) error.PreviewInterrupted else error.TerminalStalled;
                    // Only large optional graphics use an idle deadline. Yield to input
                    // without reading it; restoration and diagnostics retain a total bound.
                    const events: i16 = if (policy == .preview) c.POLL.OUT | c.POLL.IN else c.POLL.OUT;
                    var fds = [_]c.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
                    const ready = c.poll(&fds, 1, 50);
                    if (ready < 0 and c.errno(ready) != .INTR) return error.TerminalLost;
                    if (policy == .preview and (fds[0].revents & c.POLL.IN != 0 or interrupted.load(.acquire) or pause_requested.load(.acquire))) return error.PreviewInterrupted;
                },
                else => return error.TerminalLost,
            }
        }
    }
    /// Untrusted text never enters the terminal control path. Keep actual model
    /// newlines only outside the editor; CR and bidi overrides cannot repaint a label.
    pub fn display(self: *const Terminal, bytes: Bytes, multiline: bool) !void {
        return self.render(bytes, multiline, false);
    }
    pub fn draft(self: *const Terminal, bytes: Bytes, multiline: bool) !void {
        return self.render(bytes, multiline, true);
    }
    fn render(self: *const Terminal, bytes: Bytes, multiline: bool, is_draft: bool) !void {
        const view = try std.unicode.Utf8View.init(bytes);
        var it = view.iterator();
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        while (it.i < bytes.len) {
            const start_byte = it.i;
            const ch = it.nextCodepoint().?;
            if (is_draft and ch == '\r' and it.i < bytes.len and bytes[it.i] == '\n') continue;
            const text: Bytes = switch (ch) {
                '\n' => if (multiline) "\r\n" else "↵",
                '\t' => " ",
                else => if (replaced(ch)) "?" else bytes[start_byte..it.i],
            };
            if (len + text.len > buf.len) {
                try self.write(buf[0..len]);
                len = 0;
            }
            @memcpy(buf[len..][0..text.len], text);
            len += text.len;
        }
        try self.write(buf[0..len]);
    }
};
