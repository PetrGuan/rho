//! Development-only generator. Never consult settings, credentials, or a model service.
const std = @import("std");
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const dirs = @import("store/directory.zig");
const catalog = @import("models/catalog.zig");
const limit = @import("limits.zig").max.frame;
const Bytes = []const u8;
const filename = "models.rho.jsonl";

const Output = struct {
    arena: std.mem.Allocator,
    pub fn verifyTarget(self: Output, root: tree.Root) !void {
        try dirs.checkBuildOutput(self.arena, root, filename);
    }
};

pub fn main(init: std.process.Init.Minimal) u8 {
    os.installSignals();
    const status = execute(init);
    const signal = os.signalStatus();
    return if (signal != 0) signal else status;
}

fn execute(init: std.process.Init.Minimal) u8 {
    run(init) catch |err| {
        const diagnostic: Bytes = switch (err) {
            error.Usage => "usage: rho-catalog generate|validate-only|check INPUT PROVIDER...",
            error.WriteOutcomeUnknown => "check models.rho.jsonl and .rho-* before retrying; publication may have completed",
            error.AppliedButCleanupFailed => "models.rho.jsonl published; cleanup failed, inspect sibling .rho-* directory",
            error.StagingCleanupFailed => "staging cleanup failed; inspect sibling .rho-* directory",
            else => @errorName(err),
        };
        os.write(2, "rho-catalog: ") catch return 1;
        os.write(2, diagnostic) catch return 1;
        os.write(2, "\n") catch return 1;
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init.Minimal) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const argv = try init.args.toSlice(a);
    if (argv.len < 4) return error.Usage;
    const mode = std.meta.stringToEnum(enum { generate, @"validate-only", check }, argv[1]) orelse return error.Usage;
    const names = try a.alloc(Bytes, argv.len - 3);
    for (argv[3..], names) |provider, *name| name.* = provider;
    try catalog.providers(names);
    const source = blk: {
        var input = try @import("tools/read.zig").File.explicit(argv[2]);
        defer input.close();
        const before = try tree.stat(input.fd);
        const bytes = try input.all(a, limit);
        if (bytes.len != before.size or !dirs.Directory.sameVersion(before, try tree.stat(input.fd))) return error.FileChanged;
        break :blk bytes;
    };
    if (@hasDecl(@import("root"), "catalogLoaded")) @import("root").catalogLoaded();
    if (mode == .check) return catalog.check(a, source, names);
    const snapshot = try catalog.generate(a, source, names);
    if (mode == .@"validate-only") return;

    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const cwd = try os.cwd(&buf);
    const root = try tree.Root.launch(cwd);
    defer root.close();
    const output = Output{ .arena = a };
    try output.verifyTarget(root);
    const cancel: os.Cancel = .{};
    const target = try @import("platform/replace.zig").Target.open(root, filename, true, &cancel);
    defer target.close();
    if (target.original) |old| {
        const prior = try target.read(a, &cancel);
        try catalog.check(a, prior, null);
        if (std.mem.eql(u8, snapshot, prior)) {
            try cancel.check();
            try root.verify();
            const current = try tree.lookup(root.fd, filename) orelse return error.FileChanged;
            if (!dirs.Directory.sameVersion(old.info, current)) return error.FileChanged;
            return;
        }
    }
    try output.verifyTarget(root);
    try target.commitGuarded(snapshot, &cancel, output);
}
