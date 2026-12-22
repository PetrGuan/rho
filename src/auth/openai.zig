//! Explicit OpenAI only. Pi ai/src/auth/{resolve,helpers}.ts and cli/auth-check.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const dirs = @import("../store/directory.zig");
const auth = @import("store.zig");
const key = @import("key.zig");
const Grant = key.Grant;
const Bytes = []const u8;
const fixture = @hasDecl(@import("root"), "rho_tls_fixture");

/// A source belongs to one serial transport. A stored but unusable record still owns the provider.
pub const Source = struct {
    store: ?auth.Store = null,
    runtime_key: ?Bytes = null,
    bound: ?struct { origin: key.Origin, digest: [32]u8 } = null,

    pub fn init(user: ?dirs.Location) !Source {
        return .{ .store = if (user) |location| try auth.Store.init(location) else null };
    }
    pub fn deinit(self: *Source) void {
        if (self.store) |*store| store.deinit();
        if (self.bound) |*pin| std.crypto.secureZero(u8, &pin.digest);
    }
    fn select(self: *Source, cancel: *const os.Cancel) !Grant {
        if (self.runtime_key) |value| return .{ .runtime = value };
        const store = if (self.store) |*s| s else return error.NoUserState;
        const state = try store.check(.openai, .api_key, cancel);
        if (state.pending == true) return error.RotationNeedsReview;
        if (state.kind != null) {
            const stored = try store.readKey(.openai, cancel) orelse return error.CredentialChanged;
            errdefer stored.deinit();
            try state.verify(store, .openai, .api_key, cancel);
            return .{ .stored = stored };
        }
        try state.verify(store, .openai, null, cancel);
        const name = if (fixture) "RHO_TEST_TLS_KEY" else "OPENAI_API_KEY";
        const env = std.c.getenv(name) orelse return error.MissingOpenAIKey;
        return .{ .environment = std.mem.span(env) };
    }
    pub fn acquire(ctx: *anyopaque, cancel: *const os.Cancel) !Grant {
        const self: *Source = @ptrCast(@alignCast(ctx));
        // A failed authority check can happen before the revision reader itself gets to run.
        errdefer if (self.store) |*store| store.reader.invalidate();
        try cancel.check();
        const grant = try self.select(cancel);
        errdefer grant.deinit();
        try key.validateOpenAI(grant.value());
        try cancel.check();
        // A tool continuation, summary or retry must not inherit an unrelated new account.
        var digest: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &digest);
        std.crypto.hash.sha2.Sha256.hash(grant.value(), &digest, .{});
        const origin = std.meta.activeTag(grant);
        if (self.bound) |pin| {
            if (origin != pin.origin or !std.mem.eql(u8, &digest, &pin.digest)) return error.CredentialChanged;
        } else self.bound = .{ .origin = origin, .digest = digest };
        return grant;
    }
};

pub const Status = struct {
    status: enum(u8) { ready = 0, not_ready = 1, invalid = 2 },
    provider: auth.Provider = .openai,
    authType: ?auth.Kind = null,
    source: ?key.Origin = null,
    reason: ?enum { credentials_not_configured, credential_not_available, invalid_state } = null,

    pub fn check(gpa: std.mem.Allocator, agent_dir: ?Bytes) Status {
        const invalid = Status{ .status = .invalid, .reason = .invalid_state };
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const cwd = os.cwd(&buf) catch return invalid;
        if (!std.unicode.utf8ValidateSlice(cwd)) return invalid;
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        const user = dirs.Location.agent(pool.allocator(), cwd, agent_dir) catch return invalid;
        var source = Source.init(user) catch return invalid;
        defer source.deinit();
        const grant = Source.acquire(&source, &.{}) catch |err| return switch (err) {
            error.MissingOpenAIKey => .{ .status = .not_ready, .reason = .credentials_not_configured },
            error.UnsupportedCredentialSource => .{ .status = .not_ready, .source = .stored, .reason = .credential_not_available },
            else => invalid,
        };
        defer grant.deinit();
        return .{ .status = .ready, .authType = .api_key, .source = std.meta.activeTag(grant) };
    }
};

test "a host override has priority and cannot change under a bound transport" {
    const t = std.testing;
    const temp = @import("../store/fixture.zig");
    const path = try temp.directory();
    defer temp.cleanup(path);
    var source = try Source.init(.{ .name = path });
    defer source.deinit();
    const Seed = struct {
        fn apply(_: *anyopaque, _: ?auth.Credential) !?auth.Credential {
            return .{ .api_key = "stored-fixture" };
        }
    };
    _ = try source.store.?.modify(.openai, .{ .ctx = &source, .apply = Seed.apply }, &.{});
    const status = Status.check(t.allocator, path);
    try t.expect(status.status == .ready and status.source == .stored);
    source.runtime_key = "host-fixture";
    const grant = try Source.acquire(&source, &.{});
    defer grant.deinit();
    try t.expect(grant == .runtime and std.mem.eql(u8, grant.value(), "host-fixture"));
    source.runtime_key = "other-fixture";
    try t.expectError(error.CredentialChanged, Source.acquire(&source, &.{}));
    source.runtime_key = null;
    try t.expectError(error.CredentialChanged, Source.acquire(&source, &.{}));
    var cancelled = os.Cancel{};
    cancelled.stop();
    try t.expectError(error.Aborted, Source.acquire(&source, &cancelled));
}
