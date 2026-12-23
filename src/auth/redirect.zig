//! Single-owner, loopback-only authorization callback and hidden manual redirect prompt.
//! Pi ai/src/auth/oauth/callback-server.ts and cli/auth-terminal.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("../platform.zig");
const tty = @import("../platform/tty.zig");
const Window = @import("login.zig").Window;
const Credential = @import("store.zig").Credential;
const Bytes = []const u8;
const eql = std.mem.eql;
const route = "/callback";
const capacity = 8192;
const max_clients = 4;
extern "c" fn pthread_main_np() c_int;

pub const Redirect = struct {
    ctx: *anyopaque,
    mode: enum { browser, manual, either } = .either,
    port: u16 = 0,
    timeout_ms: u32 = 300_000,
    /// Borrow the URI and state only for notification. The adapter owns its own service URL.
    notify: *const fn (*anyopaque, Bytes, Bytes, Window) anyerror!void,
    /// Dynamic registrations require an issued ID from the same state-checked callback.
    issued_client: ?*const fn (*anyopaque, Bytes) anyerror!void = null,
    /// Exchange exactly once. Returned storage must belong to the adapter, not the input slices.
    complete: *const fn (*anyopaque, Bytes, Bytes, Window) anyerror!Credential,

    pub fn run(self: Redirect, cancel: *const os.Cancel) !Credential {
        const window = try Window.start(.{}, cancel, self.timeout_ms);
        if (self.mode == .manual and self.port == 0) return error.MissingRedirectPort;
        var random: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &random);
        c.arc4random_buf(&random, random.len);
        var state = std.fmt.bytesToHex(random, .lower);
        defer std.crypto.secureZero(u8, &state);
        var claim: Claim = .{};
        defer claim.close();
        var address: [64]u8 = undefined;
        const uri = try self.wait(window, &state, &claim, &address);
        // No listener, spare connection or manual prompt survives into the exchange.
        errdefer if (claim.fd >= 0) reply(claim.fd, .failed);
        _ = try window.remaining();
        if (self.issued_client) |issued| try issued(self.ctx, claim.client_id orelse return error.MissingClientId);
        const result = try self.complete(self.ctx, uri, claim.code, window);
        _ = try window.remaining();
        if (claim.fd >= 0) reply(claim.fd, .accepted);
        return result;
    }

    fn wait(self: Redirect, window: Window, state: Bytes, claim: *Claim, address: []u8) !Bytes {
        if (self.mode == .browser) return self.collect(window, state, claim, address, null);
        if (pthread_main_np() == 0 or os.terminal_owned.load(.seq_cst)) return error.TerminalBusy;
        var term = try tty.Terminal.open();
        term.startHidden() catch |err| {
            try term.closeHidden();
            return err;
        };
        var prompt = window;
        prompt.terminal = term.fd;
        const result = self.collect(prompt, state, claim, address, &term);
        try term.closeHidden();
        return result;
    }

    fn collect(self: Redirect, window: Window, state: Bytes, claim: *Claim, address: []u8, term: ?*tty.Terminal) !Bytes {
        var port = self.port;
        const reserved = try reserve(&port, self.mode != .manual);
        defer _ = c.close(reserved);
        const listener = if (self.mode == .manual) -1 else reserved;
        const uri = try std.fmt.bufPrint(address, "http://127.0.0.1:{d}" ++ route, .{port});
        const host = uri["http://".len .. uri.len - route.len];
        var notice = window;
        notice.notifying = true;
        _ = try notice.remaining();
        try self.notify(self.ctx, uri, state, notice);
        _ = try notice.remaining();
        if (term) |t| try t.write("Paste the full redirect URL (hidden), or Ctrl+C to cancel: ");
        var input: [capacity]u8 = undefined;
        defer std.crypto.secureZero(u8, &input);
        var line = @import("input.zig").Line{ .data = &input };
        var clients: [max_clients]Peer = @splat(.{});
        defer for (&clients) |*peer| peer.close();
        while (true) {
            const left = try window.remaining();
            var fds: [max_clients + 2]c.pollfd = undefined;
            fds[0] = watch(window.terminal orelse -1);
            fds[1] = watch(listener);
            for (&clients, fds[2..]) |*peer, *fd| fd.* = watch(peer.fd);
            const n = c.poll(&fds, fds.len, @intCast(@min(50, left)));
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.WaitFailed;
            }
            if (n == 0) continue;
            if (@hasDecl(@import("root"), "loginPeerReady") and term != null and fds[0].revents == 0 and fds[1].revents == 0) {
                try @import("root").loginPeerReady(self.ctx);
            }
            _ = try window.remaining();
            if (term) |t| {
                // poll can report just the socket before a suspended owner resumes.
                // Recheck the nonblocking TTY at dispatch, not just that readiness snapshot.
                if (try line.read(t.fd, .redirect)) |text| {
                    const rest = std.mem.cutPrefix(u8, text, uri) orelse return error.InvalidRedirect;
                    const query = std.mem.cutPrefix(u8, rest, "?") orelse return error.InvalidRedirect;
                    switch (claim.parse(query, state)) {
                        .accepted => break,
                        .denied => return error.AuthorizationDenied,
                        else => return error.InvalidRedirect,
                    }
                }
            }
            for (&clients, fds[2..]) |*peer, fd| {
                if (peer.fd < 0 or fd.revents == 0) continue;
                const request = peer.read() orelse continue;
                const result = claim.request(request, host, state);
                if (result == .accepted) {
                    claim.fd = peer.fd;
                    peer.fd = -1;
                    break;
                }
                reply(peer.fd, result);
                peer.close();
                if (result == .denied) return error.AuthorizationDenied;
            }
            if (claim.fd >= 0) break;
            if (listener < 0 or fds[1].revents == 0) continue;
            if (fds[1].revents & c.POLL.IN == 0) return error.CallbackUnavailable;
            const fd = c.accept(listener, null, null);
            if (fd < 0) switch (c.errno(fd)) {
                .INTR, .AGAIN, .CONNABORTED => continue,
                else => return error.CallbackUnavailable,
            };
            configure(fd) catch |err| {
                _ = c.close(fd);
                return err;
            };
            // Browsers may open idle spare connections. They cannot monopolize all slots.
            var slot = &clients[0];
            for (&clients) |*peer| {
                if (peer.fd < 0) {
                    slot = peer;
                    break;
                }
                if (peer.opened < slot.opened) slot = peer;
            }
            slot.close();
            slot.fd = fd;
            slot.opened = window.clock.now();
        }
        return uri;
    }
};

fn configure(fd: c_int) !void {
    const flags = c.fcntl(fd, sys.F_GETFL);
    if (fd < 3 or flags < 0 or c.fcntl(fd, sys.F_SETFD, @as(c_int, sys.FD_CLOEXEC)) < 0 or
        c.fcntl(fd, sys.F_SETFL, @as(c_int, flags | sys.O_NONBLOCK)) < 0 or
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &@as(c_int, 1), @sizeOf(c_int)) != 0) return error.CallbackUnavailable;
}
// Manual paste still needs exclusive use of the redirect port, but no listener.
fn reserve(port: *u16, listen: bool) !c_int {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.CallbackUnavailable;
    errdefer _ = c.close(fd);
    try configure(fd);
    var address = c.sockaddr.in{ .addr = std.mem.nativeToBig(u32, 0x7f000001), .port = std.mem.nativeToBig(u16, port.*) };
    var size: c.socklen_t = @sizeOf(c.sockaddr.in);
    if ((listen and c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &@as(c_int, 1), @sizeOf(c_int)) != 0) or
        c.bind(fd, @ptrCast(&address), size) != 0 or (listen and c.listen(fd, max_clients) != 0) or
        c.getsockname(fd, @ptrCast(&address), &size) != 0) return error.CallbackUnavailable;
    port.* = std.mem.bigToNative(u16, address.port);
    return fd;
}
fn watch(fd: c_int) c.pollfd {
    return .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
}

const Peer = struct {
    fd: c_int = -1,
    opened: i64 = 0,
    data: [capacity]u8 = undefined,
    len: usize = 0,
    fn close(self: *Peer) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
        std.crypto.secureZero(u8, self.data[0..self.len]);
        self.len = 0;
    }
    fn read(self: *Peer) ?Bytes {
        const n = c.read(self.fd, self.data[self.len..].ptr, self.data.len - self.len);
        if (n <= 0) {
            if (n < 0 and (c.errno(n) == .AGAIN or c.errno(n) == .INTR)) return null;
            self.close();
            return null;
        }
        const start = self.len -| 3;
        self.len += @intCast(n);
        const bytes = self.data[0..self.len];
        if (std.mem.find(u8, bytes[start..], "\r\n\r\n")) |end| {
            if (start + end + 4 != self.len) return "";
            return bytes[0 .. self.len - 4];
        }
        return if (self.len == capacity) "" else null;
    }
};

const Status = enum { accepted, denied, invalid, missing, failed };
fn reply(fd: c_int, status: Status) void {
    const headers = "\r\nCache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\n\r\n";
    const response: Bytes = switch (status) {
        .accepted => "HTTP/1.1 200 OK" ++ headers ++ "Authorization received. Return to Rho.",
        .failed => "HTTP/1.1 502 Bad Gateway" ++ headers ++ "Sign-in could not be completed.",
        .missing => "HTTP/1.1 404 Not Found" ++ headers ++ "Callback route not found.",
        .invalid, .denied => "HTTP/1.1 400 Bad Request" ++ headers ++ "Authorization rejected.",
    };
    // A closed browser cannot turn one completed exchange into a second attempt.
    var rest = response;
    while (rest.len != 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

const Claim = struct {
    fd: c_int = -1,
    buf: [capacity]u8 = undefined,
    code: Bytes = "",
    client_buf: [1024]u8 = undefined,
    client_id: ?Bytes = null,
    fn close(self: *Claim) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        std.crypto.secureZero(u8, &self.buf);
        std.crypto.secureZero(u8, &self.client_buf);
    }
    fn request(self: *Claim, raw: Bytes, host: Bytes, state: Bytes) Status {
        var lines = std.mem.splitSequence(u8, raw, "\r\n");
        const first = lines.next() orelse return .invalid;
        const path = std.mem.cutPrefix(u8, first, "GET " ++ route) orelse return .missing;
        const params = std.mem.cutPrefix(u8, path, "?") orelse return .missing;
        const query = std.mem.cutSuffix(u8, params, " HTTP/1.1") orelse return .invalid;
        var matched = false;
        while (lines.next()) |header| {
            const pair = std.mem.cutScalar(u8, header, ':') orelse return .invalid;
            if (pair[0].len == 0 or std.mem.findAny(u8, header, "\x00\r\n") != null or std.mem.findAny(u8, pair[0], " \t") != null) return .invalid;
            const value = std.mem.trim(u8, pair[1], " \t");
            if (std.ascii.eqlIgnoreCase(pair[0], "Host")) {
                if (matched or !eql(u8, value, host)) return .invalid;
                matched = true;
            } else if (std.ascii.eqlIgnoreCase(pair[0], "Transfer-Encoding") or
                (std.ascii.eqlIgnoreCase(pair[0], "Content-Length") and !eql(u8, value, "0"))) return .invalid;
        }
        return if (matched) self.parse(query, state) else .invalid;
    }
    fn parse(self: *Claim, query: Bytes, state: Bytes) Status {
        for (query) |ch| if (ch < 0x21 or ch > 0x7e or ch == '#') return .invalid;
        var fields = std.mem.splitScalar(u8, query, '&');
        var matched = false;
        var denied = false;
        var code: ?Bytes = null;
        var issued: ?Bytes = null;
        while (fields.next()) |field| {
            const pair = std.mem.cutScalar(u8, field, '=') orelse return .invalid;
            if (std.mem.findScalar(u8, pair[0], '%') != null) return .invalid;
            if (eql(u8, pair[0], "state")) {
                if (matched or !eql(u8, pair[1], state)) return .invalid;
                matched = true;
            } else if (eql(u8, pair[0], "code")) {
                if (code != null) return .invalid;
                code = pair[1];
            } else if (eql(u8, pair[0], "client_id")) {
                if (issued != null) return .invalid;
                issued = pair[1];
            } else if (eql(u8, pair[0], "error")) denied = true;
        }
        if (!matched) return .invalid;
        if (denied) return .denied;
        const decoded = decode(&self.buf, code orelse return .invalid) orelse return .invalid;
        self.client_id = if (issued) |id| decode(&self.client_buf, id) orelse return .invalid else null;
        self.code = decoded;
        return .accepted;
    }
    fn decode(buf: []u8, raw: Bytes) ?Bytes {
        if (raw.len == 0 or raw.len > buf.len) return null;
        for (raw, 0..) |ch, i| {
            if (ch == '+' or (ch == '%' and (raw.len - i < 3 or !std.ascii.isHex(raw[i + 1]) or !std.ascii.isHex(raw[i + 2])))) return null;
        }
        const decoded = std.Uri.percentDecodeBackwards(buf[0..raw.len], raw);
        for (decoded) |ch| if (ch < 0x21 or ch > 0x7e) return null;
        return decoded;
    }
};

test "only the active authorization state can supply a decoded redirect code" {
    var claim = Claim{};
    defer claim.close();
    try std.testing.expect(claim.parse("code=sample", "current") == .invalid);
    try std.testing.expect(claim.parse("state=prior&code=sample", "current") == .invalid);
    try std.testing.expect(claim.code.len == 0);
    try std.testing.expect(claim.parse("state=current&code=one&client_id=a&client_id=b", "current") == .invalid);
    try std.testing.expect(claim.parse("state=current&code=one%2Ftwo&client_id=issued", "current") == .accepted);
    try std.testing.expect(std.mem.eql(u8, "issued", claim.client_id.?));
    try std.testing.expect(std.mem.eql(u8, "one/two", claim.code));
}
