const std = @import("std");
const t = std.testing;
const replace = @import("../platform/replace.zig");
const Target = replace.Target;
const os = @import("../platform.zig");

fn expect(dir: std.Io.Dir, name: []const u8, wanted: []const u8) !void {
    const bytes = try dir.readFileAlloc(t.io, name, t.allocator, .limited(1024));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(wanted, bytes);
}

test "exclusive create and atomic replace retain mode, refuse links and respect pre-commit cancellation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    const root: replace.Root = .{ .fd = tmp.dir.handle, .cwd = cwd };
    try t.expectError(error.ProjectChanged, replace.Root.launch(cwd));
    try t.expectError(error.OutsideWorktree, Target.open(root, "new/../out", true, &.{}));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "new", .{}));
    const path = "a/b/file";
    {
        const target = try Target.open(root, path, true, &.{});
        defer target.close();
        try target.commit("original", &.{});
    }
    try expect(tmp.dir, path, "original");
    try t.expectEqual(0, std.c.fchmodat(root.fd, path, 0o750, 0));
    {
        const target = try Target.open(root, path, false, &.{});
        defer target.close();
        var cancel: os.Cancel = .{};
        cancel.stop();
        try t.expectError(error.Aborted, target.commit("cancelled", &cancel));
        try expect(tmp.dir, path, "original");
        try target.commit("new", &.{});
    }
    try expect(tmp.dir, path, "new");
    var info: std.c.Stat = undefined;
    try t.expectEqual(0, std.c.fstatat(root.fd, path, &info, 0));
    try t.expectEqual(0o750, info.mode & 0o777);
    try tmp.dir.symLink(t.io, path, "alias", .{});
    try t.expectError(error.NotRegularFile, Target.open(root, "alias", true, &.{}));
    try tmp.dir.hardLink(path, tmp.dir, "other", t.io, .{});
    try t.expectError(error.MultipleHardLinks, Target.open(root, path, false, &.{}));
}

fn failEdit(gpa: std.mem.Allocator) !void {
    const mutation = @import("mutation.zig");
    const wire = @import("../protocol/wire.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    var scope: mutation.Scope = .{ .root = .{ .fd = tmp.dir.handle, .cwd = cwd }, .allowed = .initOne(.edit) };
    defer scope.queue.gate.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "月\r\nold  \r\n" });
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const args = try wire.parse(a,
        \\{"path":"x","edits":[{"oldText":"old\n","newText":"new\n"}]}
    );
    var request = try mutation.Request.init(a, &scope, cwd, .edit, args);
    try request.reserve();
    defer request.release();
    const result = request.run(a, gpa, &.{}) catch |err| {
        try expect(tmp.dir, "x", "月\r\nold  \r\n");
        return err;
    };
    try t.expect(result.details != null);
    try expect(tmp.dir, "x", "月\r\nnew\r\n");
}

test "all Zig allocation failures through path resolution, diff and result encoding precede publication" {
    try t.checkAllAllocationFailures(t.allocator, failEdit, .{});
}

test "another writer created, changed, replaced or moved the target before publication" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    const root: replace.Root = .{ .fd = tmp.dir.handle, .cwd = cwd };
    const file = "file";
    {
        const target = try Target.open(root, file, true, &.{});
        defer target.close();
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "external" });
        try t.expectError(error.FileChanged, target.commit("rho", &.{}));
    }
    try expect(tmp.dir, file, "external");
    {
        const target = try Target.open(root, file, false, &.{});
        defer target.close();
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "changed outside" });
        try t.expectError(error.FileChanged, target.commit("rho", &.{}));
    }
    try expect(tmp.dir, file, "changed outside");
    {
        const target = try Target.open(root, file, false, &.{});
        defer target.close();
        try tmp.dir.writeFile(t.io, .{ .sub_path = "swap", .data = "replaced" });
        try tmp.dir.rename("swap", tmp.dir, file, t.io);
        try t.expectError(error.FileChanged, target.commit("rho", &.{}));
    }
    try expect(tmp.dir, file, "replaced");
    var it = tmp.dir.iterate();
    while (try it.next(t.io)) |item| try t.expectEqualStrings(file, item.name);
    const nested = try Target.open(root, "dir/new", true, &.{});
    defer nested.close();
    try tmp.dir.rename("dir", tmp.dir, "moved", t.io);
    try tmp.dir.createDirPath(t.io, "dir");
    try t.expectError(error.ParentChanged, nested.commit("rho", &.{}));
    for ([_][]const u8{ "dir/new", "moved/new" }) |path| try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, path, .{}));
}
