//! Opt-in, host-registered account adapters. No built-in registrations, endpoints or ambient login.
const std = @import("std");
const auth = @import("auth/store.zig");
const sync = @import("auth/runtime.zig");
const keys = @import("auth/key.zig");
const flow = @import("auth/account_flow.zig");
const dirs = @import("store/directory.zig");
const tree = @import("platform/path.zig");
const os = @import("platform.zig");
const Bytes = []const u8;
const private = keys.private;
const eq = @import("providers/replay_common.zig").eq;
pub const Receipt = sync.Receipt;
pub const Cancel = os.Cancel;
pub const Clock = @import("runtime.zig").Clock;
pub const Window = @import("auth/login.zig").Window;
pub const Method = enum { browser, manual, either, device, api_key };
pub const Route = enum {
    chatgpt_responses,
    codex_responses,
    anthropic_messages,
    google_ultra,
    copilot_chat,
    copilot_classifier,
    copilot_catalog,
    openrouter_chat,
    openrouter_images,
    openrouter_catalog,
    kimi_coding,
    meta_model,
    xai,
};
pub const Provider = enum {
    chatgpt,
    codex,
    anthropic,
    anthropic_key,
    google_ultra,
    copilot,
    openrouter,
    openrouter_key,
    kimi_coding,
    meta,
    xai,

    pub fn storeId(self: Provider) auth.Provider {
        return switch (self) {
            .chatgpt, .codex => .openai,
            .anthropic, .anthropic_key => .anthropic,
            .google_ultra => .google,
            .copilot => .@"github-copilot",
            .openrouter, .openrouter_key => .openrouter,
            .kimi_coding => .@"kimi-coding",
            .meta => .meta,
            .xai => .xai,
        };
    }
    fn allows(self: Provider, route: Route) bool {
        return switch (self) {
            .chatgpt => route == .chatgpt_responses,
            .codex => route == .codex_responses,
            .anthropic, .anthropic_key => route == .anthropic_messages,
            .google_ultra => route == .google_ultra,
            .copilot => route == .copilot_chat or route == .copilot_classifier or route == .copilot_catalog,
            .openrouter, .openrouter_key => route == .openrouter_chat or route == .openrouter_images or route == .openrouter_catalog,
            .kimi_coding => route == .kimi_coding,
            .meta => route == .meta_model,
            .xai => route == .xai,
        };
    }
    fn supports(self: Provider, method: Method) bool {
        return switch (self) {
            .chatgpt, .google_ultra => method == .browser,
            .codex => method == .browser or method == .device,
            .anthropic => method == .browser or method == .manual,
            .anthropic_key, .openrouter_key => method == .api_key,
            .openrouter => method == .browser or method == .manual or method == .either,
            .copilot, .kimi_coding, .meta, .xai => method == .device,
        };
    }
    fn storedKind(self: Provider) auth.Kind {
        return if (self.supports(.api_key) or self == .openrouter) .api_key else .oauth;
    }
};

pub fn validField(s: Bytes, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    for (s) |ch| if (ch < 33 or ch > 126) return false;
    return true;
}
fn validDomain(domain: Bytes) bool {
    if (domain.len > 253 or std.mem.findScalar(u8, domain, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    }
    return true;
}

/// Supplied by a trusted application, never from a model, workspace or imported credential.
pub const Registration = struct {
    enabled: bool = false,
    provider: Provider,
    account: Bytes,
    client_id: Bytes = "",
    device_id: Bytes = "",
    domain: Bytes = "",
    redirect_port: u16 = 0,
    models: []const Bytes,

    fn check(self: Registration) !void {
        if (!self.enabled) return error.AccountDisabled;
        if (!validField(self.account, 512)) return error.InvalidAccount;
        if (!self.provider.supports(.api_key) and !validField(self.client_id, 1024)) return error.MissingClientId;
        if (self.provider == .chatgpt) {
            if (self.device_id.len == 0) return error.MissingDeviceId;
            if (self.device_id.len != 36) return error.InvalidDeviceId;
            for (self.device_id, 0..) |ch, i| switch (i) {
                8, 13, 18, 23 => if (ch != '-') return error.InvalidDeviceId,
                else => if (!std.ascii.isHex(ch)) return error.InvalidDeviceId,
            };
        }
        if (self.provider != .chatgpt and self.device_id.len != 0) return error.InvalidRegistration;
        if (self.provider.supports(.api_key) and self.client_id.len != 0) return error.InvalidRegistration;
        if (self.provider.supports(.device)) {
            if (!validDomain(self.domain)) return error.InvalidVerificationDomain;
        } else if (self.domain.len != 0) return error.InvalidRegistration;
        if (self.models.len > 4096) return error.InvalidModelList;
        for (self.models) |model| if (!validField(model, 4096)) return error.InvalidModelList;
    }
    fn owned(self: Registration, a: std.mem.Allocator) !Registration {
        var result = self;
        inline for (.{ "account", "client_id", "domain" }) |field| @field(result, field) = try a.dupe(u8, @field(self, field));
        result.device_id = try std.ascii.allocLowerString(a, self.device_id);
        const models = try a.alloc(Bytes, self.models.len);
        for (models, self.models) |*dest, model| dest.* = try a.dupe(u8, model);
        result.models = models;
        return result;
    }
    fn location(self: Registration, a: std.mem.Allocator, root: Bytes) !dirs.Location {
        if (!std.fs.path.isAbsolute(root) or root.len >= std.posix.PATH_MAX or std.mem.findScalar(u8, root, 0) != null) return error.InvalidAgentDir;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Bytes{ @tagName(self.provider), self.account, self.client_id, self.device_id, self.domain }) |part| {
            hash.update(part);
            hash.update("\x00");
        }
        const bucket = std.fmt.bytesToHex(hash.finalResult(), .lower);
        const name = try std.fs.path.join(a, &.{ root, tree.account_prefix ++ bucket });
        if (name.len >= std.posix.PATH_MAX) return error.InvalidAgentDir;
        return .{ .name = name };
    }
};

pub const Token = struct {
    subject: Bytes,
    access: Bytes,
    refresh: ?Bytes = null,
    expires_ms: ?u64 = null,
    client_id: ?Bytes = null,
    scope: ?Bytes = null,
    nonce: ?Bytes = null,
    pub fn jsonStringify(_: Token, _: *std.json.Stringify) !void {
        @compileError("Account credentials cannot be serialized");
    }
};
pub const Challenge = struct {
    verification_uri: Bytes,
    verification_uri_complete: ?Bytes = null,
    user_code: Bytes,
    handle: Bytes,
    lifetime_ms: u32,
    interval_ms: ?u32 = null,
    pub fn jsonStringify(_: Challenge, _: *std.json.Stringify) !void {
        @compileError("Device challenges are private");
    }
};
pub const Action = union(enum) {
    authorize: struct { method: Method, uri: Bytes, state: Bytes },
    terms,
    code: struct { method: Method, uri: Bytes, code: Bytes, state: Bytes, client_id: Bytes },
    device_start,
    device_notice: struct {
        verification_uri: Bytes,
        verification_uri_complete: ?Bytes = null,
        user_code: Bytes,
        pub fn preferred(self: @This()) Bytes {
            return self.verification_uri_complete orelse self.verification_uri;
        }
    },
    poll: Bytes,
    device_exchange: Bytes,
    copilot_issue: Bytes,
    meta_issue: Bytes,
    meta_setup_notice,
    api_key,
    refresh: struct { client_id: Bytes, refresh: Bytes, nonce: ?Bytes = null, server_ms: ?u64 = null },
    pub fn jsonStringify(_: Action, _: *std.json.Stringify) !void {
        @compileError("Authorization actions are private");
    }
};
pub const Reply = union(enum) {
    ready,
    challenge: Challenge,
    pending,
    slow_down: ?u32,
    status: u16,
    denied,
    approved: Bytes,
    github_identity: Bytes,
    meta_identity: Bytes,
    setup_required,
    invalid_grant,
    rate_limited: ?u32,
    issued_key: struct { subject: Bytes, value: Bytes },
    api_key: Bytes,
    token: Token,
    nonce_required: Bytes,
    clock_rejected: u64,
    pub fn jsonStringify(_: Reply, _: *std.json.Stringify) !void {
        @compileError("Authorization replies are private");
    }
};
pub const Host = struct {
    ctx: *anyopaque,
    /// Own registration, PKCE and HTTPS. All reply slices live in the supplied private arena.
    exchange: *const fn (*anyopaque, Registration, std.mem.Allocator, Action, Window) anyerror!Reply,
    /// Borrow the grant only for this request; enforce this registration's route and HTTPS origin.
    send: *const fn (*anyopaque, Registration, Grant, *const Cancel) anyerror!void,
    /// Local availability only. No requests or exchanges here.
    sync_local: ?*const fn (*anyopaque, Registration, bool, *const Cancel) anyerror!void = null,
    clock: Clock = .{},
    wall_ms: *const fn (*anyopaque) i64 = wall,
    fn wall(_: *anyopaque) i64 {
        return os.nowMs(.REALTIME);
    }
    pub fn now(self: Host) !u64 {
        const ms = self.wall_ms(self.ctx);
        if (ms <= 0) return error.ClockUnavailable;
        return @intCast(ms);
    }
};

pub const Target = struct { route: Route, model: Bytes = "" };
pub const Grant = struct {
    target: Target,
    scheme: enum { bearer, api_key },
    value: Bytes,
    pub fn jsonStringify(_: Grant, _: *std.json.Stringify) !void {
        @compileError("Do not serialize an account grant");
    }
};

const State = struct {
    pool: std.heap.ArenaAllocator,
    registration: Registration,
    host: Host,
    store: auth.Store,
    owner: sync.Owner,
    runtime: sync.Runtime,

    fn inspect(ctx: *anyopaque, id: auth.Provider, cancel: *const Cancel) !sync.Availability {
        const self: *State = @ptrCast(@alignCast(ctx));
        const r = self.registration;
        if (id != r.provider.storeId()) return error.ProviderMismatch;
        const info = try self.store.check(id, cancel);
        if (info.pending == true) return error.RotationNeedsReview;
        const expected = r.provider.storedKind();
        if (info.kind != null and info.kind != expected) return error.UnsupportedCredentialSource;
        if (self.host.sync_local) |notify| notify(self.host.ctx, r, info.kind != null, cancel) catch return error.AccountSyncFailed;
        return .{ .stored = info.kind, .configured = info.kind != null, .available_models = if (info.kind != null) @intCast(r.models.len) else 0 };
    }
};

/// One stable handle per registration and account. Close drains calls; destroy only after callers return.
pub const Account = opaque {
    fn state(self: *Account) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn open(root: Bytes, registration: Registration, host: Host) !*Account {
        try registration.check();
        const s = try private.create(State);
        errdefer private.destroy(s);
        s.pool = .init(private);
        errdefer s.pool.deinit();
        s.registration = try registration.owned(s.pool.allocator());
        s.host = host;
        s.store = try auth.Store.init(try s.registration.location(s.pool.allocator(), root));
        errdefer s.store.deinit();
        s.owner = .{ .storage = .file(&s.store) };
        errdefer s.owner.deinit();
        s.runtime = try s.owner.replace(.{ .ctx = s, .inspect = State.inspect });
        return @ptrCast(s);
    }
    pub fn close(self: *Account) void {
        self.state().owner.close();
    }
    pub fn deinit(self: *Account) void {
        self.close();
        const s = self.state();
        s.owner.deinit();
        s.store.deinit();
        s.pool.deinit();
        private.destroy(s);
    }
    pub fn login(self: *Account, method: Method, cancel: *Cancel) Receipt {
        const s = self.state();
        const r = s.registration;
        if (!r.provider.supports(method)) return .{ .not_started = error.UnsupportedLoginMethod };
        if (method == .manual and r.redirect_port == 0) return .{ .not_started = error.MissingRedirectPort };
        var attempt = flow.Attempt{ .registration = r, .host = s.host, .method = method };
        defer attempt.pool.deinit();
        return s.runtime.loginWith(r.provider.storeId(), .{ .ctx = &attempt, .acquire = flow.Attempt.acquire }, cancel);
    }
    pub fn renew(self: *Account, cancel: *Cancel) Receipt {
        const s = self.state();
        if (s.registration.provider.supports(.api_key)) return .{ .not_started = error.NotRefreshable };
        if (s.registration.provider == .openrouter) return s.runtime.recheck(.openrouter, cancel);
        const now = s.host.now() catch |err| return .{ .not_started = err };
        var attempt = flow.Attempt{ .registration = s.registration, .host = s.host };
        defer attempt.pool.deinit();
        return s.runtime.change(s.registration.provider.storeId(), .{ .rotate = .{
            .ctx = &attempt,
            .expires_by = now,
            .request = flow.Attempt.rotate,
        } }, cancel);
    }
    pub fn logout(self: *Account, cancel: *Cancel) Receipt {
        const s = self.state();
        return s.runtime.change(s.registration.provider.storeId(), .logout, cancel);
    }
    pub fn recover(self: *Account, cancel: *Cancel) Receipt {
        const s = self.state();
        return s.runtime.change(s.registration.provider.storeId(), .recover, cancel);
    }
    pub fn resync(self: *Account, cancel: *Cancel) !sync.Availability {
        const s = self.state();
        return s.runtime.refresh(s.registration.provider.storeId(), cancel);
    }
    pub fn dispatch(self: *Account, target: Target, cancel: *Cancel) !void {
        const s = self.state();
        const r = s.registration;
        if (!r.provider.allows(target.route)) return error.WrongAccountRoute;
        if (target.route == .copilot_catalog or target.route == .openrouter_catalog) {
            if (target.model.len != 0) return error.WrongAccountRoute;
        } else {
            for (r.models) |model| {
                if (eq(target.model, model)) break;
            } else return error.ModelNotAvailable;
        }
        var request = Delivery{ .state = s, .target = target, .cancel = cancel };
        try s.runtime.use(r.provider.storeId(), cancel, &request);
    }
};

const Delivery = struct {
    state: *State,
    target: Target,
    cancel: *Cancel,

    pub fn run(self: *Delivery) !void {
        const s = self.state;
        const id = s.registration.provider.storeId();
        if (s.registration.provider.storedKind() == .api_key) {
            const key = try s.store.readKey(id, self.cancel) orelse return error.AccountNotLoggedIn;
            defer key.deinit();
            return self.deliver(key.bytes, if (s.registration.provider == .anthropic_key) .api_key else .bearer);
        }
        return s.store.withAccess(id, self.cancel, self);
    }
    pub fn accept(self: *Delivery, access: Bytes, expires: u64, context: auth.OAuth.Context) !void {
        try flow.checkContext(self.state.registration, context);
        if (expires <= try self.state.host.now()) return error.AccountExpired;
        try self.deliver(access, if (self.state.registration.provider == .meta) .api_key else .bearer);
    }
    fn deliver(self: *Delivery, value: Bytes, scheme: @FieldType(Grant, "scheme")) !void {
        if (!validField(value, 16384)) return error.InvalidGrant;
        try self.cancel.check();
        const s = self.state;
        s.host.send(s.host.ctx, s.registration, .{ .target = self.target, .scheme = scheme, .value = value }, self.cancel) catch |err| {
            if (self.cancel.stopped() or err == error.Aborted) return error.Aborted;
            if (self.target.route == .copilot_catalog and err == error.CatalogRateLimited) return error.CatalogRateLimited;
            return error.AccountRequestFailed;
        };
    }
};

test {
    _ = @import("auth/accounts_test.zig");
    _ = flow;
}

test "permanent OpenRouter grants share one stored source across operations, never the literal slot" {
    const t = std.testing;
    const temp = @import("store/fixture.zig");
    const root = try temp.directory();
    defer temp.cleanup(root);
    const Fixture = struct {
        requests: usize = 0,
        exchanges: usize = 0,
        fn exchange(ctx: *anyopaque, _: Registration, _: std.mem.Allocator, action: Action, _: Window) !Reply {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.exchanges += 1;
            if (action != .api_key) return error.UnexpectedExchange;
            return .{ .api_key = "synthetic-literal" };
        }
        fn send(ctx: *anyopaque, r: Registration, grant: Grant, _: *const Cancel) !void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            try t.expect(grant.scheme == .bearer);
            try t.expect(eq(grant.value, if (r.provider == .openrouter_key) "synthetic-literal" else "synthetic-issued"));
            f.requests += 1;
        }
    };
    var f = Fixture{};
    const host = Host{ .ctx = &f, .exchange = Fixture.exchange, .send = Fixture.send };
    var r = Registration{ .provider = .openrouter, .account = "fixture", .client_id = "app", .enabled = true, .models = &.{ "chat", "image" } };
    var cancel = Cancel{};
    {
        const first = try Account.open(root, r, host);
        defer first.deinit();
        const result = first.state().runtime.change(.openrouter, .{ .login = .{ .api_key = "synthetic-issued" } }, &cancel);
        try t.expect(result == .synchronized);
    }
    const issued = try Account.open(root, r, host);
    defer issued.deinit();
    r.provider = .openrouter_key;
    r.client_id = "";
    const literal = try Account.open(root, r, host);
    defer literal.deinit();
    try t.expect(literal.login(.api_key, &cancel) == .synchronized);
    try t.expectEqual(.unchanged, issued.renew(&cancel).synchronized);
    try issued.dispatch(.{ .route = .openrouter_chat, .model = "chat" }, &cancel);
    try issued.dispatch(.{ .route = .openrouter_images, .model = "image" }, &cancel);
    try issued.dispatch(.{ .route = .openrouter_catalog }, &cancel);
    try t.expect(issued.logout(&cancel) == .synchronized);
    try literal.dispatch(.{ .route = .openrouter_chat, .model = "chat" }, &cancel);
    try t.expect(f.exchanges == 1 and f.requests == 4);
}

test "the tool path policy protects account data and deferred rotation files outside the default root" {
    const t = std.testing;
    const temp = @import("store/fixture.zig");
    const root = try temp.directory();
    defer temp.cleanup(root);
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const r = Registration{ .provider = .codex, .account = "fixture", .client_id = "app", .models = &.{} };
    const location = try r.location(pool.allocator(), root);
    try t.expectError(error.ProtectedCredential, tree.checkModelWrite(location.name));
    const dir = (try location.open(true)).?;
    defer dir.close();
    const guards = tree.CredentialFiles{};
    for ([_][:0]const u8{ "auth.json", ".auth-openai.lock" }) |leaf| {
        const fd = try std.posix.openatZ(dir.root.fd, leaf.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        defer _ = std.c.close(fd);
        try t.expectError(error.ProtectedCredential, guards.check(dir.root.fd, leaf, try tree.stat(fd)));
    }
}
