//! Synthetic host responses and temporary stores only; no desktop or network interaction.
const std = @import("std");
const t = std.testing;
const api = @import("../accounts.zig");
const temp = @import("../store/fixture.zig");
const Bytes = []const u8;
const eq = @import("../providers/replay_common.zig").eq;

fn registration(provider: api.Provider) api.Registration {
    return .{
        .enabled = true,
        .provider = provider,
        .account = "fixture",
        .client_id = if (provider == .anthropic_key or provider == .openrouter_key) "" else "host-app",
        .device_id = if (provider == .chatgpt) "00000000-0000-4000-8000-000000000001" else "",
        .domain = switch (provider) {
            .codex, .copilot, .kimi_coding, .xai, .meta => "identity.invalid",
            else => "",
        },
        .models = &.{"allowed"},
    };
}

const Fake = struct {
    elapsed: i64 = 0,
    wall: i64 = 100,
    starts: usize = 0,
    polls: usize = 0,
    issued: usize = 0,
    sends: usize = 0,
    notices: usize = 0,
    syncs: usize = 0,
    fail_sync: bool = false,
    mode: enum { normal, pending, deny, timeout, cancel, bad_exchange, bad_domain, throttle, busy, suspended, invalid_grant, lost, missing_key, bad_complete } = .normal,
    setup: usize = 0,
    stop: ?*api.Cancel = null,

    fn host(self: *Fake) api.Host {
        return .{ .ctx = self, .exchange = exchange, .send = send, .sync_local = syncLocal, .clock = .{ .ctx = self, .get = now, .sleep = sleep }, .wall_ms = wallMs };
    }
    fn now(ctx: ?*anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.elapsed;
    }
    fn wallMs(ctx: *anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.wall;
    }
    fn sleep(ctx: ?*anyopaque, ms: u32) !void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.elapsed += ms;
        if (self.mode == .suspended) self.elapsed += 60000;
        if (self.mode == .cancel) self.stop.?.stop();
    }
    fn syncLocal(ctx: *anyopaque, _: api.Registration, _: bool, _: *const api.Cancel) !void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.syncs += 1;
        if (self.fail_sync) return error.NotReady;
    }
    fn exchange(ctx: *anyopaque, r: api.Registration, _: std.mem.Allocator, action: api.Action, _: api.Window) !api.Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        switch (action) {
            .api_key => return .{ .api_key = "synthetic-literal" },
            .device_start => {
                self.starts += 1;
                return .{ .challenge = .{
                    .verification_uri = if (self.mode == .bad_domain) "https://identity.invalid.example/verify" else "https://identity.invalid/verify",
                    .verification_uri_complete = if (r.provider == .xai) (if (self.mode == .bad_complete) "http://identity.invalid/complete" else "https://identity.invalid/complete") else null,
                    .interval_ms = if (r.provider == .xai) 0 else null,
                    .user_code = "synthetic",
                    .handle = "fixture",
                    .lifetime_ms = if (self.mode == .timeout) 1000 else 40000,
                } };
            },
            .device_notice => |notice| {
                if (r.provider == .xai and (!eq(notice.preferred(), "https://identity.invalid/complete") or !eq(notice.verification_uri, "https://identity.invalid/verify"))) return error.WrongVerificationLink;
                self.notices += 1;
                return .ready;
            },
            .poll => {
                self.polls += 1;
                if (self.elapsed < 5000) return error.EarlyPoll;
                if (self.mode == .deny) return .denied;
                if (self.mode == .pending) {
                    if (self.polls == 1) return .{ .slow_down = null };
                    if (self.polls == 2 and self.elapsed < 15000) return error.EarlyPoll;
                    if (r.provider == .codex and self.polls < 4) return .{ .status = if (self.polls == 2) 403 else 404 };
                }
                return switch (r.provider) {
                    .copilot => .{ .github_identity = "synthetic-identity" },
                    .meta => .{ .meta_identity = "synthetic-identity" },
                    .kimi_coding, .xai => .{ .token = .{ .subject = r.account, .access = "synthetic-access", .refresh = "synthetic-first", .expires_ms = 200 } },
                    else => .{ .approved = "fixture-code" },
                };
            },
            .meta_setup_notice => {
                self.setup += 1;
                return .ready;
            },
            .device_exchange, .refresh, .copilot_issue, .meta_issue => {
                self.issued += 1;
                if (self.mode == .bad_exchange) return .{ .status = 403 };
                if (action == .copilot_issue and !eq(action.copilot_issue, "synthetic-identity")) return error.WrongIdentity;
                if (action == .meta_issue) {
                    if (!eq(action.meta_issue, "synthetic-identity")) return error.WrongIdentity;
                    if (self.mode == .missing_key) return .setup_required;
                }
                if (action == .refresh) {
                    if (self.mode == .invalid_grant) return .invalid_grant;
                    if (self.mode == .lost) return error.TransportLost;
                    if (self.mode == .busy or self.mode == .suspended or (self.mode == .throttle and self.issued == 1)) return .{ .status = 429 };
                    if (r.provider == .xai) {
                        if (!eq(action.refresh.refresh, "synthetic-first")) return error.WrongRefresh;
                        return .{ .token = .{ .subject = r.account, .access = "synthetic-access" } };
                    }
                }
                return .{ .token = .{
                    .subject = r.account,
                    .access = "synthetic-access",
                    .refresh = if (r.provider == .copilot or r.provider == .meta) null else if (self.issued == 1 and r.provider == .codex) "synthetic-first" else "synthetic-next",
                    .expires_ms = @intCast(self.wall + 100),
                } };
            },
            else => return error.UnexpectedAction,
        }
    }
    fn send(ctx: *anyopaque, r: api.Registration, grant: api.Grant, _: *const api.Cancel) !void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.sends += 1;
        if (r.provider == .meta) {
            try t.expect(grant.scheme == .api_key and eq(grant.value, "synthetic-access"));
        } else if (grant.scheme == .api_key) {
            try t.expect(eq(grant.value, "synthetic-literal"));
        } else try t.expect(eq(grant.value, "synthetic-access"));
        if (grant.target.route == .copilot_catalog) return error.CatalogRateLimited;
    }
};

test "disabled providers, invalid registration and wrong methods cause no authorization" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var f = Fake{};
    for (std.enums.values(api.Provider)) |provider| {
        var r = registration(provider);
        r.enabled = false;
        try t.expectError(error.AccountDisabled, api.Account.open(path, r, f.host()));
        r.enabled = true;
        if (provider != .anthropic_key and provider != .openrouter_key) {
            r.client_id = "";
            try t.expectError(error.MissingClientId, api.Account.open(path, r, f.host()));
        }
        const account = try api.Account.open(path, registration(provider), f.host());
        defer account.deinit();
        var cancel = api.Cancel{};
        const receipt = account.login(if (provider == .anthropic_key or provider == .openrouter_key) .browser else .api_key, &cancel);
        try t.expectEqual(error.UnsupportedLoginMethod, receipt.not_started);
        cancel.stop();
        try t.expect(account.logout(&cancel) == .not_started);
    }
    var missing = registration(.chatgpt);
    missing.device_id = "";
    try t.expectError(error.MissingDeviceId, api.Account.open(path, missing, f.host()));
    try t.expect(f.starts == 0 and f.sends == 0 and f.syncs == 0);
}

test "device delay, slowdown and pending stay inside polling; expiration rotates exactly once" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    for ([_]api.Provider{ .codex, .copilot }) |provider| {
        var f = Fake{ .mode = .pending, .fail_sync = true };
        const account = try api.Account.open(path, registration(provider), f.host());
        defer account.deinit();
        var cancel = api.Cancel{};
        const target = api.Target{ .route = if (provider == .codex) .codex_responses else .copilot_chat, .model = "allowed" };
        const login = account.login(.device, &cancel);
        try t.expect(login == .unsynchronized and login.unsynchronized.storage == .committed);
        try t.expect(f.issued == 1 and f.elapsed == (if (provider == .codex) @as(i64, 35000) else 15000));
        f.fail_sync = false;
        try t.expect((try account.resync(&cancel)).configured);
        try t.expectError(error.WrongAccountRoute, account.dispatch(.{ .route = .chatgpt_responses, .model = "allowed" }, &cancel));
        if (provider == .copilot) {
            try t.expectError(error.CatalogRateLimited, account.dispatch(.{ .route = .copilot_catalog }, &cancel));
            try t.expect(f.sends == 1 and f.issued == 1);
        }
        try account.dispatch(target, &cancel);
        f.wall = 200;
        try t.expectError(error.AccountExpired, account.dispatch(target, &cancel));
        try t.expectEqual(.committed, account.renew(&cancel).synchronized);
        try t.expectEqual(.unchanged, account.renew(&cancel).synchronized);
        try t.expect(f.issued == 2 and f.starts == 1);
        try account.dispatch(target, &cancel);
        try t.expectEqual(.committed, account.logout(&cancel).synchronized);
        try t.expectError(error.AccountNotLoggedIn, account.dispatch(target, &cancel));
    }
}

test "denial, expiry, cancellation, wrong enterprise URL and exchange rejection do not commit" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    for ([_]@FieldType(Fake, "mode"){ .deny, .timeout, .cancel, .bad_exchange, .bad_domain }) |mode| {
        var cancel = api.Cancel{};
        var f = Fake{ .mode = mode, .stop = &cancel };
        const account = try api.Account.open(path, registration(if (mode == .bad_domain) .copilot else .codex), f.host());
        defer account.deinit();
        const receipt = account.login(.device, &cancel);
        const expected: anyerror = switch (mode) {
            .deny => error.AuthorizationDenied,
            .timeout => error.LoginTimeout,
            .cancel => error.Aborted,
            .bad_exchange => error.AuthorizationRejected,
            .bad_domain => error.InvalidVerificationUrl,
            else => unreachable,
        };
        try t.expectEqual(expected, receipt.not_committed);
        try t.expect(f.polls <= 1 and f.syncs == 0);
        if (mode == .bad_domain) try t.expectEqual(0, f.notices);
        if (mode == .cancel or mode == .timeout) try t.expectEqual(0, f.polls);
    }
}

test "Kimi retries a definite throttle only; invalid or indeterminate exchanges fence renewal" {
    for ([_]@FieldType(Fake, "mode"){ .throttle, .busy, .suspended, .invalid_grant, .lost }) |mode| {
        const path = try temp.directory();
        defer temp.cleanup(path);
        var cancel = api.Cancel{};
        var f = Fake{ .mode = .pending };
        const account = try api.Account.open(path, registration(.kimi_coding), f.host());
        defer account.deinit();
        try t.expect(account.login(.device, &cancel) == .synchronized);
        try t.expect(f.elapsed == 15000 and f.polls == 2);
        f.wall = 200;
        f.mode = mode;
        const receipt = account.renew(&cancel);
        switch (mode) {
            .throttle => {
                try t.expect(receipt == .synchronized and f.issued == 2 and f.elapsed == 16000);
                try account.dispatch(.{ .route = .kimi_coding, .model = "allowed" }, &cancel);
            },
            .busy, .suspended => {
                try t.expect(receipt == .not_committed and receipt.not_committed == error.AccountRateLimited);
                try t.expectEqual(if (mode == .busy) @as(usize, 2) else 1, f.issued);
                f.mode = .normal;
                try t.expect(account.renew(&cancel) == .synchronized);
            },
            else => {
                try t.expect(receipt == .rotation_unsaved);
                try t.expectEqual(if (mode == .lost) @as(anyerror, error.RotationOutcomeUnknown) else error.AccountReauthorizationRequired, receipt.rotation_unsaved);
                try t.expect(account.renew(&cancel) == .review_required and f.issued == 1);
            },
        }
    }
}

test "Meta never sends the device identity and missing model keys require setup" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cancel = api.Cancel{};
    var f = Fake{ .mode = .missing_key };
    const account = try api.Account.open(path, registration(.meta), f.host());
    defer account.deinit();
    const target = api.Target{ .route = .meta_model, .model = "allowed" };
    try t.expectEqual(error.MetaSetupRequired, account.login(.device, &cancel).not_committed);
    try t.expectError(error.AccountNotLoggedIn, account.dispatch(target, &cancel));
    try t.expect(f.setup == 1 and f.syncs == 0 and f.issued == 1);
    f.mode = .normal;
    try t.expect(account.login(.device, &cancel) == .synchronized);
    try account.dispatch(target, &cancel);
    f.wall = 200;
    try t.expectError(error.AccountExpired, account.dispatch(target, &cancel));
    f.mode = .missing_key;
    try t.expectEqual(error.MetaSetupRequired, account.renew(&cancel).not_committed);
    f.mode = .normal;
    try t.expectEqual(.committed, account.renew(&cancel).synchronized);
    try account.dispatch(target, &cancel);
    try t.expect(f.issued == 4 and f.sends == 2 and f.starts == 2 and f.setup == 2);
}

test "xAI validates both links, waits before polling and keeps an omitted refresh value" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var f = Fake{ .mode = .bad_complete };
    const account = try api.Account.open(path, registration(.xai), f.host());
    defer account.deinit();
    var cancel = api.Cancel{};
    try t.expectEqual(error.InvalidVerificationUrl, account.login(.device, &cancel).not_committed);
    f.mode = .cancel;
    var stopped = api.Cancel{};
    f.stop = &stopped;
    try t.expectEqual(error.Aborted, account.login(.device, &stopped).not_committed);
    try t.expect(f.polls == 0 and f.notices == 1);
    f.mode = .pending;
    f.elapsed = 0;
    try t.expect(account.login(.device, &cancel) == .synchronized);
    try t.expectEqual(15000, f.elapsed);
    f.wall = 200;
    try t.expectEqual(.committed, account.renew(&cancel).synchronized);
    f.wall += 3599999;
    try t.expectEqual(.unchanged, account.renew(&cancel).synchronized);
    f.wall += 1;
    try t.expectEqual(.committed, account.renew(&cancel).synchronized);
    try t.expectEqual(2, f.issued);
    f.wall += 3600000;
    f.mode = .invalid_grant;
    try t.expectEqual(error.AccountReauthorizationRequired, account.renew(&cancel).rotation_unsaved);
    try t.expect(account.renew(&cancel) == .review_required and f.starts == 3);
}

test "logout is confined to the account, registration and provider" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var f = Fake{};
    var cancel = api.Cancel{};
    const primary = try api.Account.open(path, registration(.anthropic_key), f.host());
    defer primary.deinit();
    try t.expect(primary.login(.api_key, &cancel) == .synchronized);
    try t.expectEqual(error.NotRefreshable, primary.renew(&cancel).not_started);
    var second = registration(.anthropic_key);
    second.account = "second";
    const other = try api.Account.open(path, second, f.host());
    defer other.deinit();
    try t.expect(other.login(.api_key, &cancel) == .synchronized);
    try t.expect(primary.logout(&cancel) == .synchronized);
    try other.dispatch(.{ .route = .anthropic_messages, .model = "allowed" }, &cancel);
    try t.expectError(error.ModelNotAvailable, other.dispatch(.{ .route = .anthropic_messages, .model = "other" }, &cancel));
    other.close();
    try t.expectEqual(error.RuntimeClosed, other.logout(&cancel).not_started);
}

test "Copilot public and enterprise stores stay separate; failed renewal cannot be replayed" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var f = Fake{};
    var cancel = api.Cancel{};
    const enterprise = try api.Account.open(path, registration(.copilot), f.host());
    defer enterprise.deinit();
    try t.expect(enterprise.login(.device, &cancel) == .synchronized);
    var public = registration(.copilot);
    public.domain = "github.com";
    const other = try api.Account.open(path, public, f.host());
    defer other.deinit();
    try t.expectEqual(.unchanged, other.logout(&cancel).synchronized);
    try enterprise.dispatch(.{ .route = .copilot_chat, .model = "allowed" }, &cancel);
    f.wall = 250;
    f.mode = .bad_exchange;
    try t.expect(enterprise.renew(&cancel) == .rotation_unsaved);
    try t.expect(enterprise.renew(&cancel) == .review_required);
    try t.expect(f.issued == 2 and f.sends == 1);
    try t.expectError(error.RotationNeedsReview, enterprise.dispatch(.{ .route = .copilot_catalog }, &cancel));
}
