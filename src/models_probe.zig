//! Test-only JSONL driver for isolated, explicitly named cache directories.
const std = @import("std");
const os = @import("platform.zig");
const wire = @import("protocol/wire.zig");
const Store = @import("models/store.zig").Store;
const auth = @import("auth/store.zig");
const Location = @import("store/directory.zig").Location;
const Bytes = []const u8;

pub fn storeSynced() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_SYNC_FD");
}

pub fn storeContended() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_WAIT_FD");
}

const Peer = struct {
    store: Store,
    credentials: auth.Store,
    const Command = struct { op: enum { read, update, delete, auth_list, auth_delete, auth_create }, provider: Bytes, data: ?wire.Span = null };

    fn create(_: *anyopaque, previous: ?auth.Credential) !?auth.Credential {
        if (previous != null) return error.ExpectedMissingCredential;
        return .{ .api_key = "test-only" };
    }

    pub fn onFrame(self: *Peer, _: Bytes, line: Bytes) !void {
        var pool = std.heap.ArenaAllocator.init(self.store.reader.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        try wire.validate(a, line, @import("limits.zig").max.frame);
        const cmd = try std.json.parseFromSliceLeaky(Command, a, line, .{});
        const answer = self.apply(a, cmd);
        const out = if (answer) |value| try wire.encode(a, .{ .generation = self.store.reader.generation, .value = value }) else |err| try wire.encode(a, .{ .failure = @errorName(err) });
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
        }
        return null;
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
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
    var frames = wire.Framer{ .allocator = gpa, .kind = .jsonl };
    defer frames.deinit();
    var input: [16384]u8 = undefined;
    while (true) {
        const n = try os.read(0, &input);
        if (n == 0) break;
        try frames.feed(input[0..n], &peer);
    }
    try frames.end(&peer);
}
