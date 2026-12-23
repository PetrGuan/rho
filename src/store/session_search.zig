//! Read-only search of private Rho logs. No restore, model selection, or session mutation.
const std = @import("std");
const c = std.c;
const dirs = @import("directory.zig");
const records = @import("records.zig");
const journal = @import("journal.zig");
const os = @import("../platform.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const cli = @import("../cli.zig");
const Query = @import("session_query.zig").Query;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Options = struct {
    query: Bytes = "",
    all: bool = false,
    named: bool = false,
    recent: bool = false,

    pub fn command(text: Bytes) !Options {
        var result: Options = .{};
        var rest = try cli.trimPipe(text);
        while (std.mem.startsWith(u8, rest, "--")) {
            const flag = std.mem.sliceTo(rest, ' ');
            rest = try cli.trimPipe(rest[flag.len..]);
            if (std.mem.eql(u8, flag, "--")) break;
            if (std.mem.eql(u8, flag, "--all")) {
                result.all = true;
            } else if (std.mem.eql(u8, flag, "--named")) {
                result.named = true;
            } else if (std.mem.eql(u8, flag, "--recent")) {
                result.recent = true;
            } else return error.InvalidSessionFilter;
        }
        result.query = rest;
        return result;
    }
};

pub const Hit = struct {
    id: Bytes,
    cwd: Bytes,
    name: Bytes,
    modified: c.timespec,
    score: u8,

    fn before(recent: bool, l: Hit, r: Hit) bool {
        if (!recent and l.score != r.score) return l.score < r.score;
        if (l.modified.sec != r.modified.sec) return l.modified.sec > r.modified.sec;
        if (l.modified.nsec != r.modified.nsec) return l.modified.nsec > r.modified.nsec;
        const order = std.mem.order(u8, l.cwd, r.cwd);
        return if (order == .eq) std.mem.lessThan(u8, l.id, r.id) else order == .lt;
    }
};

fn appendText(gpa: Allocator, out: *std.ArrayList(u8), text: Bytes) !void {
    if (text.len == 0) return;
    if (out.items.len != 0) try limits.append(gpa, out, " ", limits.max.history);
    try limits.append(gpa, out, text, limits.max.history);
}

fn collect(gpa: Allocator, out: *std.ArrayList(u8), message: std.json.Value) !void {
    const role = records.roleOf(message, 3) catch return;
    if (role != .user and role != .assistant) return;
    const content = wire.field(message, "content") orelse return;
    if (content == .string) return appendText(gpa, out, content.string);
    if (content != .array) return;
    for (content.array.items) |block| {
        const kind = (wire.str(block, "type") catch null) orelse continue;
        if (!std.mem.eql(u8, kind, "text")) continue;
        try appendText(gpa, out, (wire.str(block, "text") catch null) orelse continue);
    }
}

fn details(reader: *records.Reader, line: *std.heap.ArenaAllocator, cancel: *const os.Cancel, query: *const Query, title: *[4096]u8, messages: *std.ArrayList(u8)) !?Bytes {
    const start = reader.pos;
    var name: Bytes = "";
    while (try reader.nextValue(line, cancel)) |entry| {
        const tag = (wire.str(entry, "type") catch null) orelse continue;
        if (std.mem.eql(u8, tag, "session_info")) {
            const value = try wire.str(entry, "name") orelse "";
            if (value.len > title.len) return error.InvalidSessionName;
            @memcpy(title[0..value.len], value);
            name = try cli.trimPipe(title[0..value.len]);
        } else if (!query.named and !query.empty() and std.mem.eql(u8, tag, "message")) {
            try collect(reader.gpa, messages, wire.field(entry, "message") orelse continue);
        }
    }
    if (!query.named) return name;
    if (name.len == 0) return null;
    // A final session_info can clear an earlier name. Only qualifying logs use the text budget.
    if (!query.empty()) {
        reader.pos = start;
        reader.rest = "";
        while (try reader.nextValue(line, cancel)) |entry| {
            const tag = (wire.str(entry, "type") catch null) orelse continue;
            if (std.mem.eql(u8, tag, "message")) try collect(reader.gpa, messages, wire.field(entry, "message") orelse continue);
        }
    }
    return name;
}

const Scan = struct {
    a: Allocator,
    gpa: Allocator,
    cancel: *const os.Cancel,
    cwd: Bytes,
    query: Query,
    hits: std.ArrayList(Hit) = .empty,
    remaining: usize = 8192,
    bytes: usize = 256 * 1024 * 1024,

    fn inspect(self: *Scan, dir: dirs.Directory, bucket: ?Bytes, row: journal.Listing) !void {
        const file = try journal.openListed(dir, row, false);
        defer _ = c.close(file.fd);
        if (file.info.size <= 0) return;
        const size: usize = @intCast(file.info.size);
        if (size > self.bytes) return error.SessionSearchLimit;
        self.bytes -= size;
        var reader: records.Reader = .{ .fd = file.fd, .size = size, .gpa = self.gpa };
        defer reader.pending.deinit(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var line = std.heap.ArenaAllocator.init(self.gpa);
        defer line.deinit();
        const head = try records.Header.parse(try reader.nextValue(&line, self.cancel) orelse return);
        if (!head.native or !std.mem.eql(u8, head.id, row.id) or head.cwd.len >= std.posix.PATH_MAX) return;
        if (bucket) |key| {
            if (try std.fmt.parseInt(u64, key, 16) != std.hash.Wyhash.hash(0, head.cwd)) return;
        } else if (!std.mem.eql(u8, head.cwd, self.cwd)) return;
        const cwd = try tmp.dupe(u8, head.cwd);
        var title: [4096]u8 = undefined;
        var messages: std.ArrayList(u8) = .empty;
        defer messages.deinit(self.gpa);
        const name = try details(&reader, &line, self.cancel, &self.query, &title, &messages) orelse return;
        try self.cancel.check();
        const rank = try self.query.score(tmp, .{ .id = row.id, .cwd = cwd, .name = name, .messages = messages.items }) orelse return;
        try file.verify(dir, row);
        try self.hits.append(self.a, .{ .id = try self.a.dupe(u8, row.id), .cwd = try self.a.dupe(u8, cwd), .name = try self.a.dupe(u8, name), .modified = row.modified, .score = rank });
    }

    fn directory(self: *Scan, location: dirs.Location, bucket: ?Bytes) !void {
        const dir = try location.open(false) orelse return;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const rows = try journal.candidatesLimited(pool.allocator(), dir, "", self.remaining, self.cancel);
        self.remaining -= rows.len;
        for (rows) |row| {
            try self.cancel.check();
            self.inspect(dir, bucket, row) catch |err| switch (err) {
                error.OutOfMemory, error.Aborted, error.SessionReadFailed, error.SessionSearchLimit, error.SessionRegexLimit, error.UnicodeLibraryUnavailable, error.LimitExceeded => return err,
                else => continue,
            };
        }
        try dir.root.verify();
    }

    fn allProjects(self: *Scan, user: dirs.Location) !void {
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const root = try user.sessionBucket(pool.allocator(), self.cwd, "");
        const dir = try root.open(false) orelse return;
        defer dir.close();
        const fd = c.dup(dir.root.fd);
        if (fd < 0) return error.SessionDiscoveryFailed;
        const handle = c.fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.SessionDiscoveryFailed;
        };
        defer _ = c.closedir(handle);
        var count: usize = 0;
        while (true) {
            try self.cancel.check();
            c._errno().* = 0;
            const entry = c.readdir(handle) orelse {
                if (c._errno().* != 0) return error.SessionDiscoveryFailed;
                break;
            };
            if (entry.namlen != 16) continue;
            const bucket = entry.name[0..16];
            count += 1;
            if (count > 4096) return error.SessionSearchLimit;
            var path = std.heap.ArenaAllocator.init(self.gpa);
            defer path.deinit();
            const location = user.sessionBucket(path.allocator(), self.cwd, bucket) catch |err| switch (err) {
                error.InvalidAgentDir, error.PiStateIsReadOnly => continue,
                else => return err,
            };
            self.directory(location, bucket) catch |err| switch (err) {
                error.NotDir, error.SymLinkLoop, error.UnsafeStateDirectory, error.PiStateIsReadOnly => continue,
                else => return err,
            };
        }
        try dir.root.verify();
    }
};

pub fn search(a: Allocator, gpa: Allocator, user: dirs.Location, cwd: Bytes, options: Options, cancel: *const os.Cancel) ![]const Hit {
    var scan = Scan{ .a = a, .gpa = gpa, .cwd = cwd, .cancel = cancel, .query = try Query.init(a, options.query, options.named) };
    defer scan.query.deinit();
    if (options.all) try scan.allProjects(user) else try scan.directory(try user.sessions(a, cwd), null);
    try cancel.check();
    std.mem.sortUnstable(Hit, scan.hits.items, options.recent or scan.query.empty(), Hit.before);
    return scan.hits.items;
}

test "a stable private log uses the last title and searchable text only; a foreign bucket is ignored" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const dir: dirs.Directory = .{ .root = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a), .fd = tmp.dir.handle }, .private = true };
    try t.expect(c.fchmod(dir.root.fd, 0o700) == 0);
    const fd = try std.posix.openat(dir.root.fd, "one.jsonl", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    defer _ = c.close(fd);
    try os.write(fd,
        \\{"type":"session","version":3,"format":"rho-v1","cwd":"/project","id":"one"}
        \\{"type":"session_info","name":"discarded"}
        \\{"type":"message","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"Node\n CVE"}]}}
        \\{"type":"message","message":{"role":"toolResult","content":"private"}}
        \\{"type":"session_info","name":"  Updates  "}
    );
    const rows = try journal.candidatesLimited(a, dir, "", 1, &.{});
    try t.expectEqual(1, rows.len);
    for ([_]Bytes{ "updates \"node cve\"", "discarded", "private" }, 0..) |text, i| {
        var scan = Scan{ .a = a, .gpa = t.allocator, .cwd = "/project", .cancel = &.{}, .query = try Query.init(a, text, true) };
        defer scan.query.deinit();
        try scan.inspect(dir, "0000000000000000", rows[0]);
        try t.expectEqual(0, scan.hits.items.len);
        try scan.inspect(dir, null, rows[0]);
        try t.expectEqual(@as(usize, @intFromBool(i == 0)), scan.hits.items.len);
        if (i == 0) try t.expectEqualStrings("Updates", scan.hits.items[0].name);
    }
}

test "recent keeps discovery order while relevance prefers name then messages then scattered name" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var q = try Query.init(a, "cache", false);
    defer q.deinit();
    var hits: [3]Hit = undefined;
    for (&hits, [_]Bytes{ "c-a-c-h-e", "other", "Cache" }, 0..) |*hit, name, i| {
        const fields = @import("session_query.zig").Fields{ .id = "id", .name = name, .cwd = "/", .messages = if (i == 1) "cache" else "" };
        hit.* = .{ .id = fields.id, .cwd = fields.cwd, .name = name, .score = (try q.score(a, fields)).?, .modified = .{ .sec = @intCast(3 - i), .nsec = 0 } };
    }

    std.mem.sortUnstable(Hit, &hits, true, Hit.before);
    try t.expectEqualStrings("c-a-c-h-e", hits[0].name);
    std.mem.sortUnstable(Hit, &hits, false, Hit.before);
    try t.expectEqualStrings("Cache", hits[0].name);
    try t.expectEqualStrings("other", hits[1].name);
}

test "a cleared title excludes a log before named search buffers any message" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var q = try Query.init(pool.allocator(), "needle", true);
    defer q.deinit();
    const data =
        \\{"type":"session_info","name":"previously named"}
        \\{"type":"message","message":{"role":"user","content":"needle"}}
        \\{"type":"session_info","name":"   "}
    ;
    var reader: records.Reader = .{ .fd = -1, .size = data.len, .rest = data, .gpa = t.allocator };
    defer reader.pending.deinit(t.allocator);
    var row = std.heap.ArenaAllocator.init(t.allocator);
    defer row.deinit();
    var title: [4096]u8 = undefined;
    var messages: std.ArrayList(u8) = .empty;
    defer messages.deinit(t.allocator);
    try t.expect(try details(&reader, &row, &.{}, &q, &title, &messages) == null);
    try t.expectEqual(0, messages.items.len);
}
