//! Opt-in, host-registered account adapters. No built-in registrations, endpoints or ambient login.
const std = @import("std");
const auth = @import("auth/store.zig");
const sync = @import("auth/runtime.zig");
const keys = @import("auth/key.zig");
const flow = @import("auth/account_flow.zig");
const dirs = @import("store/directory.zig");
const tree = @import("platform/path.zig");
const os = @import("platform.zig");
const request = @import("providers/request.zig");
const chat = @import("providers/chat.zig");
const Bytes = []const u8;
const private = keys.private;
const eq = @import("providers/replay_common.zig").eq;
pub const Receipt = sync.Receipt;
pub const Cancel = os.Cancel;
pub const Clock = @import("runtime.zig").Clock;
pub const Window = @import("auth/login.zig").Window;
pub const copilot = @import("providers/copilot.zig");
pub const message = @import("protocol/message.zig");
pub const Method = enum { browser, manual, either, device, api_key };
pub const Route = enum {
    chatgpt_responses,
    codex_responses,
    anthropic_messages,
    google_ultra,
    copilot_chat,
    copilot_summary,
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
            .copilot => route == .copilot_chat or route == .copilot_summary or route == .copilot_classifier or route == .copilot_catalog,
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
const Send = *const fn (*anyopaque, Registration, Grant, *const Cancel) anyerror!void;
pub const CopilotAuthorization = struct {
    access: Bytes,
    expires_ms: u64,
    pub fn jsonStringify(_: CopilotAuthorization, _: *std.json.Stringify) !void {
        @compileError("Copilot authorization is private");
    }
};
pub const CopilotHost = struct {
    /// Resolve only from this grant and the trusted host catalog. Return data valid through send.
    resolve: *const fn (*anyopaque, Registration, CopilotAuthorization, std.mem.Allocator, *const Cancel) anyerror!copilot.Snapshot,
    /// Serialize the selected protocol before the authorization is pinned for submission.
    project: *const fn (*anyopaque, std.mem.Allocator, copilot.Api, Target, ?*SessionExchange) anyerror!Bytes,
    completions: ?Send = null,
    responses: ?Send = null,
    messages: ?Send = null,
    decisions: ?Send = null,
    system_one: ?Send = null,

    fn adapter(self: CopilotHost, protocol: copilot.Api) !Send {
        const callback = switch (protocol) {
            .@"openai-completions" => self.completions,
            .@"openai-responses" => self.responses,
            .@"anthropic-messages" => self.messages,
            .@"openai-decisions" => self.decisions,
            .@"typesafe-system-one" => self.system_one,
        };
        return callback orelse error.AdapterNotRegistered;
    }
};

pub const Host = struct {
    ctx: *anyopaque,
    /// Own registration, PKCE and HTTPS. All reply slices live in the supplied private arena.
    exchange: *const fn (*anyopaque, Registration, std.mem.Allocator, Action, Window) anyerror!Reply,
    /// Borrow the grant only for this request; enforce this registration's route and HTTPS origin.
    send: Send,
    copilot_host: ?CopilotHost = null,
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

pub const Target = struct {
    route: Route,
    model: Bytes = "",
    conversation: copilot.Conversation = .{},
};
pub const SessionExchange = struct {
    decoder: *chat.Decoder,
    completions_body: Bytes = "",
    answer: ?message.Message = null,
};
pub const Grant = struct {
    target: Target,
    scheme: enum { bearer, api_key },
    value: Bytes,
    copilot_plan: ?copilot.Plan = null,
    session: ?*SessionExchange = null,
    dispatch_lock: ?*auth.Store.DispatchLock = null,

    /// Release the cross-process guard once the transport has submitted the request.
    pub fn submitted(self: Grant) void {
        if (self.dispatch_lock) |guard| guard.release();
        if (self.session) |exchange| exchange.decoder.request_sent = true;
    }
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
        return self.dispatchWith(target, cancel, null);
    }
    /// Opt in on the session rather than passing account material to the generic HTTP client.
    pub fn sessionProvider(self: *Account) !request.Provider {
        const s = self.state();
        if (s.registration.provider != .copilot or s.host.copilot_host == null) return error.AdapterNotRegistered;
        return .{ .ctx = self, .send = sendSession, .check = checkSession, .projects_history = true, .native_calls = true };
    }
    fn checkSession(ctx: *anyopaque, model: chat.Model, cancel: *const Cancel) !void {
        try cancel.check();
        const self: *Account = @ptrCast(ctx);
        if (!eq(model.provider, "github-copilot")) return error.WrongAccountRoute;
        for (self.state().registration.models) |id| if (eq(id, model.id)) return;
        return error.ModelNotAvailable;
    }
    fn sendSession(ctx: *anyopaque, input: request.Request, decoder: *chat.Decoder) !?message.Message {
        const self: *Account = @ptrCast(ctx);
        try checkSession(ctx, decoder.model, input.cancel);
        if (input.dispatch != null or input.credential != null) return error.WrongAccountRoute;
        var exchange = SessionExchange{ .decoder = decoder };
        try self.dispatchWith(.{
            .route = if (input.summary) .copilot_summary else .copilot_chat,
            .model = decoder.model.id,
            .conversation = .{ .history = input.history, .images = decoder.model.images, .output_limit = decoder.model.output_limit },
        }, input.cancel, &exchange);
        return exchange.answer;
    }
    fn dispatchWith(self: *Account, target: Target, cancel: *Cancel, session: ?*SessionExchange) !void {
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
        var delivery = Delivery{ .state = s, .target = target, .cancel = cancel, .session = session };
        try s.runtime.use(r.provider.storeId(), cancel, &delivery);
    }
};

const Delivery = struct {
    state: *State,
    target: Target,
    cancel: *Cancel,
    session: ?*SessionExchange,
    revision: ?auth.Store.Check = null,

    pub fn run(self: *Delivery) !void {
        const s = self.state;
        const id = s.registration.provider.storeId();
        if (s.registration.provider.storedKind() == .api_key) {
            const key = try s.store.readKey(id, self.cancel) orelse return error.AccountNotLoggedIn;
            defer key.deinit();
            return self.deliver(key.bytes, if (s.registration.provider == .anthropic_key) .api_key else .bearer, null);
        }
        return s.store.withAccess(id, self.cancel, self);
    }
    pub fn accept(self: *Delivery, access: Bytes, expires: u64, context: auth.OAuth.Context, revision: auth.Store.Check) !void {
        self.revision = revision;
        try flow.checkContext(self.state.registration, context);
        if (expires <= try self.state.host.now()) return error.AccountExpired;
        try self.deliver(access, if (self.state.registration.provider == .meta) .api_key else .bearer, expires);
    }
    fn deliver(self: *Delivery, value: Bytes, scheme: @FieldType(Grant, "scheme"), expires: ?u64) !void {
        if (!validField(value, 16384)) return error.InvalidGrant;
        try self.cancel.check();
        const s = self.state;
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        var grant = Grant{ .target = self.target, .scheme = scheme, .value = value, .session = self.session };
        var pin: ?auth.Store.DispatchLock = null;
        defer if (pin) |*guard| guard.release();
        var send = s.host.send;
        if (s.registration.provider == .copilot) {
            const binding = s.host.copilot_host orelse return error.AdapterNotRegistered;
            const authorization = CopilotAuthorization{ .access = value, .expires_ms = expires orelse return error.InvalidGrant };
            const snapshot = binding.resolve(s.host.ctx, s.registration, authorization, pool.allocator(), self.cancel) catch |err| {
                if (request.fatal(err)) return err;
                if (self.cancel.stopped() or err == error.Aborted) return error.Aborted;
                if (err == error.CatalogRateLimited) return error.CatalogRateLimited;
                return error.AccountResolutionFailed;
            };
            try self.cancel.check();
            if (!eq(snapshot.subject, s.registration.account) or !eq(snapshot.domain, s.registration.domain) or
                !eq(snapshot.client_id, s.registration.client_id)) return error.AccountChanged;
            var plan = try snapshot.prepare(pool.allocator(), self.target.model, switch (self.target.route) {
                .copilot_chat, .copilot_summary => .chat,
                .copilot_classifier => .classifier,
                .copilot_catalog => .catalog,
                else => return error.WrongAccountRoute,
            }, self.target.conversation);
            if (plan.api) |protocol| {
                send = try binding.adapter(protocol);
                if (plan.dynamic_headers != null) {
                    if (self.session) |exchange| if (protocol == .@"openai-completions") {
                        const decoder = exchange.decoder;
                        exchange.completions_body = try @import("providers/chat_context.zig").project(
                            pool.allocator(),
                            decoder.model,
                            self.target.conversation.history,
                            if (decoder.check_overflow) &decoder.usage else null,
                        );
                    };
                    const body = binding.project(s.host.ctx, pool.allocator(), protocol, self.target, self.session) catch |err| {
                        if (request.fatal(err)) return err;
                        if (self.cancel.stopped() or err == error.Aborted) return error.Aborted;
                        return error.AccountProjectionFailed;
                    };
                    try plan.attachBody(pool.allocator(), self.target.model, body, self.target.conversation.output_limit);
                }
            }
            grant.copilot_plan = plan;
            pin = try s.store.pinDispatch(pool.allocator(), .@"github-copilot", self.revision.?, self.cancel);
            grant.dispatch_lock = &pin.?;
            if (authorization.expires_ms <= try s.host.now()) return error.AccountExpired;
            try self.cancel.check();
        }
        send(s.host.ctx, s.registration, grant, self.cancel) catch |err| {
            if (self.session) |exchange| {
                if (request.fatal(err) or err == error.HttpTransport) return err;
                if (err == error.RateLimited or err == error.ContextLengthExceeded) {
                    if (!exchange.decoder.started) exchange.decoder.request_sent = false;
                    return err;
                }
            }
            if (self.cancel.stopped() or err == error.Aborted) return error.Aborted;
            if (self.target.route == .copilot_catalog and err == error.CatalogRateLimited) return error.CatalogRateLimited;
            return error.AccountRequestFailed;
        };
        if (self.session) |exchange| {
            const protocol = grant.copilot_plan.?.api.?;
            if (exchange.answer) |*answer| {
                if (!eq(answer.provider orelse "github-copilot", "github-copilot") or
                    !eq(answer.api orelse @tagName(protocol), @tagName(protocol)) or
                    !eq(answer.model orelse self.target.model, self.target.model)) return error.InvalidDirectResponse;
                answer.provider = "github-copilot";
                answer.api = @tagName(protocol);
                answer.model = self.target.model;
            } else if (protocol != .@"openai-completions") return error.InvalidDirectResponse;
        }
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
