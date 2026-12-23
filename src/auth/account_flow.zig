//! Provider policy around the shared redirect, device and single-exchange lifecycles.
//! Pi ai/src/auth/oauth/{openai-chatgpt,openai-codex,anthropic,google-ai-ultra,github-copilot,
//! openrouter,kimi-coding,meta,xai}.ts
//! (MIT, Earendil Inc.). Client identities and service implementations belong to the host.
const std = @import("std");
const api = @import("../accounts.zig");
const auth = @import("store.zig");
const login = @import("login.zig");
const Bytes = []const u8;
const eq = @import("../providers/replay_common.zig").eq;
const private = @import("key.zig").private;
const Window = api.Window;
const valid = api.validField;

fn permanent(value: Bytes) !auth.Credential {
    if (!valid(value, 4096) or value[0] == '$' or value[0] == '!') return error.InvalidGrant;
    return .{ .api_key = value };
}

fn verifyUrl(url: Bytes, domain: Bytes) !void {
    if (!valid(url, 2048) or std.mem.findAny(u8, url, "\\#") != null) return error.InvalidVerificationUrl;
    const tail = std.mem.cutPrefix(u8, url, "https://") orelse return error.InvalidVerificationUrl;
    const host = tail[0 .. std.mem.findAny(u8, tail, "/?") orelse tail.len];
    if (!std.ascii.eqlIgnoreCase(host, domain)) return error.InvalidVerificationUrl;
}

pub fn checkContext(r: api.Registration, context: auth.OAuth.Context) !void {
    if (!valid(context.client_id, 1024)) return error.MissingClientId;
    if (r.provider != .chatgpt and !eq(context.client_id, r.client_id)) return error.ClientChanged;
    if (context.scope.len == 0 or context.scope.len > 4096) return error.InvalidScope;
    var it = std.mem.tokenizeScalar(u8, context.scope, ' ');
    var direct = false;
    var any = false;
    while (it.next()) |scope| {
        if (!valid(scope, 4096)) return error.InvalidScope;
        any = true;
        if (eq(scope, "chatgpt.tokens.use.direct")) direct = true;
    }
    if (!any or (r.provider == .chatgpt and !direct)) return error.InvalidScope;
    if (context.nonce) |nonce| if (r.provider != .google_ultra or !valid(nonce, 1024)) return error.InvalidNonce;
}

pub const Attempt = struct {
    registration: api.Registration,
    host: api.Host,
    method: api.Method = .browser,
    pool: std.heap.ArenaAllocator = .init(private),
    redirect_uri: ?Bytes = null,
    state: ?Bytes = null,
    issued_client: ?Bytes = null,
    handle: ?Bytes = null,

    fn ask(self: *Attempt, action: api.Action, window: Window) !api.Reply {
        _ = try window.remaining();
        return self.exchange(action, window);
    }
    fn exchange(self: *Attempt, action: api.Action, window: Window) !api.Reply {
        const reply = self.host.exchange(self.host.ctx, self.registration, self.pool.allocator(), action, window) catch |err| {
            _ = try window.remaining();
            return switch (err) {
                error.Aborted, error.LoginTimeout => err,
                else => error.AccountTransportFailed,
            };
        };
        // A confirmed rotation must be persisted even if its response arrived late.
        if (action != .refresh and action != .copilot_issue and action != .meta_issue) _ = try window.remaining();
        return switch (reply) {
            .denied => error.AuthorizationDenied,
            .invalid_grant => error.AccountReauthorizationRequired,
            .status => |status| blk: {
                if (action == .poll and self.registration.provider == .codex and (status == 403 or status == 404)) break :blk .pending;
                if (action == .refresh and self.registration.provider == .kimi_coding) {
                    if (status == 429) break :blk .{ .rate_limited = null };
                    if (status == 401 or status == 403) return error.AccountReauthorizationRequired;
                }
                return error.AuthorizationRejected;
            },
            else => reply,
        };
    }
    fn credential(self: *Attempt, reply: api.Reply, previous: ?auth.OAuth, identity: ?Bytes, nonce: ?Bytes) !auth.OAuth {
        if (reply != .token) return error.InvalidAuthorizationReply;
        const r = self.registration;
        const token = reply.token;
        if (!eq(token.subject, r.account)) return error.AccountChanged;
        if (!valid(token.access, 16384)) return error.InvalidGrant;
        const now = try self.host.now();
        const expires = token.expires_ms orelse if (r.provider == .xai) now +| 3600000 else return error.InvalidExpiry;
        if (expires <= now or expires > std.math.maxInt(i64)) return error.InvalidExpiry;
        const old = if (previous) |v| v.context orelse return error.InvalidGrant else null;
        const client = if (old) |v| v.client_id else if (r.provider == .chatgpt) self.issued_client orelse return error.MissingClientId else r.client_id;
        if (token.client_id) |id| if (!eq(id, client)) return error.ClientChanged;
        const scope = token.scope orelse if (r.provider == .chatgpt) return error.InvalidScope else if (old) |v| v.scope else @tagName(r.provider);
        const context = auth.OAuth.Context{ .client_id = client, .scope = scope, .nonce = token.nonce orelse nonce };
        try checkContext(r, context);
        if (r.provider == .kimi_coding and token.refresh == null) return error.MissingRefresh;
        const refresh = if (r.provider == .copilot or r.provider == .meta)
            identity orelse return error.MissingIdentity
        else
            token.refresh orelse if (previous) |v| v.refresh else return error.MissingRefresh;
        if (!valid(refresh, 16384) or eq(refresh, token.access)) return error.InvalidGrant;
        if (r.provider == .chatgpt and previous != null and eq(refresh, previous.?.refresh)) return error.RefreshNotRotated;
        return .{ .access = token.access, .refresh = refresh, .expires = expires, .context = context };
    }
    pub fn acquire(ctx: *anyopaque, id: auth.Provider, cancel: *const api.Cancel) !auth.Credential {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        if (self.registration.provider.storeId() != id) return error.ProviderMismatch;
        try cancel.check();
        switch (self.method) {
            .browser, .manual, .either => {
                const callback = login.Redirect{
                    .ctx = self,
                    .mode = switch (self.method) {
                        .manual => .manual,
                        .either => .either,
                        else => .browser,
                    },
                    .port = self.registration.redirect_port,
                    .notify = notify,
                    .issued_client = if (self.registration.provider == .chatgpt) issuedClient else null,
                    .complete = complete,
                };
                return callback.run(cancel);
            },
            .device => return self.device(cancel),
            .api_key => {
                const key = try self.ask(.api_key, try Window.start(self.host.clock, cancel, 300000));
                if (key != .api_key) return error.InvalidGrant;
                return permanent(key.api_key);
            },
        }
    }
    fn notify(ctx: *anyopaque, uri: Bytes, state: Bytes, window: Window) !void {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        if (self.redirect_uri != null) return error.LoginAlreadyStarted;
        self.redirect_uri = try self.pool.allocator().dupe(u8, uri);
        self.state = try self.pool.allocator().dupe(u8, state);
        if (try self.ask(.{ .authorize = .{ .method = self.method, .uri = uri, .state = state } }, window) != .ready) return error.InvalidAuthorizationReply;
        if (self.registration.provider == .google_ultra and try self.ask(.terms, window) != .ready) return error.TermsNotShown;
    }
    fn issuedClient(ctx: *anyopaque, client: Bytes) !void {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        if (!valid(client, 1024) or self.issued_client != null) return error.InvalidClientId;
        self.issued_client = try self.pool.allocator().dupe(u8, client);
    }
    fn complete(ctx: *anyopaque, uri: Bytes, code: Bytes, window: Window) !auth.Credential {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        const state = self.state orelse return error.UnexpectedCallback;
        if (!eq(uri, self.redirect_uri orelse return error.UnexpectedCallback)) return error.UnexpectedCallback;
        self.state = null;
        const client = if (self.registration.provider == .chatgpt) self.issued_client orelse return error.MissingClientId else self.registration.client_id;
        const reply = try self.ask(.{ .code = .{ .method = self.method, .uri = uri, .code = code, .state = state, .client_id = client } }, window);
        if (self.registration.provider == .openrouter) {
            if (reply != .issued_key) return error.MissingIssuedKey;
            if (!eq(reply.issued_key.subject, self.registration.account)) return error.AccountChanged;
            return permanent(reply.issued_key.value);
        }
        return .{ .oauth = try self.credential(reply, null, null, null) };
    }
    fn device(self: *Attempt, cancel: *const api.Cancel) !auth.Credential {
        const initial = try Window.start(self.host.clock, cancel, 900000);
        const start = try self.ask(.device_start, initial);
        if (start != .challenge) return error.InvalidAuthorizationReply;
        const challenge = start.challenge;
        const url = challenge.verification_uri;
        try verifyUrl(url, self.registration.domain);
        const full = challenge.verification_uri_complete;
        if (full) |link| try verifyUrl(link, self.registration.domain);
        if (!valid(challenge.user_code, 256) or !valid(challenge.handle, 4096)) return error.InvalidDeviceChallenge;
        self.handle = challenge.handle;
        var window = initial;
        window.deadline = @min(initial.deadline, self.host.clock.now() +| challenge.lifetime_ms);
        if (try self.ask(.{ .device_notice = .{ .verification_uri = url, .verification_uri_complete = full, .user_code = challenge.user_code } }, window) != .ready) return error.InvalidAuthorizationReply;
        const polling = login.Device{
            .ctx = self,
            .poll = poll,
            .expires_ms = try window.remaining(),
            .interval_ms = if (challenge.interval_ms == 0) null else challenge.interval_ms,
        };
        return polling.runWithin(window);
    }
    fn poll(ctx: *anyopaque, window: Window) !login.Device.Result {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        const reply = try self.ask(.{ .poll = self.handle orelse return error.InvalidDeviceChallenge }, window);
        switch (reply) {
            .pending => return .pending,
            .slow_down => |ms| return .{ .slow_down = ms },
            .token => {
                const provider = self.registration.provider;
                if (provider != .kimi_coding and provider != .xai) return error.InvalidAuthorizationReply;
                self.handle = null;
                return .{ .complete = .{ .oauth = try self.credential(reply, null, null, null) } };
            },
            .meta_identity => |identity| {
                if (self.registration.provider != .meta or !valid(identity, 16384)) return error.InvalidAuthorizationReply;
                self.handle = null;
                return .{ .complete = .{ .oauth = try self.issueMeta(identity, null, window) } };
            },
            .approved => |code| {
                if (self.registration.provider != .codex or !valid(code, 4096)) return error.InvalidAuthorizationReply;
                self.handle = null;
                const issued = try self.ask(.{ .device_exchange = code }, window);
                return .{ .complete = .{ .oauth = try self.credential(issued, null, null, null) } };
            },
            .github_identity => |identity| {
                if (self.registration.provider != .copilot or !valid(identity, 16384)) return error.InvalidAuthorizationReply;
                self.handle = null;
                const issued = try self.ask(.{ .copilot_issue = identity }, window);
                return .{ .complete = .{ .oauth = try self.credential(issued, null, identity, null) } };
            },
            else => return error.InvalidAuthorizationReply,
        }
    }
    fn issueMeta(self: *Attempt, identity: Bytes, previous: ?auth.OAuth, window: Window) !auth.OAuth {
        const reply = try self.ask(.{ .meta_issue = identity }, window);
        if (reply == .setup_required or (reply == .token and reply.token.access.len == 0)) {
            // The host owns the trusted setup link. Never print a server-provided error body.
            _ = self.ask(.meta_setup_notice, window) catch return error.MetaSetupRequired;
            return error.MetaSetupRequired;
        }
        return self.credential(reply, previous, identity, null);
    }
    pub fn rotate(ctx: *anyopaque, previous: auth.OAuth) !auth.OAuth {
        const self: *Attempt = @ptrCast(@alignCast(ctx));
        const r = self.registration;
        const info = previous.context orelse return error.InvalidGrant;
        try checkContext(r, info);
        // The store has armed its one-use intent. Shutdown now drains rather than cancels.
        const window = try Window.start(self.host.clock, &.{}, 60000);
        if (r.provider == .meta) return self.issueMeta(previous.refresh, previous, window);
        if (r.provider == .copilot) {
            const reply = try self.ask(.{ .copilot_issue = previous.refresh }, window);
            return self.credential(reply, previous, previous.refresh, null);
        }
        var nonce = info.nonce;
        var retried_nonce = false;
        var retried_limit = false;
        var server_ms: ?u64 = null;
        while (true) {
            // Until a second request is actually handed to the host the throttle is definitive.
            _ = window.remaining() catch |err| return if (retried_limit) error.AccountRateLimited else err;
            const reply = try self.exchange(.{ .refresh = .{
                .client_id = info.client_id,
                .refresh = previous.refresh,
                .nonce = nonce,
                .server_ms = server_ms,
            } }, window);
            switch (reply) {
                .rate_limited => |delay| {
                    if (r.provider != .kimi_coding or retried_limit) return error.AccountRateLimited;
                    retried_limit = true;
                    const wait = @max(delay orelse 1000, 1000);
                    if (wait >= (window.remaining() catch return error.AccountRateLimited)) return error.AccountRateLimited;
                    window.wait(wait) catch return error.AccountRateLimited;
                },
                .nonce_required => |value| {
                    if (r.provider != .google_ultra or retried_nonce or !valid(value, 1024)) return error.InvalidNonce;
                    retried_nonce = true;
                    nonce = value;
                },
                .clock_rejected => |ms| {
                    if (r.provider != .google_ultra or server_ms != null or ms == 0 or ms > std.math.maxInt(i64)) return error.InvalidServerClock;
                    server_ms = ms;
                },
                else => return self.credential(reply, previous, null, nonce),
            }
        }
    }
};

const Browser = struct {
    calls: usize = 0,
    terms: bool = false,
    refreshes: usize = 0,
    repeat_clock: bool = false,
    const direct = "chatgpt.tokens.use.direct";
    const uri = "http://127.0.0.1:1234/callback";

    fn attempt(self: *Browser, provider: api.Provider) Attempt {
        return .{
            .registration = .{ .provider = provider, .account = "fixture", .client_id = "app", .models = &.{} },
            .host = .{ .ctx = self, .exchange = exchange, .send = unexpected, .wall_ms = wall },
        };
    }
    fn unexpected(_: *anyopaque, _: api.Registration, _: api.Grant, _: *const api.Cancel) !void {
        return error.UnexpectedDispatch;
    }
    fn wall(_: *anyopaque) i64 {
        return 100;
    }
    fn exchange(ctx: *anyopaque, r: api.Registration, _: std.mem.Allocator, action: api.Action, _: Window) !api.Reply {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const client = if (r.provider == .chatgpt) @as(Bytes, "issued") else "app";
        switch (action) {
            .authorize => |v| {
                if (self.calls != 1 or !eq(v.uri, uri)) return error.WrongOrder;
                return .ready;
            },
            .terms => {
                if (self.calls != 2 or r.provider != .google_ultra) return error.WrongOrder;
                self.terms = true;
                return .ready;
            },
            .code => |v| {
                if (!eq(v.state, "current") or !eq(v.uri, uri) or !eq(v.client_id, client)) return error.WrongCallback;
                if (r.provider == .openrouter) {
                    if (eq(v.code, "deny")) return .denied;
                    if (eq(v.code, "empty")) return .ready;
                    return .{ .issued_key = .{ .subject = r.account, .value = "synthetic-issued" } };
                }
                if (r.provider == .google_ultra and !self.terms) return error.WrongOrder;
                if (r.provider == .anthropic and v.method != .manual) return error.WrongMethod;
                return .{ .token = .{ .subject = r.account, .access = "synthetic-a", .refresh = "synthetic-one", .scope = direct, .expires_ms = 200 } };
            },
            .refresh => |v| {
                self.refreshes += 1;
                if (!eq(v.client_id, client) or !eq(v.refresh, "synthetic-one")) return error.WrongRefresh;
                if (r.provider == .google_ultra) {
                    if (self.repeat_clock) return .{ .clock_rejected = 1234 };
                    if (v.nonce == null) return .{ .nonce_required = "fixture-nonce" };
                    if (v.server_ms == null) return .{ .clock_rejected = 1234 };
                }
                return .{ .token = .{ .subject = r.account, .access = "synthetic-b", .refresh = "synthetic-two", .scope = "replacement " ++ direct, .expires_ms = 400 } };
            },
            else => return error.UnexpectedAction,
        }
    }
};

test "redirect method and URI stay bound, Ultra notice precedes exchange and retries are bounded" {
    const t = std.testing;
    for ([_]api.Provider{ .chatgpt, .codex, .anthropic, .google_ultra }) |provider| {
        var browser = Browser{};
        var task = browser.attempt(provider);
        defer task.pool.deinit();
        if (provider == .anthropic) task.method = .manual;
        const window = try Window.start(.{}, &.{}, 30000);
        try Attempt.notify(&task, Browser.uri, "current", window);
        try t.expectError(error.UnexpectedCallback, Attempt.complete(&task, "http://127.0.0.1:1235/callback", "code", window));
        if (provider == .chatgpt) try Attempt.issuedClient(&task, "issued");
        const first = try Attempt.complete(&task, Browser.uri, "code", window);
        try t.expectError(error.UnexpectedCallback, Attempt.complete(&task, Browser.uri, "code", window));
        const next = try Attempt.rotate(&task, first.oauth);
        try t.expect(eq(next.refresh, "synthetic-two") and eq(next.context.?.scope, "replacement " ++ Browser.direct));
        if (provider == .google_ultra) {
            try t.expect(browser.terms and browser.refreshes == 3 and eq(next.context.?.nonce.?, "fixture-nonce"));
            browser.repeat_clock = true;
            try t.expectError(error.InvalidServerClock, Attempt.rotate(&task, first.oauth));
            try t.expectEqual(5, browser.refreshes);
        } else try t.expectEqual(1, browser.refreshes);
    }
}

test "OpenRouter browser and manual claims share one exchange even on failure or cancellation" {
    const t = std.testing;
    for ([_]Bytes{ "browser", "manual", "deny", "empty", "cancel" }) |winner| {
        var browser = Browser{};
        var task = browser.attempt(.openrouter);
        task.method = .either;
        defer task.pool.deinit();
        var cancel = api.Cancel{};
        const window = try Window.start(.{}, &cancel, 30000);
        try Attempt.notify(&task, Browser.uri, "current", window);
        if (eq(winner, "cancel")) cancel.stop();
        const result = Attempt.complete(&task, Browser.uri, winner, window);
        if (cancel.stopped()) {
            try t.expectError(error.Aborted, result);
        } else if (eq(winner, "deny")) {
            try t.expectError(error.AuthorizationDenied, result);
        } else if (eq(winner, "empty")) {
            try t.expectError(error.MissingIssuedKey, result);
        } else try t.expect((try result) == .api_key);
        try t.expectError(error.UnexpectedCallback, Attempt.complete(&task, Browser.uri, "late", window));
        try t.expectEqual(if (cancel.stopped()) @as(usize, 1) else 2, browser.calls);
    }
}

test "a ChatGPT grant requires the issued ID, direct-use scope and successor refresh" {
    const t = std.testing;
    var browser = Browser{};
    var task = browser.attempt(.chatgpt);
    defer task.pool.deinit();
    const window = try Window.start(.{}, &.{}, 30000);
    try Attempt.notify(&task, Browser.uri, "current", window);
    try t.expectError(error.MissingClientId, Attempt.complete(&task, Browser.uri, "code", window));
    try t.expectEqual(1, browser.calls);
    try Attempt.issuedClient(&task, "issued");
    var reply = api.Reply{ .token = .{ .subject = "fixture", .access = "synthetic-a", .refresh = "synthetic-one", .expires_ms = 200, .scope = "other" } };
    try t.expectError(error.InvalidScope, task.credential(reply, null, null, null));
    reply.token.scope = Browser.direct;
    const first = try task.credential(reply, null, null, null);
    try t.expectError(error.RefreshNotRotated, task.credential(reply, first, null, null));
    reply.token.scope = "other";
    try t.expectError(error.InvalidScope, task.credential(reply, first, null, null));
}
