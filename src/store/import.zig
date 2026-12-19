//! Explicit read-only import of the supported Pi v1-v3 subset. Never repair or rename the source.
// Pi core/session-manager.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const c = std.c;
const tree = @import("../platform/path.zig");
const replace = @import("../platform/replace.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const records = @import("records.zig");
const transcript = @import("transcript.zig");
const Location = @import("directory.zig").Location;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn checkSource(fd: c_int, before: c.Stat) !void {
    const current = try tree.stat(fd);
    if (!tree.sameFile(current, before) or current.size != before.size or !std.meta.eql(current.mtime(), before.mtime()) or !std.meta.eql(current.ctime(), before.ctime())) return error.SessionChanged;
}

fn preserve(a: Allocator, bytes: *std.ArrayList(u8), fd: c_int, start: usize, end: usize) !void {
    try limits.check(bytes.items.len, end - start, limits.max.history);
    const buf = try bytes.addManyAsSlice(a, end - start);
    try records.readRange(fd, buf, start);
}

pub fn copy(a: Allocator, gpa: Allocator, location: Location, cwd: Bytes, input: Bytes, allow_missing: bool, problem: *usize, cancel: *const os.Cancel) !Bytes {
    try cancel.check();
    if (std.mem.findScalar(u8, input, 0) != null) return error.BadPathName;
    const fd = try std.posix.openat(c.AT.FDCWD, input, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    defer _ = c.close(fd);
    const source = try tree.stat(fd);
    if (!c.S.ISREG(source.mode) or source.size < 0) return error.NotRegularFile;
    if (source.size > limits.max.history) return error.LimitExceeded;
    var index: records.Index = .{};
    const header = try index.scan(a, gpa, fd, @intCast(source.size), problem);
    const dir_z = try std.posix.toPosixPath(header.cwd);
    var resolved: [std.posix.PATH_MAX]u8 = undefined;
    if (c.realpath(&dir_z, &resolved)) |project| {
        if (!std.mem.eql(u8, std.mem.span(project), cwd)) return error.SessionProjectMismatch;
    } else {
        if (c.errno(-1) != .NOENT) return error.InvalidSessionCwd;
        if (!allow_missing) return error.MissingSessionCwd;
    }
    {
        var projected: msg.History = .{};
        defer projected.deinit(gpa);
        _ = try transcript.restore(gpa, a, &index, .{ .file = fd }, header.version, &projected, problem, null);
    }
    try cancel.check();
    const dir = try location.open(true) orelse return error.MissingStateDirectory;
    defer dir.close();
    try dir.lock();
    const base = if (records.idValid(header.id)) header.id else "imported";
    for (0..10000) |i| {
        try cancel.check();
        const id = if (i == 0) base else try a.print("{s}-{d}", .{ base[0..@min(base.len, 123)], i });
        const name = try a.printSentinel("{s}.jsonl", .{id}, 0);
        if (try tree.lookup(dir.root.fd, name.ptr)) |existing| {
            if (tree.sameFile(existing, source)) {
                if (!header.native or !std.mem.eql(u8, id, header.id) or !std.mem.eql(u8, header.cwd, cwd)) return error.NotSession;
                try dir.validate(existing);
                try os.requireNoAcl(fd);
                try checkSource(fd, source);
                return id;
            }
            continue;
        }
        var buf: [32]u8 = undefined;
        var bytes: std.ArrayList(u8) = .empty;
        const head = try wire.encode(a, .{ .type = .session, .version = 3, .format = records.format, .id = id, .cwd = cwd, .timestamp = header.timestamp orelse try os.timestamp(&buf), .parentSession = header.parent_session, .sourceId = if (std.mem.eql(u8, header.id, id)) null else @as(?Bytes, header.id) });
        try wire.validate(a, head, 1024 * 1024);
        try bytes.appendSlice(a, head);
        try bytes.append(a, '\n');
        var cursor = header.end;
        for (index.nodes.items) |node| {
            // Keep v3 bytes (including damaged rows) intact. Only legacy nodes need rewriting.
            if (header.version == 3) break;
            try preserve(a, &bytes, fd, cursor, node.offset);
            cursor = node.offset + node.len;
            try cancel.check();
            problem.* = node.line;
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const row = scratch.allocator();
            const raw = try node.raw(row, .{ .file = fd });
            try wire.validate(row, raw, limits.max.record);
            var value = try std.json.parseFromSliceLeaky(std.json.Value, row, raw, .{ .parse_numbers = false });
            if (header.version == 1) {
                try value.object.put(row, "id", .{ .string = node.id });
                try value.object.put(row, "parentId", index.parentValue(node.parent));
                if (node.kind == .compaction) {
                    const boundary = try @import("context.zig").firstKept(&index, value, 1);
                    _ = value.object.orderedRemove("firstKeptEntryIndex");
                    try value.object.put(row, "firstKeptEntryId", index.parentValue(boundary));
                }
            }
            if (node.kind == .message) {
                const v = value.object.getPtr("message") orelse return error.InvalidSessionRecord;
                if (std.mem.eql(u8, try records.string(v.*, "role"), "hookMessage")) try v.object.put(row, "role", .{ .string = "custom" });
            }
            const line = try wire.encode(row, value);
            try wire.validate(row, line, limits.max.record);
            try limits.append(a, &bytes, line, limits.max.history);
        }
        try preserve(a, &bytes, fd, cursor, @intCast(source.size));
        if (bytes.items[bytes.items.len - 1] != '\n') try limits.append(a, &bytes, "\n", limits.max.history);
        problem.* = 0;
        try checkSource(fd, source);
        try cancel.check();
        const target = try replace.Target.open(dir.root, name, true, cancel);
        defer target.close();
        try target.createCopy(bytes.items, cancel);
        return id;
    }
    return error.SessionNameExhausted;
}
