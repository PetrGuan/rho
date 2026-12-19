//! Protocol output for the foreground terminal only; not part of the transcript.
// Pi tui/src/{program-status,program-resume}.ts and interactive reporters.
// Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const Terminal = @import("../platform/tty.zig").Terminal;
const Session = @import("../session.zig").Session;
const cli = @import("../cli.zig");
const Bytes = []const u8;
const limit = 2048;
const Writer = std.Io.Writer;
const encoder = std.base64.standard.Encoder;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub const State = enum { idle, working, blocked, done, @"error" };

fn unsafe(ch: u21) bool {
    return ch < 32 or (ch >= 0x7f and ch < 0xa0) or (ch >= 0x2028 and ch <= 0x202e) or (ch >= 0x2066 and ch <= 0x2069);
}

fn status(buf: *[3000]u8, state: State, label: ?Bytes) !Bytes {
    var w = Writer.fixed(buf);
    try w.print("\x1b]7501;state={s}:app=rho", .{@tagName(state)});
    if (state == .blocked) try w.writeAll(":kind=permission");
    const source: Bytes = switch (state) {
        .blocked => "Confirm a tool operation",
        .working, .done => label orelse "",
        .@"error" => "Request failed",
        .idle => "",
    };
    var clean: [limit]u8 = undefined;
    var n: usize = 0;
    var it = (try std.unicode.Utf8View.init(try cli.trimPipe(source))).iterator();
    while (it.i < it.bytes.len) {
        const start = it.i;
        const ch = it.nextCodepoint().?;
        const piece: Bytes = if (unsafe(ch)) " " else it.bytes[start..it.i];
        if (piece.len > limit - n) break;
        @memcpy(clean[n..][0..piece.len], piece);
        n += piece.len;
    }
    const message = std.mem.trim(u8, clean[0..n], " ");
    if (message.len != 0) {
        var encoded: [encoder.calcSize(limit)]u8 = undefined;
        try w.writeAll(":msg=");
        try w.writeAll(encoder.encode(&encoded, message));
    }
    try w.writeAll("\x1b\\");
    return w.buffered();
}

fn append(w: *Writer, text: Bytes) !void {
    if (text.len > limit or encoder.calcSize(text.len) > limit) return error.Unreportable;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |ch| if (unsafe(ch)) return error.Unreportable;
    var buf: [limit]u8 = undefined;
    try w.writeAll(encoder.encode(&buf, text));
}

fn encode(buf: *[limit]u8, token: Bytes, argv: []const Bytes, cwd: Bytes) !Bytes {
    const prefix = "\x1b]7577;";
    var w = Writer.fixed(buf);
    try w.writeAll(prefix);
    try w.print("pid={d}:time={d}:", .{ c.getpid(), @divTrunc(os.nowMs(.REALTIME), 1000) });
    if (argv.len == 0) {
        try w.writeAll("clear=1");
    } else {
        if (argv.len > 64 or !std.fs.path.isAbsolute(argv[0]) or !std.fs.path.isAbsolute(cwd)) return error.Unreportable;
        try w.writeAll("argv=");
        for (argv, 0..) |arg, i| {
            if (i != 0) try w.writeByte(',');
            try append(&w, arg);
        }
        try w.writeAll(":cwd=");
        try append(&w, cwd);
    }
    // OSC 7577 specifies SHA-256(body + ":" + token). The token is never in the report.
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.update(w.buffered()[prefix.len..]);
    hash.update(":");
    hash.update(token);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    try w.print(":mac={s}\x1b\\", .{std.fmt.bytesToHex(digest, .lower)});
    return w.buffered();
}

pub const Reports = struct {
    s: *Session,
    term: *Terminal,
    options: *const cli.Options,
    resources_ok: bool = true,
    token: ?[]u8 = null,
    reported: ?u64 = null,
    last_leaf: ?usize = null,
    registered: bool = false,
    state: State = .idle,
    last: ?State = null,

    pub fn init(s: *Session, term: *Terminal, options: *const cli.Options) !Reports {
        var self: Reports = .{ .s = s, .term = term, .options = options, .resources_ok = options.skill_commands or options.no_skills };
        if (c.getenv("OSC7577_TOKEN")) |raw| {
            const value = std.mem.span(raw);
            if (term.ansi and value.len > 0 and value.len <= 4096 and std.unicode.utf8ValidateSlice(value)) self.token = try s.gpa.dupe(u8, value);
            if (unsetenv("OSC7577_TOKEN") != 0) {
                self.deinit();
                return error.TerminalTokenUnavailable;
            }
        }
        return self;
    }
    pub fn deinit(self: *Reports) void {
        if (self.token) |token| {
            std.crypto.secureZero(u8, token);
            self.s.gpa.free(token);
            self.token = null;
        }
    }
    pub fn set(self: *Reports, state: State) !void {
        self.state = state;
        if (!self.term.status_supported or self.last == state) return;
        var buf: [3000]u8 = undefined;
        try self.term.write(try status(&buf, state, self.s.title));
        self.last = state;
    }
    pub fn negotiated(self: *Reports) !void {
        if (!self.term.status_pending) return;
        self.term.status_pending = false;
        self.term.status_supported = true;
        try self.set(self.state);
    }
    fn command(self: *Reports, buf: *[limit]u8) !Bytes {
        const j = self.s.journal orelse return error.Unreportable;
        const opts = self.options;
        // Inline prompts could be private. Never silently resume without restrictions.
        if (opts.system != null or opts.append.items.len != 0 or opts.skill_paths.items.len != 0 or opts.prompt_paths.items.len != 0) return error.Unreportable;
        if (!self.resources_ok) return error.Unreportable;
        // An omitted endpoint could pick up a different service from future settings.
        if (opts.provider == .local and opts.base_url == null) return error.Unreportable;
        var path: [std.posix.PATH_MAX:0]u8 = undefined;
        var path_len: u32 = path.len;
        if (c._NSGetExecutablePath(&path, &path_len) != 0) return error.Unreportable;
        var full: [std.posix.PATH_MAX]u8 = undefined;
        const exe = std.mem.span(c.realpath(&path, &full) orelse return error.Unreportable);
        const sessions = std.fs.path.dirname(j.location.name) orelse return error.Unreportable;
        const agent = std.fs.path.dirname(sessions) orelse return error.Unreportable;
        var pool = std.heap.ArenaAllocator.init(self.s.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        var args: std.ArrayList(Bytes) = .empty;
        if (opts.resume_flags.items.len > 64) return error.Unreportable;
        // A deleted ID could otherwise become a prefix match for an unrelated session.
        const target = try j.filePath(a);
        try args.appendSlice(a, &.{ exe, "--agent-dir", agent, "--session", target, "--provider", self.s.model.provider });
        const leaf = j.index.leaf() orelse return error.Unreportable;
        try args.appendSlice(a, &.{ "--expect-model", self.s.model.id, "--expect-leaf", j.index.nodes.items[leaf].id });
        if (opts.base_url) |base| try args.appendSlice(a, &.{ "--base-url", base });
        // A one-time trust decision is not restored, but losing that layer or
        // changing settings must not re-enable a tool or image transmission.
        var excluded: std.ArrayList(Bytes) = .empty;
        for (std.enums.values(cli.Tool)) |tool| {
            if (opts.excluded.contains(tool)) continue;
            for (self.s.registry) |entry| {
                if (std.mem.eql(u8, entry.declaration.name, @tagName(tool))) break;
            } else try excluded.append(a, @tagName(tool));
        }
        if (excluded.items.len > 0) try args.appendSlice(a, &.{ "--exclude-tools", try std.mem.join(a, ",", excluded.items) });
        if (opts.block_images) {
            for (opts.resume_flags.items) |arg| {
                if (std.mem.eql(u8, arg, "--block-images")) break;
            } else try args.append(a, "--block-images");
        }
        try args.appendSlice(a, opts.resume_flags.items);
        return encode(buf, self.token.?, args.items, self.s.cwd);
    }
    pub fn clear(self: *Reports) !void {
        if (!self.registered or self.token == null) return;
        var buf: [limit]u8 = undefined;
        try self.term.write(try encode(&buf, self.token.?, &.{}, ""));
        self.reported = null;
        self.registered = false;
    }
    /// Only call while idle or at a borrowed, committed event; the worker can't advance.
    pub fn sync(self: *Reports, force: bool) !void {
        if (self.token == null) return;
        const j = self.s.journal orelse return self.clear();
        if (j.file == null or !j.index.atEnd() or j.saved.provider == null or j.saved.model == null or !std.mem.eql(u8, @tagName(j.saved.provider.?), self.s.model.provider) or !std.mem.eql(u8, j.saved.model.?, self.s.model.id)) return self.clear();
        if (!force and self.reported == self.s.generation and self.last_leaf == j.index.leaf()) return;
        var buf: [limit]u8 = undefined;
        var valid = true;
        const sequence = self.command(&buf) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            valid = false;
            break :blk try encode(&buf, self.token.?, &.{}, "");
        };
        if (valid or self.registered or force or self.reported == null) try self.term.write(sequence);
        self.last_leaf = j.index.leaf();
        self.registered = valid;
        self.reported = self.s.generation;
    }
    pub fn refresh(self: *Reports) !void {
        self.last = null;
        try self.set(self.state);
        try self.sync(true);
    }
};

test "status never splits a scalar and reports a blocking kind only while waiting" {
    var buf: [3000]u8 = undefined;
    var label: [2050]u8 = @splat('x');
    label[1] = 0x1b;
    @memcpy(label[2047..], "月");
    const line = try status(&buf, .working, &label);
    const value = line[std.mem.find(u8, line, ":msg=").? + 5 .. line.len - 2];
    var decoded: [2047]u8 = undefined;
    try std.base64.standard.Decoder.decode(&decoded, value);
    try std.testing.expectEqual(' ', decoded[1]);
    try std.testing.expect(std.mem.find(u8, line, "kind") == null);
    try std.testing.expect(std.mem.find(u8, try status(&buf, .blocked, null), "kind=permission") != null);
}
