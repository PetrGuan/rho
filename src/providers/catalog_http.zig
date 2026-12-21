//! Only a directly named loopback mirror. Never construct a chat request or load a key.
const std = @import("std");
const c = @import("system");
const http = @import("http.zig");
const limits = @import("../limits.zig");
const refresh = @import("../models/refresh.zig");
const store = @import("../models/store.zig");
const dirs = @import("../store/directory.zig");
const os = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn run(a: Allocator, gpa: Allocator, cwd: Bytes, agent: ?Bytes, base: Bytes) !void {
    var mirror = Mirror{ .url = try http.localUrl(a, base, .catalog) };
    const user = try dirs.Location.agent(a, cwd, agent) orelse return error.NoUserState;
    var cache = try store.Store.init(gpa, user);
    defer cache.deinit();
    var runtime = refresh.Runtime{ .cache = &cache };
    defer runtime.deinit();
    _ = try runtime.refresh(.{ .provider = .local, .source = base, .ctx = &mirror, .configured = Mirror.configured, .fetch = Mirror.fetch }, true, &.{});
}

const Mirror = struct {
    url: [:0]const u8,
    fn configured(_: *anyopaque, _: refresh.Ticket) !bool {
        return true; // An explicit, validated URL authorizes this one unauthenticated GET.
    }
    fn fetch(ctx: *anyopaque, a: Allocator, ticket: refresh.Ticket, validator: ?Bytes) !refresh.Reply {
        const self: *const Mirror = @ptrCast(@alignCast(ctx));
        const handle = c.curl_easy_init() orelse return error.HttpSetup;
        defer c.curl_easy_cleanup(handle);
        const headers = c.curl_slist_append(null, "Accept: application/json");
        if (headers == null) return error.OutOfMemory;
        defer c.curl_slist_free_all(headers);
        if (validator) |tag| {
            const line = try a.printSentinel("If-None-Match: {s}", .{tag}, 0);
            if (c.curl_slist_append(headers, line.ptr) == null) return error.OutOfMemory;
        }
        try http.setup(handle, self.url, headers, .{ .connect = 1000, .total = 4000 });
        try http.set(handle, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
        try http.set(handle, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
        try http.set(handle, c.CURLOPT_SSLVERSION, @as(c_long, c.CURL_SSLVERSION_TLSv1_2));
        var state = Transfer{ .a = a, .handle = handle, .ticket = ticket };
        try http.set(handle, c.CURLOPT_PREREQFUNCTION, @as(c.curl_prereq_callback, before));
        try http.set(handle, c.CURLOPT_PREREQDATA, &state);
        try http.set(handle, c.CURLOPT_HEADERFUNCTION, @as(c.curl_write_callback, header));
        try http.set(handle, c.CURLOPT_HEADERDATA, &state);
        try http.set(handle, c.CURLOPT_WRITEFUNCTION, @as(c.curl_write_callback, body));
        try http.set(handle, c.CURLOPT_WRITEDATA, &state);
        switch (try http.transfer(&state)) {
            c.CURLE_OK => {},
            c.CURLE_OPERATION_TIMEDOUT => return error.HttpTimeout,
            c.CURLE_PEER_FAILED_VERIFICATION, c.CURLE_SSL_CACERT_BADFILE => return error.CertificateVerificationFailed,
            c.CURLE_SSL_CONNECT_ERROR => return error.TlsHandshakeFailed,
            else => return error.HttpTransport,
        }
        if (!state.complete) return error.InvalidCatalogResponse;
        if (try state.status() == 304) return .{ .not_modified = state.etag };
        if (try state.status() != 200) return error.InvalidCatalogResponse;
        return .{ .catalog = .{ .body = state.data.items, .modified = state.modified, .etag = state.etag } };
    }
};
const Transfer = struct {
    handle: *c.CURL,
    a: Allocator,
    ticket: refresh.Ticket,
    data: std.ArrayList(u8) = .empty,
    failure: ?anyerror = null,
    complete: bool = false,
    modified: ?u64 = null,
    etag: ?Bytes = null,

    pub fn check(self: *Transfer) !c_int {
        if (self.failure) |err| return err;
        try self.ticket.check();
        return 50;
    }
    pub fn afterPerform(self: *Transfer, running: c_int) !?c_int {
        if (self.failure) |err| return err;
        if (running == 0) return null;
        return try self.check();
    }
    fn status(self: *Transfer) !c_long {
        var value: c_long = 0;
        if (c.curl_easy_getinfo(self.handle, c.CURLINFO_RESPONSE_CODE, &value) != c.CURLE_OK) return error.HttpTransport;
        return value;
    }
    fn stop(self: *Transfer, err: anyerror) usize {
        if (self.failure == null) self.failure = err;
        return 0;
    }
    fn onHeader(self: *Transfer, line: Bytes) !void {
        _ = try self.check();
        if (self.complete) return; // Trailers are not validators for the next request.
        const code = try self.status();
        if (code < 200) return;
        if (code != 200 and code != 304) {
            try http.success(code);
            return error.InvalidCatalogResponse;
        }
        if (std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n")) {
            self.complete = true;
            return;
        }
        const pair = std.mem.cutScalar(u8, line, ':') orelse return;
        const value = std.mem.trim(u8, pair[1], " \r\n\t");
        if (std.ascii.eqlIgnoreCase(pair[0], "etag")) {
            if (self.etag != null or !refresh.validTag(value)) return error.InvalidCatalogTag;
            self.etag = try self.a.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(pair[0], "last-modified")) {
            if (self.modified != null or value.len != 29 or !std.mem.endsWith(u8, value, " GMT")) return error.InvalidCatalogDate;
            var buf: [29:0]u8 = undefined;
            @memcpy(&buf, value);
            const sec = c.curl_getdate(&buf, null);
            if (sec < 0 or sec > std.math.maxInt(i64) / 1000) return error.InvalidCatalogDate;
            self.modified = @intCast(sec * 1000);
        }
    }
};
fn before(p: ?*anyopaque, _: [*c]u8, _: [*c]u8, _: c_int, _: c_int) callconv(.c) c_int {
    const state: *Transfer = @ptrCast(@alignCast(p.?));
    _ = state.check() catch |err| {
        _ = state.stop(err);
        return c.CURL_PREREQFUNC_ABORT;
    };
    return c.CURL_PREREQFUNC_OK;
}
fn header(ptr: [*c]u8, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
    const state: *Transfer = @ptrCast(@alignCast(p.?));
    const n = std.math.mul(usize, size, count) catch return state.stop(error.HttpTransport);
    state.onHeader(ptr[0..n]) catch |err| return state.stop(err);
    return n;
}
fn body(ptr: [*c]u8, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
    const state: *Transfer = @ptrCast(@alignCast(p.?));
    const n = std.math.mul(usize, size, count) catch return state.stop(error.HttpTransport);
    _ = state.check() catch |err| return state.stop(err);
    if (!state.complete or (state.status() catch |err| return state.stop(err)) != 200) return state.stop(error.InvalidCatalogResponse);
    limits.append(state.a, &state.data, ptr[0..n], limits.max.frame) catch |err| return state.stop(err);
    return n;
}
