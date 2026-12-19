//! M1 transport for an explicitly named loopback Chat Completions server.
//! No credentials, redirects, proxy discovery, or implicit endpoint.
const std = @import("std");
const c = @import("system");
const os = @import("../platform.zig");
const chat = @import("chat.zig");
const Request = @import("../session.zig").Request;
const Message = @import("../protocol/message.zig").Message;
const Bytes = []const u8;

pub const Local = struct {
    url: ?[:0]const u8,

    /// Rebuild the authority rather than trusting two URL parsers to interpret it identically.
    pub fn init(a: std.mem.Allocator, base: ?Bytes) !Local {
        const supplied = base orelse return .{ .url = null };
        const rest = std.mem.cutPrefix(u8, supplied, "http://") orelse return error.LoopbackOnly;
        const host_port = std.mem.cutScalar(u8, rest, '/') orelse return error.InvalidBaseUrl;
        const host = if (std.mem.cutPrefix(u8, host_port[0], "127.0.0.1:")) |v| v else if (std.mem.cutPrefix(u8, host_port[0], "localhost:")) |v| v else return error.LoopbackOnly;
        for (host) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
        const port = std.fmt.parseInt(u16, host, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        const path = std.mem.trimEnd(u8, host_port[1], "/");
        for (path) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_/.", ch) == null) return error.InvalidBaseUrl;
        if (std.mem.find(u8, path, "..") != null) return error.InvalidBaseUrl;
        const slash: Bytes = if (path.len == 0) "" else "/";
        return .{ .url = try std.fmt.allocPrintSentinel(a, "http://127.0.0.1:{d}{s}{s}/chat/completions", .{ port, slash, path }, 0) };
    }

    pub fn check(p: *anyopaque, model: chat.Model, cancel: *const os.Cancel) !void {
        const self: *Local = @ptrCast(@alignCast(p));
        try cancel.check();
        if (self.url == null or model.id.len == 0) return error.ExpectedModelAndLoopbackBaseUrl;
    }

    pub fn send(p: *anyopaque, request: Request, decoder: *chat.Decoder) !?Message {
        const self: *Local = @ptrCast(@alignCast(p));
        const url = self.url orelse return error.MissingBaseUrl;
        const handle = c.curl_easy_init() orelse return error.HttpSetup;
        defer c.curl_easy_cleanup(handle);
        var state = State{ .decoder = decoder, .cancel = request.cancel, .handle = handle };
        const headers = c.curl_slist_append(null, "Content-Type: application/json");
        if (headers == null) return error.OutOfMemory;
        defer c.curl_slist_free_all(headers);
        if (c.curl_slist_append(headers, "Accept: text/event-stream") == null) return error.OutOfMemory;
        try set(handle, c.CURLOPT_URL, url.ptr);
        try set(handle, c.CURLOPT_PROXY, @as([*:0]const u8, ""));
        try set(handle, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
        try set(handle, c.CURLOPT_NOSIGNAL, @as(c_long, 1));
        try set(handle, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 5000));
        try set(handle, c.CURLOPT_TIMEOUT_MS, @as(c_long, 300000));
        try set(handle, c.CURLOPT_HTTPHEADER, headers);
        try set(handle, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(request.body.len)));
        try set(handle, c.CURLOPT_POSTFIELDS, request.body.ptr);
        try set(handle, c.CURLOPT_WRITEFUNCTION, @as(c.curl_write_callback, receive));
        try set(handle, c.CURLOPT_WRITEDATA, &state);
        try set(handle, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
        try set(handle, c.CURLOPT_XFERINFOFUNCTION, @as(c.curl_xferinfo_callback, progress));
        try set(handle, c.CURLOPT_XFERINFODATA, &state);
        const code = c.curl_easy_perform(handle);
        try request.cancel.check();
        if (state.failure) |err| return err;
        if (code == c.CURLE_OPERATION_TIMEDOUT) return error.HttpTimeout;
        if (code != c.CURLE_OK) return error.HttpTransport;
        if (!state.ok()) return error.HttpStatus;
        return null;
    }
};

fn set(handle: *c.CURL, option: c.CURLoption, value: anytype) !void {
    if (c.curl_easy_setopt(handle, option, value) != c.CURLE_OK) return error.HttpSetup;
}

const State = struct {
    decoder: *chat.Decoder,
    cancel: *const os.Cancel,
    handle: *c.CURL,
    failure: ?anyerror = null,
    fn ok(self: *State) bool {
        var status: c_long = 0;
        return c.curl_easy_getinfo(self.handle, c.CURLINFO_RESPONSE_CODE, &status) == c.CURLE_OK and status >= 200 and status < 300;
    }
};
fn receive(ptr: [*c]u8, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
    const state: *State = @ptrCast(@alignCast(p.?));
    const len = std.math.mul(usize, size, count) catch return 0;
    if (state.cancel.stopped()) return 0;
    if (!state.ok()) {
        state.failure = error.HttpStatus;
        return 0;
    }
    state.decoder.feed(ptr[0..len]) catch |err| {
        state.failure = err;
        return 0;
    };
    return len;
}
fn progress(p: ?*anyopaque, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t) callconv(.c) c_int {
    const state: *State = @ptrCast(@alignCast(p.?));
    return @intFromBool(state.cancel.stopped());
}

test "local endpoint is explicit and cannot redirect credentials to another host" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectEqualStrings("http://127.0.0.1:7777/v1/chat/completions", (try Local.init(a, "http://localhost:7777/v1/")).url.?);
    try t.expectError(error.LoopbackOnly, Local.init(a, "http://127.0.0.1.example:80/v1"));
    try t.expectError(error.InvalidPort, Local.init(a, "http://127.0.0.1:80@example/v1"));
    try t.expectError(error.InvalidBaseUrl, Local.init(a, "http://127.0.0.1:80/v1?a"));
}
