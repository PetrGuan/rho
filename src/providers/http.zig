//! A fresh system libcurl transfer per model turn. No proxy, redirects, implicit
//! endpoint, redirect authentication or automatic retries. Pi http-dispatcher.ts (MIT).
const std = @import("std");
const c = @import("system");
const os = @import("../platform.zig");
const chat = @import("chat.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const Request = @import("request.zig").Request;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const fixture = @hasDecl(@import("root"), "rho_tls_fixture");
pub const openai_base = "https://api.openai.com/v1";
const official = openai_base ++ "/chat/completions";
const keys = @import("../auth/key.zig");
const max_key = keys.max_key;
const validateKey = keys.validateOpenAI;

pub const Timeouts = struct {
    connect: u32 = 5000,
    headers: u32 = 60000,
    idle: u32 = 60000,
    total: u32 = 300000,
};

/// Rebuild the authority rather than trusting two URL parsers to interpret it identically.
pub fn loopback(a: Allocator, supplied: Bytes) ![:0]const u8 {
    return localUrl(a, supplied, .chat);
}

pub fn localUrl(a: Allocator, supplied: Bytes, purpose: enum { chat, catalog }) ![:0]const u8 {
    const route: Bytes = if (purpose == .chat) "/chat/completions" else "/models?types=chat%2Cimage%2Cclassifier";
    return localEndpoint(a, supplied, route);
}

pub fn localBase(a: Allocator, supplied: Bytes) !Bytes {
    if (supplied.len > 8192) return error.InvalidBaseUrl;
    return localEndpoint(a, try a.print("{s}/", .{supplied}), "");
}

fn localEndpoint(a: Allocator, supplied: Bytes, route: Bytes) ![:0]const u8 {
    const tls = std.mem.startsWith(u8, supplied, "https://");
    const scheme: Bytes = if (tls) "https://" else "http://";
    const rest = std.mem.cutPrefix(u8, supplied, scheme) orelse return error.LoopbackOnly;
    const host_port = std.mem.cutScalar(u8, rest, '/') orelse return error.InvalidBaseUrl;
    const host = std.mem.cutPrefix(u8, host_port[0], "127.0.0.1:") orelse std.mem.cutPrefix(u8, host_port[0], "localhost:") orelse return error.LoopbackOnly;
    for (host) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
    const port = std.fmt.parseInt(u16, host, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    const path = std.mem.trimEnd(u8, host_port[1], "/");
    for (path) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_/.", ch) == null) return error.InvalidBaseUrl;
    if (std.mem.find(u8, path, "..") != null) return error.InvalidBaseUrl;
    const slash: Bytes = if (path.len == 0) "" else "/";
    return a.printSentinel("{s}127.0.0.1:{d}{s}{s}{s}", .{ scheme, port, slash, path, route }, 0);
}

pub const Http = struct {
    provider: msg.ProviderId,
    resolver: ?struct { ctx: *anyopaque, acquire: *const fn (*anyopaque, *const os.Cancel) anyerror!keys.Grant } = null,
    local_url: ?[:0]const u8 = null,
    timeouts: Timeouts = .{},

    pub fn init(a: Allocator, provider: msg.ProviderId, base: ?Bytes, timeouts: Timeouts) !Http {
        if (provider == .openai and base != null) return error.ProviderEndpointConflict;
        return .{ .provider = provider, .local_url = if (base) |v| try loopback(a, v) else null, .timeouts = timeouts };
    }
    fn endpoint(self: *const Http, a: Allocator) ![:0]const u8 {
        if (self.provider == .local) return self.local_url orelse error.ExpectedModelAndLoopbackBaseUrl;
        if (self.local_url != null) return error.ProviderEndpointConflict;
        if (fixture) {
            const base = std.mem.span(std.c.getenv("RHO_TEST_TLS_BASE") orelse return error.MissingTestServer);
            if (!std.mem.startsWith(u8, base, "https://")) return error.InvalidBaseUrl;
            return loopback(a, base);
        }
        return official;
    }
    pub fn credential(p: *anyopaque, model: chat.Model, cancel: *const os.Cancel) !?keys.Grant {
        const self: *const Http = @ptrCast(@alignCast(p));
        if (!std.mem.eql(u8, @tagName(self.provider), model.provider)) return error.ProviderMismatch;
        if (self.provider == .local) return null;
        const resolver = self.resolver orelse return error.MissingOpenAIKey;
        const grant = try resolver.acquire(resolver.ctx, cancel);
        errdefer grant.deinit();
        try validateKey(grant.value());
        // The test-only loopback transport must never forward an arbitrary stored secret.
        if (fixture and grant == .stored and !std.mem.eql(u8, grant.value(), @import("root").stored_fixture_key)) return error.UnexpectedTestKey;
        return grant;
    }
    pub fn check(p: *anyopaque, model: chat.Model, cancel: *const os.Cancel) !void {
        const self: *const Http = @ptrCast(@alignCast(p));
        try cancel.check();
        if (model.id.len == 0 or (self.provider == .local and self.local_url == null)) return error.ExpectedModelAndLoopbackBaseUrl;
        if (try credential(p, model, cancel)) |grant| grant.deinit();
    }
    pub fn send(p: *anyopaque, request: Request, decoder: *chat.Decoder) !?msg.Message {
        const self: *const Http = @ptrCast(@alignCast(p));
        if (!std.mem.eql(u8, @tagName(self.provider), decoder.model.provider) or (self.provider == .openai) != (request.credential != null)) return error.ProviderMismatch;
        const url = try self.endpoint(decoder.arena);
        try request.cancel.check();
        var headers: [*c]c.struct_curl_slist = null;
        defer {
            // curl_slist_append copies the authorization header. Wipe after the handle is gone.
            if (request.credential != null) {
                var item = headers;
                while (item != null) : (item = item.*.next) std.crypto.secureZero(u8, std.mem.span(item.*.data));
            }
            c.curl_slist_free_all(headers);
        }
        const handle = c.curl_easy_init() orelse return error.HttpSetup;
        defer c.curl_easy_cleanup(handle);
        headers = c.curl_slist_append(null, "Content-Type: application/json");
        if (headers == null) return error.OutOfMemory;
        if (c.curl_slist_append(headers, "Accept: text/event-stream") == null) return error.OutOfMemory;
        // Never let a 417 trigger an implicit resubmission of a large POST.
        if (c.curl_slist_append(headers, "Expect:") == null) return error.OutOfMemory;
        if (request.credential) |key| {
            try validateKey(key);
            var buf: [max_key + 32]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const auth = try std.fmt.bufPrintSentinel(&buf, "Authorization: Bearer {s}", .{key}, 0);
            if (c.curl_slist_append(headers, auth.ptr) == null) return error.OutOfMemory;
        }
        var state = State{ .decoder = decoder, .cancel = request.cancel, .handle = handle, .clock = .{ .start = os.nowMs(.MONOTONIC), .limits = self.timeouts } };
        try post(handle, url, headers, request.body, self.timeouts);
        if (request.dispatch) |window| {
            if (self.provider != .local) return error.InvalidCacheRoute;
            state.dispatch = window;
            try set(handle, c.CURLOPT_PREREQFUNCTION, @as(c.curl_prereq_callback, beforeSend));
            try set(handle, c.CURLOPT_PREREQDATA, &state);
        }
        try set(handle, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
        try set(handle, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
        try set(handle, c.CURLOPT_SSLVERSION, @as(c_long, c.CURL_SSLVERSION_TLSv1_2));
        if (fixture) if (std.c.getenv("RHO_TEST_TLS_CA")) |ca| {
            try set(handle, c.CURLOPT_CAINFO, ca);
        };
        try set(handle, c.CURLOPT_HEADERFUNCTION, @as(c.curl_write_callback, header));
        try set(handle, c.CURLOPT_HEADERDATA, &state);
        try set(handle, c.CURLOPT_WRITEFUNCTION, @as(c.curl_write_callback, receive));
        try set(handle, c.CURLOPT_WRITEDATA, &state);
        try set(handle, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
        try set(handle, c.CURLOPT_XFERINFOFUNCTION, @as(c.curl_xferinfo_callback, progress));
        try set(handle, c.CURLOPT_XFERINFODATA, &state);
        defer {
            // Sending bytes and observing a completed protocol response are separate facts.
            var sent: c_long = 0;
            const measured = c.curl_easy_getinfo(handle, c.CURLINFO_REQUEST_SIZE, &sent) == c.CURLE_OK;
            const code = state.status() catch 0;
            // A redirect can point to the result of an already accepted POST (303).
            const rejected = switch (code) {
                400, 401, 403, 404, 405, 413, 415, 417, 422, 429 => true,
                else => false,
            };
            decoder.request_sent = (!measured or sent > 0 or code != 0) and !rejected;
        }
        try state.perform();
        return null;
    }
};

pub fn set(handle: *c.CURL, option: c.CURLoption, value: anytype) !void {
    if (c.curl_easy_setopt(handle, option, value) != c.CURLE_OK) return error.HttpSetup;
}

pub fn setup(handle: *c.CURL, url: [:0]const u8, headers: [*c]c.struct_curl_slist, timeouts: Timeouts) !void {
    try set(handle, c.CURLOPT_URL, url.ptr);
    try set(handle, c.CURLOPT_USERAGENT, @as([*:0]const u8, @import("../identity.zig").user_agent));
    try set(handle, c.CURLOPT_PROXY, @as([*:0]const u8, ""));
    try set(handle, c.CURLOPT_NETRC, @as(c_long, c.CURL_NETRC_IGNORED));
    try set(handle, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
    try set(handle, c.CURLOPT_NOSIGNAL, @as(c_long, 1));
    try set(handle, c.CURLOPT_HTTP_VERSION, @as(c_long, c.CURL_HTTP_VERSION_1_1));
    try set(handle, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, timeouts.connect));
    try set(handle, c.CURLOPT_TIMEOUT_MS, @as(c_long, timeouts.total));
    try set(handle, c.CURLOPT_HTTPHEADER, headers);
}
fn post(handle: *c.CURL, url: [:0]const u8, headers: [*c]c.struct_curl_slist, body: Bytes, timeouts: Timeouts) !void {
    try setup(handle, url, headers, timeouts);
    try set(handle, c.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(body.len)));
    try set(handle, c.CURLOPT_POSTFIELDS, body.ptr);
}

pub fn reportUrl(a: Allocator, port: u16) ![:0]const u8 {
    if (port == 0) return error.InvalidPort;
    return a.printSentinel("http://127.0.0.1:{d}/rho/reports", .{port}, 0);
}

fn rejectBody(_: [*c]u8, _: usize, _: usize, _: ?*anyopaque) callconv(.c) usize {
    return 0;
}
fn reportProgress(_: ?*anyopaque, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t) callconv(.c) c_int {
    return @intFromBool(os.signalStatus() != 0);
}

// Explicit local handoff only. Never reuse a model endpoint, credentials or response body.
pub fn submitReport(a: Allocator, port: u16, body: Bytes) !void {
    const handle = c.curl_easy_init() orelse return error.HttpSetup;
    defer c.curl_easy_cleanup(handle);
    const headers = c.curl_slist_append(null, "Content-Type: application/json");
    if (headers == null) return error.OutOfMemory;
    defer c.curl_slist_free_all(headers);
    if (c.curl_slist_append(headers, "Expect:") == null) return error.OutOfMemory;
    try post(handle, try reportUrl(a, port), headers, body, .{ .connect = 1000, .total = 5000 });
    try set(handle, c.CURLOPT_WRITEFUNCTION, @as(c.curl_write_callback, rejectBody));
    try set(handle, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
    try set(handle, c.CURLOPT_XFERINFOFUNCTION, @as(c.curl_xferinfo_callback, reportProgress));
    if (os.signalStatus() != 0) return error.Aborted;
    switch (c.curl_easy_perform(handle)) {
        c.CURLE_OK => {},
        c.CURLE_COULDNT_CONNECT => return error.ReportConnectionFailed,
        else => return error.ReportOutcomeUnknown,
    }
    var code: c_long = 0;
    if (c.curl_easy_getinfo(handle, c.CURLINFO_RESPONSE_CODE, &code) != c.CURLE_OK or code != 204) return error.ReportOutcomeUnknown;
}

const Clock = struct {
    start: i64,
    last: ?i64 = null,
    limits: Timeouts,
    fn remaining(self: Clock, now: i64) !c_int {
        const elapsed = now -| self.start;
        if (elapsed >= self.limits.total) return error.HttpTimeout;
        const left = if (self.last) |at| blk: {
            const idle = now -| at;
            if (idle >= self.limits.idle) return error.HttpIdleTimeout;
            break :blk self.limits.idle - idle;
        } else blk: {
            if (elapsed >= self.limits.headers) return error.HttpHeadersTimeout;
            break :blk self.limits.headers - elapsed;
        };
        return @intCast(@min(left, self.limits.total - elapsed, 50));
    }
};

const State = struct {
    decoder: *chat.Decoder,
    cancel: *const os.Cancel,
    handle: *c.CURL,
    clock: Clock,
    dispatch: ?@import("request.zig").Dispatch = null,
    failure: ?anyerror = null,
    retry_after_ms: ?u32 = 0,
    refusal: ?std.ArrayList(u8) = null,

    fn status(self: *State) !c_long {
        var code: c_long = 0;
        if (c.curl_easy_getinfo(self.handle, c.CURLINFO_RESPONSE_CODE, &code) != c.CURLE_OK) return error.HttpTransport;
        return code;
    }
    fn check(self: *State) !c_int {
        try self.cancel.check();
        if (self.failure) |err| return err;
        return self.clock.remaining(os.nowMs(.MONOTONIC));
    }
    // Once curl is done, inspect its completion record and HTTP status before
    // any late cancellation. Callback failures remain authoritative.
    fn afterPerform(self: *State, running: c_int) !?c_int {
        if (self.failure) |err| return err;
        if (running == 0) return null;
        return try self.check();
    }
    fn perform(self: *State) !void {
        switch (try transfer(self)) {
            c.CURLE_OK => {
                const code = try self.status();
                if (self.refusal) |body| {
                    if (overflowCode(self.decoder.arena, body.items)) return error.ContextLengthExceeded;
                }
                try success(code);
            },
            c.CURLE_COULDNT_CONNECT => {
                self.decoder.retry_after_ms = 0;
                return error.HttpTransport;
            },
            c.CURLE_OPERATION_TIMEDOUT => return error.HttpTimeout,
            c.CURLE_PEER_FAILED_VERIFICATION, c.CURLE_SSL_CACERT_BADFILE => return error.CertificateVerificationFailed,
            c.CURLE_SSL_CONNECT_ERROR => return error.TlsHandshakeFailed,
            else => return error.HttpTransport,
        }
    }
    fn stop(self: *State, err: anyerror) usize {
        if (self.failure == null) self.failure = err;
        return 0;
    }
};

// Callbacks run synchronously on this request's worker. No shared easy handles,
// retained pointers or callbacks can outlive remove_handle and the worker join.
pub fn transfer(state: anytype) !c.CURLcode {
    const multi = c.curl_multi_init() orelse return error.HttpSetup;
    defer _ = c.curl_multi_cleanup(multi);
    if (c.curl_multi_add_handle(multi, state.handle) != c.CURLM_OK) return error.HttpSetup;
    defer _ = c.curl_multi_remove_handle(multi, state.handle);
    var running: c_int = 0;
    while (true) {
        _ = try state.check();
        if (c.curl_multi_perform(multi, &running) != c.CURLM_OK) return error.HttpTransport;
        const wait = try state.afterPerform(running) orelse break;
        var ready: c_int = 0;
        if (c.curl_multi_poll(multi, null, 0, wait, &ready) != c.CURLM_OK) return error.HttpTransport;
    }
    var remaining: c_int = 0;
    const record = c.curl_multi_info_read(multi, &remaining);
    if (record == null or record.*.msg != c.CURLMSG_DONE or record.*.easy_handle != state.handle) return error.HttpTransport;
    return record.*.data.result;
}

// Only a complete, bounded HTTP rejection is evidence. Never surface or log the body.
const max_refusal = 8192;
fn overflowCode(a: Allocator, body: Bytes) bool {
    const packet = wire.parseLimited(a, body, max_refusal) catch return false;
    if (wire.field(packet, "choices") != null) return false;
    const detail = wire.field(packet, "error") orelse return false;
    const code = wire.str(detail, "code") catch return false;
    return std.mem.eql(u8, code orelse "", "context_length_exceeded");
}

pub fn success(status: c_long) !void {
    switch (status) {
        200...299 => {},
        300...399 => return error.RedirectRejected,
        401, 403 => return error.AuthorizationRejected,
        429 => return error.RateLimited,
        500...599 => return error.HttpServerError,
        else => return error.HttpStatus,
    }
}

fn retryAfter(value: Bytes, milliseconds: bool, now_ms: i64) ?u32 {
    if (value.len == 0 or value.len > 64) return null;
    if (!milliseconds and value.len == 29 and std.mem.endsWith(u8, value, " GMT")) {
        var buf: [29:0]u8 = undefined;
        @memcpy(&buf, value);
        const seconds = c.curl_getdate(&buf, null);
        if (seconds < 0 or seconds > std.math.maxInt(i64) / 1000) return null;
        return std.math.cast(u32, @max(0, seconds * 1000 -| now_ms));
    }
    for (value) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return null;
    const number = std.fmt.parseFloat(f64, value) catch return null;
    const ms = if (milliseconds) number else number * 1000;
    if (!std.math.isFinite(ms) or ms > 3600000) return null;
    return @intFromFloat(@ceil(ms));
}

fn header(ptr: [*c]u8, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
    const s: *State = @ptrCast(@alignCast(p.?));
    const len = std.math.mul(usize, size, count) catch return s.stop(error.HttpTransport);
    _ = s.check() catch |err| return s.stop(err);
    const line = ptr[0..len];
    if (std.mem.startsWith(u8, line, "HTTP/")) s.retry_after_ms = 0;
    if (s.retry_after_ms) |previous| if (std.mem.cutScalar(u8, line, ':')) |pair| {
        const ms = std.ascii.eqlIgnoreCase(pair[0], "retry-after-ms");
        if (ms or std.ascii.eqlIgnoreCase(pair[0], "retry-after")) {
            const parsed = retryAfter(std.mem.trim(u8, pair[1], " \r\n\t"), ms, os.nowMs(.REALTIME));
            s.retry_after_ms = if (parsed) |value| @max(previous, value) else null;
        }
    };
    if (s.clock.last == null and (std.mem.eql(u8, ptr[0..len], "\r\n") or std.mem.eql(u8, ptr[0..len], "\n"))) {
        const code = s.status() catch |err| return s.stop(err);
        if (code >= 200) {
            if (code == 429) s.decoder.retry_after_ms = s.retry_after_ms;
            if (s.decoder.check_overflow and (code == 400 or code == 413 or code == 422)) {
                s.refusal = .empty;
            } else success(code) catch |err| return s.stop(err);
            s.clock.last = os.nowMs(.MONOTONIC);
        }
    }
    return len;
}
fn receive(ptr: [*c]u8, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
    const s: *State = @ptrCast(@alignCast(p.?));
    const len = std.math.mul(usize, size, count) catch return s.stop(error.HttpTransport);
    _ = s.check() catch |err| return s.stop(err);
    if (s.refusal) |*body| {
        if (len > max_refusal - body.items.len) return s.stop(error.HttpStatus);
        body.appendSlice(s.decoder.arena, ptr[0..len]) catch |err| return s.stop(err);
    } else {
        success(s.status() catch |err| return s.stop(err)) catch |err| return s.stop(err);
        s.decoder.feed(ptr[0..len]) catch |err| return s.stop(err);
    }
    if (len != 0) s.clock.last = os.nowMs(.MONOTONIC);
    return len;
}
// Check again after connecting (including a possibly slow TLS handshake), before POST.
fn beforeSend(p: ?*anyopaque, _: [*c]u8, _: [*c]u8, _: c_int, _: c_int) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(p.?));
    s.cancel.check() catch |err| {
        _ = s.stop(err);
        return c.CURL_PREREQFUNC_ABORT;
    };
    s.dispatch.?.check() catch |err| {
        _ = s.stop(err);
        return c.CURL_PREREQFUNC_ABORT;
    };
    return c.CURL_PREREQFUNC_OK;
}
fn progress(p: ?*anyopaque, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(p.?));
    _ = s.check() catch |err| {
        _ = s.stop(err);
        return 1;
    };
    return 0;
}

test "a connection that finished too late must not dispatch the cache refresh" {
    const t = std.testing;
    const Time = struct {
        fn late(_: ?*anyopaque) i64 {
            return 285001;
        }
    };
    var state = State{ .decoder = undefined, .handle = undefined, .clock = undefined, .cancel = &.{}, .dispatch = .{ .clock = .{ .get = Time.late }, .due = 270000, .latest = 285000 } };
    try t.expectEqual(c.CURL_PREREQFUNC_ABORT, beforeSend(&state, null, null, 0, 0));
    try t.expect(state.failure.? == error.CacheDeadlineMissed);
}

test "local transport never accepts a public authority or a credential" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectEqualStrings("http://127.0.0.1:7777/v1/chat/completions", try loopback(a, "http://localhost:7777/v1/"));
    try t.expectError(error.LoopbackOnly, loopback(a, "http://127.0.0.1.example:80/v1"));
    try t.expectError(error.InvalidPort, loopback(a, "http://127.0.0.1:80@example/v1"));
    try t.expectError(error.InvalidBaseUrl, loopback(a, "https://127.0.0.1:80/v1?a"));
    try t.expectError(error.ProviderEndpointConflict, Http.init(a, .openai, "http://127.0.0.1:80/v1", .{}));
    const remote = try Http.init(a, .openai, null, .{});
    try t.expectEqualStrings(official, try remote.endpoint(a));
    var local = try Http.init(a, .local, "http://localhost:8080/v1", .{});
    try t.expectError(error.ProviderMismatch, Http.credential(&local, .{ .provider = "openai", .id = "m" }, &.{}));
    try t.expect(try Http.credential(&local, .{ .id = "m" }, &.{}) == null);
    try t.expectError(error.InvalidOpenAIKey, validateKey("bad\r\nheader"));
}

test "retry-after floors round up and reject ambiguous or excessive waits" {
    const t = std.testing;
    try t.expectEqual(4, retryAfter("0.0031", false, 0).?);
    try t.expectEqual(2, retryAfter("1.2", true, 0).?);
    try t.expectEqual(2000, retryAfter("Thu, 01 Jan 1970 00:00:03 GMT", false, 1000).?);
    for ([_]Bytes{ "-1", "invalid", "inf", "1x", "3601", "" }) |raw| try t.expect(retryAfter(raw, false, 0) == null);
}

test "late cancellation does not hide curl completion or callback failure" {
    const t = std.testing;
    var cancel: os.Cancel = .{};
    var state: State = .{ .cancel = &cancel, .clock = .{ .start = 0, .limits = .{} }, .handle = undefined, .decoder = undefined };
    cancel.stop();
    try t.expect(try state.afterPerform(0) == null);
    try t.expectError(error.Aborted, state.afterPerform(1));
    state.failure = error.IncompleteStream;
    try t.expectError(error.IncompleteStream, state.afterPerform(0));
}

test "headers, idle and overall deadlines are independent; receiving a byte never resets total" {
    const t = std.testing;
    var clock: Clock = .{ .start = 100, .limits = .{ .headers = 70, .idle = 30, .total = 200 } };
    try t.expectEqual(1, try clock.remaining(169));
    try t.expectError(error.HttpHeadersTimeout, clock.remaining(170));
    clock.last = 151;
    try t.expectEqual(1, try clock.remaining(180));
    try t.expectError(error.HttpIdleTimeout, clock.remaining(181));
    clock.last = 295;
    try t.expectError(error.HttpTimeout, clock.remaining(300));
}
