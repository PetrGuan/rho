//! Export only the selected parent chain. Pi core/session-export.ts and
//! modes/interactive/session-share.ts (MIT, Earendil Inc.). No upload path.
const std = @import("std");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const replace = @import("../platform/replace.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const Document = @import("../export_html.zig").Document;
const Location = @import("directory.zig").Location;
const memory = @import("memory.zig");
const records = @import("records.zig");
const log = @import("journal.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub const Format = enum { html, jsonl };
pub const Destination = struct {
    path: Bytes,
    format: Format,
    presentation: bool,

    // Host-provided names cannot address arbitrary files or put a private transcript into a repository.
    pub fn choose(a: Allocator, agent_path: ?Bytes, supplied: ?Bytes, required: ?Format, presentation: bool) !Destination {
        const name = supplied orelse try a.print("rho-session-{s}.{s}", .{ try log.freshId(a), @tagName(required orelse .html) });
        const ext = std.fs.path.extension(name);
        if (ext.len == 0 or !records.idValid(name[0 .. name.len - ext.len])) return error.InvalidExportName;
        const format = std.meta.stringToEnum(Format, ext[1..]) orelse return error.InvalidExportName;
        if ((required != null and format != required.?) or (presentation and format != .jsonl)) return error.InvalidExportFormat;
        // Owner preflights the exact reply without filesystem calls. The worker
        // validates the location again at publication, even after a failed reload.
        const path = try std.fs.path.join(a, &.{ agent_path orelse return error.NoUserState, "exports", name });
        if (path.len >= std.posix.PATH_MAX) return error.NameTooLong;
        var it = (try std.unicode.Utf8View.init(path)).iterator();
        while (it.nextCodepoint()) |ch| if (ch < 32 or (ch >= 127 and ch < 160) or ch == 0x2028 or ch == 0x2029) return error.InvalidExportPath;
        return .{ .path = path, .format = format, .presentation = presentation };
    }
    pub fn own(self: Destination, a: Allocator) !Destination {
        var dest = self;
        dest.path = try a.dupe(u8, self.path);
        return dest;
    }
};

const Source = union(enum) {
    file: *const log.Journal,
    ram: struct { items: []const msg.Entry, id: [32]u8 },

    fn check(self: *const Source) !void {
        if (self.* == .file) {
            const j = self.file;
            try j.check();
            if (j.index.damaged != 0) return error.IncompleteSessionExport;
        }
    }
    fn row(self: *const Source, a: Allocator, i: usize) !Bytes {
        switch (self.*) {
            .file => |j| return j.index.nodes.items[i].raw(a, j.source()),
            .ram => |ram| {
                const entry = ram.items[i];
                if (entry.memory != .none) return (try memory.change(a, ram.items, ram.id, i)).bytes;
                const id = try entry.memoryId(a, ram.id, i + 1);
                const parent: Value = if (i == 0) .null else .{ .string = try ram.items[i - 1].memoryId(a, ram.id, i) };
                return (try memory.message(a, entry, id, parent)).bytes;
            },
        }
    }
};

fn render(gpa: Allocator, a: Allocator, cwd: Bytes, source: *const Source, dest: Destination, cancel: *const os.Cancel, out: *Document) !void {
    try source.check();
    const chain = if (source.* == .file) try source.file.index.branch(a, source.file.index.leaf()) else null;
    const count = if (chain) |nodes| nodes.len else source.ram.items.len;
    if (count == 0) return error.NothingToExport;
    try limits.check(count, @intFromBool(dest.presentation), limits.max.tokens);
    const id = if (source.* == .file) source.file.id else &source.ram.id;
    var time_buf: [32]u8 = undefined;
    const time = try os.timestamp(&time_buf);
    switch (dest.format) {
        .html => try out.start(id),
        .jsonl => {
            try out.append(try wire.encode(a, .{ .type = .session, .version = 3, .id = id, .timestamp = time, .cwd = cwd }));
            try out.append("\n");
        },
    }
    var read: usize = 0;
    var id_bytes: usize = 0;
    var messages: usize = 0;
    for (0..count) |n| {
        try cancel.check();
        var row = std.heap.ArenaAllocator.init(gpa);
        defer row.deinit();
        const tmp = row.allocator();
        const i = if (chain) |indices| indices[n] else n;
        if (source.* == .file) try limits.check(read, source.file.index.nodes.items[i].len, limits.max.history);
        const bytes = try source.row(tmp, i);
        if (source.* == .ram) try limits.check(read, bytes.len, limits.max.history);
        read += bytes.len;
        if (dest.format == .html) {
            try wire.validate(tmp, bytes, limits.max.record);
            try out.row(tmp, try std.json.parseFromSliceLeaky(Value, tmp, bytes, .{ .parse_numbers = false }));
        } else {
            // The verified parent chain already links each ID to its predecessor.
            // Copy the row instead of re-encoding opaque tool arguments or large integers.
            if (source.* == .ram) try wire.validate(tmp, bytes, limits.max.record);
            try out.append(std.mem.trimEnd(u8, bytes, " \t\r"));
            try out.append("\n");
            if (dest.presentation) {
                if (source.* == .file) {
                    const node = source.file.index.nodes.items[i];
                    id_bytes += node.id.len;
                    if (node.kind == .message) messages += 1;
                } else {
                    id_bytes += (try source.ram.items[i].memoryId(tmp, source.ram.id, i + 1)).len;
                    if (source.ram.items[i].memory == .none) messages += 1;
                }
            }
        }
    }
    if (dest.format == .html) return out.append("</body></html>\n");
    if (dest.presentation) {
        const extra = try log.freshId(a);
        try limits.check(id_bytes, extra.len, limits.max.frame);
        if (source.* == .file and source.file.index.ids.contains(extra)) return error.DuplicateEntryId;
        const parent = if (chain) |indices| source.file.index.nodes.items[indices[count - 1]].id else try source.ram.items[count - 1].memoryId(a, source.ram.id, count);
        const data = .{ .viewer = "rho", .entryCount = count, .messageCount = messages };
        try out.append(try wire.encode(a, .{ .type = .custom, .customType = "rho.presentation", .id = extra, .parentId = parent, .timestamp = time, .data = data }));
        try out.append("\n");
    }
}

fn write(gpa: Allocator, cwd: Bytes, source: Source, dest: Destination, cancel: *const os.Cancel) ![]u8 {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var out = Document{ .gpa = gpa };
    defer out.bytes.deinit(gpa);
    try render(gpa, a, cwd, &source, dest, cancel, &out);
    try cancel.check();
    const name = std.fs.path.basename(dest.path);
    const parent = std.fs.path.dirname(dest.path) orelse return error.InvalidExportPath;
    const agent = std.fs.path.dirname(parent) orelse return error.InvalidExportPath;
    const user = try Location.agent(a, cwd, agent) orelse return error.NoUserState;
    const place = try user.exports(a, cwd, name);
    try cancel.check();
    if (!std.mem.eql(u8, place.name, parent)) return error.InvalidExportPath;
    const path = try gpa.dupe(u8, dest.path);
    errdefer gpa.free(path);
    const state = try user.open(true) orelse return error.NoUserState;
    defer state.close();
    const dir = try place.open(true) orelse return error.NoUserState;
    defer dir.close();
    const leaf = try std.posix.toPosixPath(name);
    if (try tree.lookup(dir.root.fd, &leaf) != null) return error.PathAlreadyExists;
    const target = try replace.Target.open(dir.root, name, true, cancel);
    defer target.close();
    try source.check();
    try state.root.verify();
    try target.createCopy(out.bytes.items, cancel);
    return path;
}

pub fn live(s: *@import("../session.zig").Session, dest: Destination) ![]u8 {
    const source: Source = if (s.journal) |j| .{ .file = j } else .{ .ram = .{ .items = s.history.entries.items, .id = s.memory_id } };
    return write(s.gpa, s.cwd, source, dest, &s.cancel);
}

pub fn offline(a: Allocator, gpa: Allocator, cwd: Bytes, agent_dir: ?Bytes, choice: Bytes, name: Bytes, presentation: bool) !void {
    const user = try Location.agent(a, cwd, agent_dir) orelse return error.NoUserState;
    const dest = try Destination.choose(a, user.name, name, null, presentation);
    var j = try log.Journal.init(gpa, try user.sessions(a, cwd), cwd, null);
    defer j.deinit();
    try j.openExact(choice, true);
    const path = try write(gpa, cwd, .{ .file = &j }, dest, &.{});
    defer gpa.free(path);
    try j.finish();
    os.write(1, path) catch return error.ExportSavedButUnreported;
    os.write(1, "\n") catch return error.ExportSavedButUnreported;
}
