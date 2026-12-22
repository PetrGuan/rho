//! Test-only JSONL driver for isolated, explicitly named cache directories.
const std = @import("std");
const os = @import("platform.zig");
const wire = @import("protocol/wire.zig");
const Store = @import("models/store.zig").Store;
const auth = @import("auth/store.zig");
const sync = @import("auth/runtime.zig");
const Location = @import("store/directory.zig").Location;
const Bytes = []const u8;

pub fn intentSynced() void {
    @import("replay_main.zig").barrier("RHO_TEST_INTENT_FD");
}

pub fn rejectDeferredSync() bool {
    return std.c.getenv("RHO_TEST_DEFERRED_SYNC_FAIL") != null;
}

pub fn storeSynced() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_SYNC_FD");
}

pub fn storeContended() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_WAIT_FD");
}

const Peer = struct {
    store: Store,
    credentials: auth.Store,
    runtime: sync.Runtime = undefined,
    fail_scan: bool = false,
    renew: bool = false,
    const Command = struct {
        op: enum { read, update, delete, auth_list, auth_delete, auth_create, login, logout, rotate, recover, refresh, resolve },
        provider: Bytes,
        data: ?wire.Span = null,
        fail_scan: bool = false,
        renew: bool = false,
    };

    // A synthetic provider exposes one local model iff its record exists.
    fn inspect(ctx: *anyopaque, id: auth.Provider, cancel: *const os.Cancel) !sync.Availability {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        if (self.fail_scan) return error.FakeSyncFailure;
        @import("replay_main.zig").barrier("RHO_TEST_AUTH_INSPECT_FD");
        const list = try self.credentials.list(cancel);
        for (list.rows[0..list.len]) |info| if (info.providerId == id) return .{ .stored = info.type, .configured = true, .available_models = 1 };
        return .{};
    }
    fn rotate(ctx: *anyopaque, _: auth.OAuth) !auth.OAuth {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        @import("replay_main.zig").barrier("RHO_TEST_ROTATE_FD");
        if (self.renew) return .{ .access = "synthetic-third-access-for-renewal", .refresh = "synthetic-third", .expires = 3000 };
        return .{ .access = "synthetic-renewed-access-for-tests", .refresh = "synthetic-next", .expires = 2000 };
    }
    fn transaction(self: *Peer, a: std.mem.Allocator, cmd: Command) !Bytes {
        const id = std.meta.stringToEnum(auth.Provider, cmd.provider) orelse return error.InvalidProvider;
        self.fail_scan = cmd.fail_scan;
        self.renew = cmd.renew;
        var cancel = os.Cancel{};
        const action: sync.Change = switch (cmd.op) {
            .login => .{ .login = .{ .api_key = "synthetic-only" } },
            .logout => .logout,
            .recover => .recover,
            .rotate => .{ .rotate = .{ .ctx = self, .expires_by = if (cmd.renew) 2000 else 1000, .request = rotate } },
            .refresh => return if (self.runtime.refresh(id, &cancel)) |view| wire.encode(a, .{ .view = view }) else |err| wire.encode(a, .{ .failure = @errorName(err) }),
            else => unreachable,
        };
        const result = self.runtime.change(id, action, &cancel);
        const outcome: ?auth.Outcome = switch (result) {
            .synchronized => |v| v,
            .unsynchronized => |v| v.storage,
            else => null,
        };
        const cleanup: ?bool = switch (result) {
            .rotation_unsaved => |err| if (err == error.StagingCleanupFailed) true else null,
            .unsynchronized => |v| if (v.cause == error.AppliedButCleanupFailed or v.cause == error.AppliedButCleanupAndMarkerFailed) true else null,
            else => null,
        };
        return wire.encode(a, .{ .result = @tagName(result), .storage = outcome, .view = try self.runtime.view(id), .cleanup_required = cleanup });
    }

    fn create(_: *anyopaque, previous: ?auth.Credential) !?auth.Credential {
        if (previous != null) return error.ExpectedMissingCredential;
        return .{ .api_key = "test-only" };
    }

    fn resolve(a: std.mem.Allocator, cmd: Command) !Bytes {
        const selection = @import("models/resolve.zig");
        const models = @import("models/compose.zig");
        const Input = struct {
            text: Bytes,
            rows: []const struct { provider: models.Provider, id: Bytes },
            configured: []const models.Provider = &.{},
            thinking: ?@import("protocol/message.zig").Thinking = null,
            inline_key: bool = false,
        };
        const data = try std.json.parseFromSliceLeaky(Input, a, (cmd.data orelse return error.MissingEntry).bytes, .{});
        var query = selection.Query{ .text = data.text, .thinking = data.thinking, .inline_key = data.inline_key };
        if (cmd.provider.len > 0) query.provider = std.meta.stringToEnum(models.Provider, cmd.provider) orelse return error.UnsupportedProvider;
        for (data.configured) |provider| query.configured.insert(provider);
        const rows = try a.alloc(models.Model, data.rows.len);
        for (rows, data.rows) |*row, m| row.* = .{ .provider = m.provider, .id = m.id, .name = m.id, .type = .chat, .api = "openai-completions", .adapter = true };
        return wire.encode(a, try selection.resolve(a, rows, query));
    }

    pub fn onFrame(self: *Peer, _: Bytes, line: Bytes) !void {
        if (os.signalStatus() != 0) return;
        var pool = std.heap.ArenaAllocator.init(self.store.reader.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        try wire.validate(a, line, @import("limits.zig").max.frame);
        const cmd = try std.json.parseFromSliceLeaky(Command, a, line, .{});
        const out = switch (cmd.op) {
            .resolve => resolve(a, cmd) catch |err| try wire.encode(a, .{ .failure = @errorName(err) }),
            .login, .logout, .rotate, .recover, .refresh => try self.transaction(a, cmd),
            else => if (self.apply(a, cmd)) |value| try wire.encode(a, .{ .generation = self.store.reader.generation, .value = value }) else |err| try wire.encode(a, .{ .failure = @errorName(err) }),
        };
        try os.write(1, out);
        try os.write(1, "\n");
    }
    fn apply(self: *Peer, a: std.mem.Allocator, cmd: Command) !?std.json.Value {
        switch (cmd.op) {
            .read => return self.store.read(a, cmd.provider, &.{}),
            .update => try self.store.update(cmd.provider, (cmd.data orelse return error.MissingEntry).bytes, &.{}),
            .delete => try self.store.update(cmd.provider, null, &.{}),
            .auth_list => _ = try self.credentials.list(&.{}),
            .auth_delete => _ = try self.credentials.delete(.openai, &.{}),
            .auth_create => _ = try self.credentials.modify(.openai, .{ .ctx = self, .apply = create }, &.{}),
            else => unreachable,
        }
        return null;
    }
};

pub fn main(init: std.process.Init.Minimal) !u8 {
    os.installSignals();
    const gpa = std.heap.c_allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const argv = try init.args.toSlice(pool.allocator());
    if (argv.len != 2 or !std.fs.path.isAbsolute(argv[1])) return error.ExpectedTestDirectory;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const dir = (try Location.agent(pool.allocator(), try os.cwd(&buf), argv[1])) orelse return error.ExpectedTestDirectory;
    var peer = Peer{ .store = try Store.init(gpa, dir), .credentials = try auth.Store.init(dir) };
    defer peer.store.deinit();
    defer peer.credentials.deinit();
    var owner = sync.Owner{ .storage = .file(&peer.credentials) };
    defer owner.deinit();
    defer owner.close();
    peer.runtime = try owner.replace(.{ .ctx = &peer, .inspect = Peer.inspect });
    var frames = wire.Framer{ .allocator = gpa, .kind = .jsonl };
    defer frames.deinit();
    var input: [16384]u8 = undefined;
    while (os.signalStatus() == 0) {
        const n = os.read(0, &input) catch |err| {
            if (err == error.Aborted) return os.signalStatus();
            return err;
        };
        if (n == 0) {
            if (os.signalStatus() == 0) try frames.end(&peer);
            break;
        }
        try frames.feed(input[0..n], &peer);
    }
    return os.signalStatus();
}
