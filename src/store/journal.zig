//! Lazily created private session log. One exclusive writer retains the descriptor until handoff.
// Pi core/session-manager.ts (MIT, Earendil Inc.). The file is a log, not an instruction queue.
const std = @import("std");
const c = std.c;
const tree = @import("../platform/path.zig");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const dirs = @import("directory.zig");
const records = @import("records.zig");
const transcript = @import("transcript.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn freshId(a: Allocator) !Bytes {
    var bytes: [16]u8 = undefined;
    c.arc4random_buf(&bytes, bytes.len);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

fn fileName(a: Allocator, id: Bytes) ![:0]const u8 {
    if (!records.idValid(id)) return error.InvalidSessionId;
    return a.printSentinel("{s}.jsonl", .{id}, 0);
}

const File = struct {
    dir: dirs.Directory,
    name: [:0]const u8,
    fd: c_int,
    info: c.Stat,
    poisoned: bool = false,
    fold_case: bool = false,
    read_only: bool = false,

    fn open(location: dirs.Location, name: [:0]const u8, mode: enum { create, existing, shared }) !File {
        const create = mode == .create;
        const shared = mode == .shared;
        const dir = try location.open(create) orelse return error.SessionNotFound;
        errdefer dir.close();
        if (!create) try dir.validate(try tree.lookup(dir.root.fd, name.ptr) orelse return error.SessionNotFound);
        const fd = std.posix.openatZ(dir.root.fd, name.ptr, .{ .ACCMODE = if (shared) .RDONLY else .RDWR, .CLOEXEC = true, .EXLOCK = !shared, .SHLOCK = shared, .NONBLOCK = true, .NOFOLLOW = true, .APPEND = !shared, .CREAT = create, .EXCL = create }, 0o600) catch |err| switch (err) {
            error.WouldBlock => return error.SessionBusy,
            error.PathAlreadyExists => return error.SessionAlreadyExists,
            else => return err,
        };
        errdefer _ = c.close(fd);
        const sys = @import("system");
        const file: File = .{ .dir = dir, .name = name, .fd = fd, .read_only = shared, .info = try tree.stat(fd), .fold_case = sys.fpathconf(dir.root.fd, sys._PC_CASE_SENSITIVE) == 0 };
        try file.check();
        return file;
    }
    fn close(self: File) !void {
        defer self.dir.close();
        if (c.close(self.fd) != 0) return error.SessionCloseFailed;
    }
    fn check(self: *const File) !void {
        try self.dir.root.verify();
        const parent = try os.requireWriteDirectory(self.dir.root.fd);
        if (parent.mode & 0o077 != 0) return error.UnsafeStateDirectory;
        try os.requireNoAcl(self.fd);
        const info = try tree.lookup(self.dir.root.fd, self.name.ptr) orelse return error.SessionChanged;
        try self.dir.validate(info);
        if (!self.read_only) try tree.checkReplaceable(info);
        if (info.size < 0 or !tree.sameFile(self.info, info) or self.info.size != info.size or !std.meta.eql(self.info.mtime(), info.mtime()) or !std.meta.eql(self.info.ctime(), info.ctime())) return error.SessionChanged;
    }
    fn append(self: *File, prefix: Bytes, bytes: Bytes, cancel: ?*const os.Cancel) !void {
        if (self.read_only) return error.ReadOnlySession;
        if (self.poisoned) return error.SessionWriteOutcomeUnknown;
        try self.check();
        const total = try std.math.add(usize, prefix.len, bytes.len);
        const expected = try std.math.add(i64, self.info.size, @intCast(total));
        if (cancel) |token| try token.check();
        self.poisoned = true;
        if (prefix.len != 0) os.write(self.fd, prefix) catch return error.SessionWriteOutcomeUnknown;
        const root = @import("root");
        try emit(self.fd, bytes, os.write, if (@hasDecl(root, "sessionSync")) root.sessionSync else c.fsync);
        const after = tree.stat(self.fd) catch return error.SessionWriteOutcomeUnknown;
        if (after.size != expected or !tree.sameFile(self.info, after)) return error.SessionWriteOutcomeUnknown;
        self.info = after;
        self.check() catch return error.SessionWriteOutcomeUnknown;
        self.poisoned = false;
    }
};

fn emit(fd: c_int, bytes: Bytes, comptime write: anytype, comptime sync: anytype) !void {
    write(fd, bytes) catch return error.SessionWriteOutcomeUnknown;
    if (sync(fd) != 0) return error.SessionSyncFailed;
}

pub const Listing = struct {
    id: Bytes,
    modified: c.timespec,
    name: [:0]const u8,
    fn newer(_: void, left: Listing, right: Listing) bool {
        if (left.modified.sec != right.modified.sec) return left.modified.sec > right.modified.sec;
        if (left.modified.nsec != right.modified.nsec) return left.modified.nsec > right.modified.nsec;
        return std.mem.lessThan(u8, left.id, right.id);
    }
};

pub const ListedFile = struct {
    fd: c_int,
    info: c.Stat,

    pub fn verify(self: ListedFile, dir: dirs.Directory, row: Listing) !void {
        try dir.root.verify();
        if ((try os.requireWriteDirectory(dir.root.fd)).mode & 0o077 != 0) return error.UnsafeStateDirectory;
        const info = try tree.lookup(dir.root.fd, row.name.ptr) orelse return error.SessionChanged;
        if (!dirs.Directory.sameVersion(self.info, info)) return error.SessionChanged;
        try dir.validate(info);
        try os.requireNoAcl(self.fd);
    }
};

pub fn openListed(dir: dirs.Directory, row: Listing, selecting: bool) !ListedFile {
    const item = try tree.lookup(dir.root.fd, row.name.ptr) orelse return error.SessionChanged;
    try dir.validate(item);
    if (!std.meta.eql(item.mtime(), row.modified)) return error.SessionChanged;
    // An exclusive creator can own a visible, still-empty log. Do not skip it as non-session.
    const fd = std.posix.openatZ(dir.root.fd, row.name.ptr, .{ .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true, .SHLOCK = selecting }, 0) catch |err| return if (err == error.WouldBlock) error.SessionBusy else err;
    errdefer _ = c.close(fd);
    const now = try tree.stat(fd);
    if (!tree.sameFile(item, now) or item.size != now.size or !std.meta.eql(item.mtime(), now.mtime())) return error.SessionChanged;
    try dir.validate(now);
    try os.requireNoAcl(fd);
    return .{ .fd = fd, .info = now };
}

fn inspect(dir: dirs.Directory, row: Listing, cwd: Bytes, gpa: Allocator, selecting: bool) !bool {
    const file = try openListed(dir, row, selecting);
    defer _ = c.close(file.fd);
    if (file.info.size <= 0) return false;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const header = try records.discover(pool.allocator(), gpa, file.fd, @intCast(file.info.size)) orelse return false;
    if (!std.mem.eql(u8, cwd, header.cwd)) return error.SessionProjectMismatch;
    if (!std.mem.eql(u8, header.id, row.id)) return error.SessionIdentityMismatch;
    return true;
}

pub fn list(a: Allocator, gpa: Allocator, location: dirs.Location, cwd: Bytes) ![]const Listing {
    const dir = try location.open(false) orelse return &.{};
    defer dir.close();
    const rows = try candidates(a, dir, "");
    var used: usize = 0;
    for (rows) |row| {
        const ok = inspect(dir, row, cwd, gpa, false) catch |err| switch (err) {
            error.OutOfMemory, error.Aborted, error.SessionReadFailed => return err,
            else => continue,
        };
        if (!ok) continue;
        rows[used] = row;
        used += 1;
    }
    return rows[0..used];
}

// Order by metadata first; -c need not read any header older than the selected one.
fn candidates(a: Allocator, dir: dirs.Directory, prefix: Bytes) ![]Listing {
    return candidatesLimited(a, dir, prefix, limits.max.tokens, &.{});
}

pub fn candidatesLimited(a: Allocator, dir: dirs.Directory, prefix: Bytes, maximum: usize, cancel: *const os.Cancel) ![]Listing {
    const fd = c.dup(dir.root.fd);
    if (fd < 0) return error.SessionDiscoveryFailed;
    const handle = c.fdopendir(fd) orelse {
        _ = c.close(fd);
        return error.SessionDiscoveryFailed;
    };
    defer _ = c.closedir(handle);
    var found: std.ArrayList(Listing) = .empty;
    while (true) {
        try cancel.check();
        c._errno().* = 0;
        const entry = c.readdir(handle) orelse {
            if (c._errno().* != 0) return error.SessionDiscoveryFailed;
            break;
        };
        if (entry.namlen >= entry.name.len or entry.name[entry.namlen] != 0) return error.InvalidDirectoryEntry;
        const name = entry.name[0..entry.namlen :0];
        const id = std.mem.cutSuffix(u8, name, ".jsonl") orelse continue;
        if (!records.idValid(id)) continue;
        if (!std.mem.startsWith(u8, id, prefix)) continue;
        const info = try tree.lookup(dir.root.fd, name.ptr) orelse continue;
        try limits.check(found.items.len, 1, maximum);
        const copy = try a.dupeSentinel(u8, name, 0);
        try found.append(a, .{ .name = copy, .id = copy[0..id.len], .modified = info.mtime() });
    }
    std.mem.sortUnstable(Listing, found.items, {}, Listing.newer);
    return found.items;
}

pub const Journal = struct {
    gpa: Allocator,
    pool: std.heap.ArenaAllocator,
    location: dirs.Location,
    cwd: Bytes,
    id: Bytes,
    name: [:0]const u8,
    timestamp: Bytes,
    parent_session: ?Bytes = null,
    staged: ?[]u8 = null,
    title_buffer: ?*[4096]u8 = null,
    route_buffer: ?*[4096]u8 = null,
    saved: transcript.Saved = .{},
    file: ?File = null,
    index: records.Index = .{},
    problem: usize = 0,
    can_fallback: bool = false,
    closed: bool = false,

    pub fn init(gpa: Allocator, location: dirs.Location, cwd: Bytes, requested: ?Bytes) !Journal {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const id = if (requested) |s| try a.dupe(u8, s) else try freshId(a);
        const name = try fileName(a, id);
        var buf: [32]u8 = undefined;
        const timestamp = try a.dupe(u8, try os.timestamp(&buf));
        return .{ .gpa = gpa, .pool = pool, .location = location, .cwd = cwd, .id = id, .name = name, .timestamp = timestamp };
    }
    pub fn finish(self: *Journal) !void {
        self.closed = true;
        if (self.file) |file| {
            self.file = null;
            try file.close();
        }
    }
    pub fn deinit(self: *Journal) void {
        self.finish() catch {};
        self.releaseStaged();
        self.pool.deinit();
    }
    pub fn warnDamaged(self: *const Journal) !void {
        if (self.index.damaged == 0) return;
        var buf: [160]u8 = undefined;
        try os.write(2, try std.fmt.bufPrint(&buf, "rho: warning: ignored malformed session rows ({d}, last at line {d}); original bytes retained\n", .{ self.index.damaged, self.index.last_damaged }));
    }

    pub fn filePath(self: *const Journal, a: Allocator) !Bytes {
        return std.fs.path.join(a, &.{ self.location.name, self.name });
    }
    pub fn expectNew(self: *const Journal) !void {
        const dir = try self.location.open(false) orelse return;
        defer dir.close();
        if (try tree.lookup(dir.root.fd, self.name.ptr) != null) return error.SessionAlreadyExists;
    }

    pub fn owns(self: *const Journal, id: Bytes) bool {
        const file = self.file orelse return false;
        return if (file.fold_case) std.ascii.eqlIgnoreCase(self.id, id) else std.mem.eql(u8, self.id, id);
    }

    /// A path names exactly one log; an ID may need a directory lookup to disambiguate.
    pub fn checkChoice(self: *const Journal, a: Allocator, s: Bytes) !?Bytes {
        if (s.len == 0 or std.mem.findScalar(u8, s, 0) != null) return error.InvalidSessionId;
        if (std.mem.findScalar(u8, s, '/') == null) {
            if (!records.prefixValid(s)) return error.InvalidSessionId;
            return null;
        }
        const full = try std.fs.path.resolveAlloc(a, &.{ self.cwd, s });
        if (!std.mem.eql(u8, std.fs.path.dirname(full) orelse return error.SessionNotFound, self.location.name)) return error.UseImportSession;
        const id = std.mem.cutSuffix(u8, std.fs.path.basename(full), ".jsonl") orelse return error.NotSession;
        if (!records.idValid(id)) return error.InvalidSessionId;
        return id;
    }
    fn select(self: *Journal, a: Allocator, s: Bytes) !Bytes {
        if (try self.checkChoice(a, s)) |id| return id;
        const root = try self.location.open(false) orelse return error.SessionNotFound;
        defer root.close();
        // An unreadable exact match must not redirect to a different prefix match.
        if (records.idValid(s)) {
            const name = try fileName(a, s);
            if (try tree.lookup(root.root.fd, name.ptr) != null) return s;
        }
        var hit: ?Bytes = null;
        for (try candidates(a, root, s)) |row| {
            if (!try inspect(root, row, self.cwd, self.gpa, true)) continue;
            if (hit != null) return error.AmbiguousSessionId;
            hit = row.id;
        }
        return hit orelse return error.SessionNotFound;
    }

    pub fn restore(self: *Journal, choice: ?Bytes, history: *msg.History) !transcript.Saved {
        var search = std.heap.ArenaAllocator.init(self.gpa);
        defer search.deinit();
        const a = search.allocator();
        if (choice) |s| {
            const id = try self.select(a, s);
            self.id = try self.pool.allocator().dupe(u8, id);
            self.name = try fileName(self.pool.allocator(), self.id);
            return self.load(history);
        }
        const dir = try self.location.open(false) orelse return .{};
        defer dir.close();
        var rejected: ?anyerror = null;
        for (try candidates(a, dir, "")) |row| {
            if (!try inspect(dir, row, self.cwd, self.gpa, true)) continue;
            var candidate = try init(self.gpa, self.location, self.cwd, row.id);
            const saved = candidate.load(history) catch |err| {
                defer candidate.deinit();
                self.problem = candidate.problem;
                // A busy, unreadable or incomplete run must never redirect a prompt to another file.
                if (!candidate.can_fallback) return err;
                rejected = err;
                var buf: [320]u8 = undefined;
                try os.write(2, try std.fmt.bufPrint(&buf, "rho: skipping invalid session {s}, line {d}: {s}\n", .{ row.id, self.problem, @errorName(err) }));
                continue;
            };
            self.deinit();
            self.* = candidate;
            return saved;
        }
        if (rejected) |err| return err;
        return .{};
    }

    fn openIndex(self: *Journal, shared: bool) !File {
        const owned = self.pool.allocator();
        const file = try File.open(self.location, self.name, if (shared) .shared else .existing);
        errdefer file.close() catch {
            self.can_fallback = false;
        };
        const size: usize = @intCast(file.info.size);
        const header = self.index.scan(owned, self.gpa, file.fd, size, &self.problem) catch |err| {
            switch (err) {
                error.InvalidEntryId, error.DuplicateEntryId, error.MissingParent, error.InvalidParent, error.CyclicParent, error.MissingOrForwardParent => {
                    const inert = try records.inert(self.gpa, file.fd, size);
                    try file.check();
                    self.can_fallback = inert;
                },
                else => {},
            }
            return err;
        };
        if (!header.native) return error.UseImportSession;
        if (!std.mem.eql(u8, header.cwd, self.cwd)) return error.SessionProjectMismatch;
        if (!std.mem.eql(u8, header.id, self.id)) return error.SessionIdentityMismatch;
        if (header.timestamp) |stamp| self.timestamp = stamp;
        self.parent_session = header.parent_session;
        try file.check();
        return file;
    }

    fn load(self: *Journal, history: *msg.History) !transcript.Saved {
        const file = try self.openIndex(false);
        errdefer file.close() catch {
            self.can_fallback = false;
        };
        var projected: msg.History = .{};
        errdefer projected.deinit(self.gpa);
        const saved = transcript.restore(self.gpa, self.pool.allocator(), &self.index, .{ .file = file.fd }, 3, &projected, &self.problem, .{}) catch |err| {
            try file.check();
            self.can_fallback = transcript.malformed(err);
            // Projection planning can reject an edit before all of its raw tool pairs were read.
            var cursor = self.index.leaf();
            while (cursor) |i| {
                const node = self.index.nodes.items[i];
                if (node.kind == .compaction or node.kind == .context_edit or node.kind == .branch_summary) {
                    self.can_fallback = false;
                    break;
                }
                cursor = node.parent;
            }
            return err;
        };
        try file.check();
        history.* = projected;
        self.file = file;
        self.saved = saved;
        return saved;
    }

    pub const Snapshot = struct { entries: []const wire.Raw, leafId: std.json.Value };
    /// Snapshot the physical log, including inactive branches. Rows borrow only the command arena.
    pub fn entriesSince(self: *const Journal, a: Allocator, since: ?Bytes) !Snapshot {
        try self.check();
        const start = if (since) |id| (self.index.ids.get(id) orelse return error.EntryNotFound) + 1 else 0;
        const nodes = self.index.nodes.items[start..];
        const raw = try a.alloc(wire.Raw, nodes.len);
        var total: usize = 0;
        for (nodes, raw) |node, *item| {
            try limits.check(total, node.len, limits.max.history);
            total += node.len;
            item.* = .{ .bytes = try node.raw(a, self.source()) };
        }
        try self.check();
        return .{ .entries = raw, .leafId = self.index.parentValue(self.index.leaf()) };
    }

    pub fn encodeHeader(self: *const Journal, a: Allocator) !Bytes {
        const result = try wire.encode(a, .{ .type = .session, .version = 3, .format = records.format, .id = self.id, .cwd = self.cwd, .timestamp = self.timestamp, .parentSession = self.parent_session });
        try limits.check(0, result.len, 1024 * 1024);
        return result;
    }

    pub fn source(self: *const Journal) records.Source {
        if (self.file) |file| return .{ .file = file.fd };
        return .{ .staged = self.staged orelse "" };
    }
    fn releaseStaged(self: *Journal) void {
        if (self.staged) |bytes| self.gpa.free(bytes);
        self.staged = null;
    }

    /// The private copy must be complete before discovery. Verify the locked file
    /// against the preview before trusting its offsets across the publish/open gap.
    pub fn publishFork(self: *Journal, cancel: *const os.Cancel) !void {
        const bytes = self.staged orelse return error.NoFork;
        const dir = try self.location.open(true) orelse return error.MissingStateDirectory;
        defer dir.close();
        try dir.lock();
        const target = try @import("../platform/replace.zig").Target.open(dir.root, self.name, true, cancel);
        defer target.close();
        target.createCopy(bytes, cancel) catch |err| return if (err == error.WriteFailed) error.SessionStageWriteFailed else err;
        self.lockCopy(bytes) catch return error.ForkPublishedButNotOpened;
        self.releaseStaged();
    }
    fn lockCopy(self: *Journal, bytes: Bytes) !void {
        const file = try File.open(self.location, self.name, .existing);
        errdefer file.close() catch {};
        if (file.info.size != bytes.len) return error.SessionChanged;
        var buf: [32768]u8 = undefined;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const slice = buf[0..@min(buf.len, bytes.len - pos)];
            try records.readRange(file.fd, slice, pos);
            if (!std.mem.eql(u8, slice, bytes[pos..][0..slice.len])) return error.SessionChanged;
            pos += slice.len;
        }
        try file.check();
        self.file = file;
    }

    pub fn check(self: *const Journal) !void {
        if (self.closed) return error.SessionClosed;
        if (self.file) |*file| {
            if (file.poisoned) return error.SessionWriteOutcomeUnknown;
            try file.check();
        }
    }

    // Raw JSON objects lose surrounding whitespace and physical newlines in a JSONL frame.
    pub fn originals(a: Allocator, message: ?msg.Message) !?[]const ?Bytes {
        const m = message orelse return null;
        if (m.role != .assistant) return null;
        var items: ?[]?Bytes = null;
        for (m.content, 0..) |part, i| {
            if (part != .call) continue;
            const raw = part.call.arguments.bytes;
            if (std.mem.findAny(u8, raw, "\r\n") == null and std.mem.trim(u8, raw, " \t").len == raw.len) continue;
            if (items == null) {
                items = try a.alloc(?Bytes, m.content.len);
                @memset(items.?, null);
            }
            items.?[i] = raw;
        }
        return items;
    }

    const Batch = struct {
        a: Allocator,
        index: *records.Index,
        owned: Allocator,
        bytes: std.ArrayList(u8) = .empty,
        start: usize,
        line: usize,

        fn add(self: *Batch, kind: records.Kind, fields: struct { message: ?msg.Message = null, provider: ?Bytes = null, modelId: ?Bytes = null, rhoVirtual: ?bool = null, route_state: ?wire.Raw = null, thinkingLevel: ?Bytes = null, name: ?Bytes = null, targetId: ?Bytes = null, label: ?Bytes = null, replacement: ?wire.Raw = null }) !void {
            const parent = self.index.leaf();
            const id = try freshId(self.owned);
            var buf: [32]u8 = undefined;
            const raw = try wire.encode(self.a, .{ .type = kind, .id = id, .parentId = self.index.parentValue(parent), .timestamp = try os.timestamp(&buf), .message = fields.message, .argumentText = try originals(self.a, fields.message), .provider = fields.provider, .modelId = fields.modelId, .rhoVirtual = fields.rhoVirtual, .customType = if (fields.route_state != null) @as(?Bytes, @import("route_state.zig").tag) else null, .data = fields.route_state, .thinkingLevel = fields.thinkingLevel, .name = fields.name, .targetId = fields.targetId, .label = fields.label, .replacement = fields.replacement });
            try wire.validate(self.a, raw, limits.max.record);
            self.line += 1;
            try self.index.add(self.owned, .{ .id = id, .parent = parent, .kind = kind, .role = if (fields.message) |m| m.role else null, .offset = try std.math.add(usize, self.start, self.bytes.items.len), .len = raw.len, .line = self.line });
            try limits.append(self.a, &self.bytes, raw, limits.max.history);
            try limits.append(self.a, &self.bytes, "\n", limits.max.history);
        }
    };

    fn flush(self: *Journal, batch: Batch) !void {
        self.file.?.append(self.staged orelse "", batch.bytes.items, null) catch |err| {
            self.file.?.poisoned = true;
            return err;
        };
        self.index.lines = batch.line;
        self.index.needs_lf = false;
    }

    pub fn previewWarm(self: *const Journal, a: Allocator, model: Bytes, usage: msg.Usage) !Checkpoint {
        const id = try freshId(a);
        var buf: [32]u8 = undefined;
        const raw = try wire.encode(a, .{ .type = .usage, .id = id, .parentId = self.index.parentValue(self.index.leaf()), .timestamp = try os.timestamp(&buf), .kind = .cache_warm, .provider = "local", .model = model, .usage = usage });
        try wire.validate(a, raw, limits.max.record);
        return .{ .id = id, .line = try std.mem.concat(a, u8, &.{ raw, "\n" }), .result = raw, .warm = true };
    }

    pub fn appendRouteState(self: *Journal, a: Allocator, data: wire.Raw, cancel: *const os.Cancel) !wire.Raw {
        try self.check();
        const file = self.file orelse return error.UnsavedSession;
        try self.requireRows(2); // Also reserve the pending answer.
        const count = self.index.nodes.items.len;
        errdefer self.index.rollback(count);
        var batch: Batch = .{ .a = a, .owned = self.pool.allocator(), .index = &self.index, .line = self.index.lines, .start = @intCast(file.info.size) };
        if (self.index.needs_lf) try batch.bytes.append(a, '\n');
        const start = batch.bytes.items.len;
        try batch.add(.custom, .{ .route_state = data });
        try cancel.check();
        try self.flush(batch);
        return .{ .bytes = batch.bytes.items[start .. batch.bytes.items.len - 1] };
    }

    fn metadata(self: *Journal, target: ?Bytes, text: Bytes) !void {
        const file = self.file orelse return error.UnsavedSession;
        if (text.len > 4096) return error.LimitExceeded;
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const count = self.index.nodes.items.len;
        errdefer self.index.rollback(count);
        var batch: Batch = .{ .a = a, .owned = self.pool.allocator(), .index = &self.index, .line = self.index.lines, .start = @intCast(file.info.size) };
        if (self.index.needs_lf) try batch.bytes.append(a, '\n');
        if (target) |id| {
            try batch.add(.label, .{ .targetId = id, .label = if (text.len == 0) null else text });
        } else {
            try batch.add(.session_info, .{ .name = text });
        }
        if (os.signalStatus() != 0) return error.Aborted;
        try self.flush(batch);
    }

    pub fn rename(self: *Journal, title: Bytes) !Bytes {
        try self.check();
        if (self.title_buffer == null) self.title_buffer = try self.pool.allocator().create([4096]u8);
        try self.metadata(null, title);
        const dest = self.title_buffer.?[0..title.len];
        @memmove(dest, title);
        self.saved.title = dest;
        return dest;
    }

    pub const Move = struct {
        history: msg.History = .{},
        saved: transcript.Saved = .{},
        leaf: ?usize = null,
        text: ?Bytes = null,
    };

    /// The worker reads the locked file and immutable index; only the owner may append or move.
    pub fn preview(self: *Journal, a: Allocator, id: Bytes, move: *Move, model: @import("../providers/chat.zig").Model, explicit_model: bool, cancel: *const os.Cancel) !void {
        try cancel.check();
        try self.check();
        if (self.file == null) return error.UnsavedSession;
        const i = self.index.ids.get(id) orelse return error.EntryNotFound;
        const node = self.index.nodes.items[i];
        var text: ?Bytes = null;
        if (node.role == .user or node.role == .custom or node.kind == .custom_message) {
            var row = std.heap.ArenaAllocator.init(self.gpa);
            defer row.deinit();
            const v = try node.read(row.allocator(), self.source());
            text = try @import("branch.zig").textContent(a, if (node.kind == .custom_message) v else wire.field(v, "message") orelse return error.InvalidContent);
            try limits.check(0, text.?.len, limits.max.frame);
        }
        move.text = text;
        move.leaf = if (text != null) node.parent else i;
        if (move.leaf == self.index.leaf() and text == null) return;
        var view = self.index;
        view.current = move.leaf;
        var problem: usize = 0;
        move.saved = try transcript.restore(self.gpa, a, &view, self.source(), 3, &move.history, &problem, .{ .cancel = cancel, .cut = if (move.leaf) |cut| .{ .index = &self.index, .source = self.source(), .leaf = cut } else null });
        try move.saved.checkRouting(model.provider, model.id, model.virtual, explicit_model);
        if (!explicit_model and (move.text != null or move.history.entries.items.len != 0 or move.saved.provider != null)) {
            const route = try move.saved.resumeModel(model.provider, model.id);
            if (!std.mem.eql(u8, route, model.id)) return error.ExplicitModelRequired;
        }
        if (move.saved.model != null and self.route_buffer == null) self.route_buffer = try self.pool.allocator().create([4096]u8);
    }

    pub fn applyMove(self: *Journal, move: *Move, id: Bytes, label: ?Bytes, history: *msg.History) !void {
        try self.check();
        if (os.signalStatus() != 0) return error.Aborted;
        const previous = self.index.leaf();
        self.index.current = move.leaf;
        errdefer self.index.current = previous;
        if (label) |name| try self.metadata(id, name);
        if (move.leaf == previous) return;
        self.installRoute(move);
        std.mem.swap(msg.History, history, &move.history);
    }
    pub fn installRoute(self: *Journal, move: *const Move) void {
        // The worker's arena ends after installation. Keep the ID and kind together.
        self.saved.model = if (move.saved.model) |id| blk: {
            const dest = self.route_buffer.?[0..id.len];
            @memcpy(dest, id);
            break :blk dest;
        } else null;
        self.saved.provider = move.saved.provider;
        self.saved.thinking = move.saved.thinking;
        self.saved.has_openai = move.saved.has_openai;
        self.saved.virtual = move.saved.virtual;
    }

    pub const Checkpoint = struct { id: Bytes, line: Bytes, result: Bytes, estimated_after: u64 = 0, warm: bool = false, openai_summary: bool = false, branch: ?struct { parent: ?usize, label_id: ?Bytes } = null };

    /// Preview against a private node table. The new cut always names an existing
    /// entry, so the read-only ID map can stay shared until the final append.
    pub fn previewCheckpoint(self: *const Journal, a: Allocator, plan: @import("compaction.zig").Plan, summary: Bytes, usage: ?msg.Usage, history: *msg.History, cancel: *const os.Cancel) !Checkpoint {
        try self.check();
        const id = try freshId(a);
        if (self.index.ids.contains(id)) return error.DuplicateEntryId;
        var buf: [32]u8 = undefined;
        const restricted = self.saved.has_openai or std.mem.eql(u8, plan.model.provider, "openai");
        const raw = try wire.encode(a, .{ .type = .compaction, .id = id, .parentId = self.index.parentValue(self.index.leaf()), .timestamp = try os.timestamp(&buf), .summary = summary, .firstKeptEntryId = plan.firstKeptEntryId, .tokensBefore = plan.tokensBefore, .usage = usage, .details = plan.details, .rhoOpenAIHistory = if (restricted) @as(?bool, true) else null });
        try wire.validate(a, raw, limits.max.record);
        var view = self.index;
        const count = view.nodes.items.len;
        try limits.check(count, 1, limits.max.tokens);
        try limits.check(view.id_bytes, id.len, limits.max.frame);
        const nodes = try a.alloc(records.Node, count + 1);
        @memcpy(nodes[0..count], view.nodes.items);
        nodes[count] = .{ .id = id, .kind = .compaction, .openai_summary = restricted, .parent = view.leaf(), .offset = 0, .len = raw.len, .line = view.lines + 1 };
        view.nodes = .fromOwnedSlice(nodes);
        view.current = count;
        var problem: usize = 0;
        _ = try transcript.restore(self.gpa, a, &view, self.source(), 3, history, &problem, .{ .draft = raw, .cancel = cancel });
        const after = try @import("compaction.zig").tokens(a, history.entries.items, plan.model, plan.system, count);
        const result = try plan.result(a, summary, usage, after);
        return .{ .id = id, .line = try std.mem.concat(a, u8, &.{ raw, "\n" }), .result = result, .estimated_after = after, .openai_summary = restricted };
    }

    /// A private stat snapshot borrows the locked descriptor. No observable
    /// index or history change until the worker has synced and the owner joins.
    pub const Publication = struct {
        file: File,
        node: records.Node,
        label: ?records.Node = null,
        prefix: Bytes,
        confirmed: bool = false,
        pub fn write(self: *Publication, bytes: Bytes, cancel: *const os.Cancel) !void {
            try self.file.append(self.prefix, bytes, cancel);
            self.confirmed = true;
        }
    };
    pub fn reserveCheckpoint(self: *Journal, cp: Checkpoint) !Publication {
        const file = self.file orelse return error.UnsavedSession;
        const owned = self.pool.allocator();
        const label = if (cp.branch) |branch| branch.label_id else null;
        try self.index.reserve(owned, cp.id, label);
        const prefix: Bytes = if (self.index.needs_lf) "\n" else "";
        const offset = try std.math.add(usize, @intCast(file.info.size), prefix.len);
        var reservation: Publication = .{ .file = file, .prefix = prefix, .node = .{ .id = try owned.dupe(u8, cp.id), .kind = if (cp.warm) .usage else if (cp.branch != null) .branch_summary else .compaction, .openai_summary = cp.openai_summary, .parent = if (cp.branch) |branch| branch.parent else self.index.leaf(), .offset = offset, .len = if (cp.branch != null) cp.result.len else cp.line.len - 1, .line = self.index.lines + 1 } };
        if (label) |key| {
            const start = cp.result.len + 1;
            reservation.label = .{ .id = try owned.dupe(u8, key), .kind = .label, .parent = self.index.nodes.items.len, .offset = try std.math.add(usize, offset, start), .len = cp.line.len - start - 1, .line = reservation.node.line + 1 };
        }
        return reservation;
    }
    pub fn finishCheckpoint(self: *Journal, p: Publication, history: *msg.History, projected: *msg.History) void {
        self.file.?.poisoned = p.file.poisoned;
        if (!p.confirmed) return;
        self.file.?.info = p.file.info;
        self.index.addReserved(p.node);
        if (p.node.openai_summary) self.saved.has_openai = true;
        if (p.label) |label| self.index.addReserved(label);
        self.index.needs_lf = false;
        self.index.lines = if (p.label) |label| label.line else p.node.line;
        if (p.node.kind != .usage) std.mem.swap(msg.History, history, projected);
    }

    pub fn requireRows(self: *const Journal, n: usize) !void {
        if (n > limits.max.tokens - self.index.nodes.items.len or n > (limits.max.frame - self.index.id_bytes) / 32) return error.HistoryLimitExceeded;
    }

    /// An omitted attempt and all its matching results form one append batch.
    /// Return exactly the persisted rows, borrowed from the turn arena.
    pub fn omit(self: *Journal, a: Allocator, items: []const msg.Entry, targets: []const usize) ![]const wire.Raw {
        try self.check();
        const file = self.file orelse return error.UnsavedSession;
        try self.requireRows(targets.len);
        const count = self.index.nodes.items.len;
        for (targets) |target| {
            if (target >= items.len or items[target].hidden) return error.MissingSource;
            const i = items[target].source orelse return error.MissingSource;
            if (i >= count or self.index.nodes.items[i].kind != .message or self.index.nodes.items[i].role != items[target].message.role) return error.MissingSource;
        }
        errdefer self.index.rollback(count);
        var batch: Batch = .{ .a = a, .owned = self.pool.allocator(), .index = &self.index, .line = self.index.lines, .start = @intCast(file.info.size) };
        if (self.index.needs_lf) try batch.bytes.append(a, '\n');
        for (targets) |target| {
            const id = self.index.nodes.items[items[target].source.?].id;
            try batch.add(.context_edit, .{ .targetId = id, .replacement = .{ .bytes = "null" } });
        }
        const edits = try a.alloc(wire.Raw, targets.len);
        for (self.index.nodes.items[count..], edits) |node, *raw| raw.* = .{ .bytes = batch.bytes.items[node.offset - batch.start ..][0..node.len] };
        try self.flush(batch);
        return edits;
    }

    /// Offline management never falls back to a prefix or a different session.
    pub fn openExact(self: *Journal, choice: Bytes, shared: bool) !void {
        if (self.closed or self.file != null or self.index.nodes.items.len != 0) return error.SessionBusy;
        const a = self.pool.allocator();
        const id = try self.checkChoice(a, choice) orelse choice;
        if (!records.idValid(id)) return error.ExactSessionRequired;
        self.id = try a.dupe(u8, id);
        self.name = try fileName(a, id);
        self.file = self.openIndex(shared) catch |err| return if (err == error.SessionNotFound) error.ExactSessionRequired else err;
    }

    /// The returned ID borrows this journal. No model, tool or session hooks run.
    pub fn editFile(self: *Journal, choice: Bytes, target: Bytes, input: Bytes, cancel: *const os.Cancel) !Bytes {
        try cancel.check();
        try self.openExact(choice, false);
        try self.warnDamaged();
        var history: msg.History = .{};
        defer history.deinit(self.gpa);
        return self.edit(target, input, &history, cancel);
    }

    fn edit(self: *Journal, target: Bytes, input: Bytes, history: *msg.History, cancel: *const os.Cancel) !Bytes {
        try self.check();
        const file = self.file orelse return error.SessionNotFound;
        const idx = self.index.ids.get(target) orelse return error.EntryNotFound;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const owned = self.pool.allocator();
        const count = self.index.nodes.items.len;
        errdefer self.index.rollback(count);
        var batch: Batch = .{ .a = a, .owned = owned, .index = &self.index, .line = self.index.lines, .start = @intCast(file.info.size) };
        if (self.index.needs_lf) try batch.bytes.append(a, '\n');
        {
            var row = std.heap.ArenaAllocator.init(self.gpa);
            defer row.deinit();
            const value = try @import("context.zig").replacement(row.allocator(), self.index.nodes.items[idx], file.fd, input);
            try batch.add(.context_edit, .{ .targetId = target, .replacement = value });
        }
        const node = self.index.nodes.items[count];
        const draft = batch.bytes.items[node.offset - batch.start ..][0..node.len];
        var projected: msg.History = .{};
        defer projected.deinit(self.gpa);
        const saved = try transcript.restore(self.gpa, owned, &self.index, .{ .file = file.fd }, 3, &projected, &self.problem, .{ .draft = draft });
        try cancel.check();
        try self.flush(batch);
        self.saved = saved;
        std.mem.swap(msg.History, history, &projected);
        return node.id;
    }

    const Model = @import("../providers/chat.zig").Model;
    const Changes = struct { provider: ?msg.SavedProvider, level: ?msg.Thinking, title: bool };
    fn changes(self: *const Journal, model: Model, title: ?Bytes) !Changes {
        const provider = std.meta.stringToEnum(msg.SavedProvider, model.provider) orelse return error.UnsupportedProvider;
        const level = std.meta.stringToEnum(msg.Thinking, model.thinking) orelse return error.InvalidSavedThinking;
        const switched = self.saved.provider != provider or self.saved.virtual != model.virtual;
        return .{
            .provider = if (switched or !std.mem.eql(u8, self.saved.model orelse "", model.id)) provider else null,
            .level = if (switched or self.saved.thinking != level) level else null,
            .title = !std.mem.eql(u8, self.saved.title orelse "", title orelse ""),
        };
    }
    pub fn requireBatch(self: *const Journal, model: Model, title: ?Bytes, rows: usize) !void {
        const extra = try self.changes(model, title);
        try self.requireRows(rows + @intFromBool(extra.provider != null) + @intFromBool(extra.level != null) + @intFromBool(extra.title));
    }

    pub fn unsaved(self: *const Journal, entries: []msg.Entry) []msg.Entry {
        if (self.file != null) return &.{};
        // A fork before the first user can already contain projected custom messages.
        var pending = entries;
        if (self.staged != null) while (pending.len != 0 and pending[0].source != null) {
            pending = pending[1..];
        };
        return pending;
    }

    pub const PendingState = struct { arena: Allocator, data: wire.Raw, event: wire.Raw = undefined };
    pub fn record(self: *Journal, entries: []msg.Entry, model: Model, title: ?Bytes) !void {
        return self.recordWithState(entries, model, title, null);
    }
    pub fn recordWithState(self: *Journal, entries: []msg.Entry, model: Model, title: ?Bytes, state: ?*PendingState) !void {
        if (self.closed) return error.SessionClosed;
        const last = entries[entries.len - 1].message;
        if (state != null and (self.file != null or last.role != .assistant)) return error.InvalidRouteState;
        if (self.file == null and last.role != .user and last.role != .assistant) return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const owned = self.pool.allocator();
        const count = self.index.nodes.items.len;
        errdefer self.index.rollback(count);
        const initial = self.file == null;
        // A staged prefix and the new batch have independent budgets, one sync and one commit.
        var batch: Batch = .{ .a = a, .owned = owned, .index = &self.index, .line = self.index.lines, .start = if (self.file) |f| @intCast(f.info.size) else if (self.staged) |staged| staged.len else 0 };
        if (initial and self.staged == null) {
            try batch.bytes.appendSlice(a, try self.encodeHeader(a));
            try batch.bytes.append(a, '\n');
            batch.line += 1;
        } else if (self.index.needs_lf) try batch.bytes.append(a, '\n');
        var next = self.saved;
        if (last.role == .user or last.role == .assistant) {
            const extra = try self.changes(model, title);
            if (extra.provider) |provider| {
                if (provider == .openai) next.has_openai = true;
                next.provider = provider;
                next.model = try owned.dupe(u8, model.id);
                next.virtual = model.virtual;
                try batch.add(.model_change, .{ .provider = model.provider, .modelId = model.id, .rhoVirtual = if (model.virtual) true else null });
            }
            if (extra.level) |level| {
                next.thinking = level;
                try batch.add(.thinking_level_change, .{ .thinkingLevel = model.thinking });
            }
            if (extra.title) {
                next.title = if (title) |name| try owned.dupe(u8, name) else null;
                try batch.add(.session_info, .{ .name = next.title });
            }
        }
        const pending = if (initial) self.unsaved(entries) else entries[entries.len - 1 ..];
        for (pending, 0..) |entry, i| {
            if (i + 1 == pending.len) if (state) |staged| {
                const start = batch.bytes.items.len;
                try batch.add(.custom, .{ .route_state = staged.data });
                staged.event = .{ .bytes = try staged.arena.dupe(u8, batch.bytes.items[start .. batch.bytes.items.len - 1]) };
            };
            try batch.add(.message, .{ .message = entry.message });
        }
        if (last.role == .assistant and (last.stopReason == .toolUse or last.stopReason == .length)) {
            // Every accepted call commits one result with a new 32-byte entry ID.
            var results: usize = 0;
            for (last.content) |part| if (part == .call) {
                results += 1;
            };
            try limits.check(self.index.nodes.items.len, results, limits.max.tokens);
            try limits.check(self.index.id_bytes, results * 32, limits.max.frame);
        }
        if (initial) self.file = try File.open(self.location, self.name, .create);
        try self.flush(batch);
        self.releaseStaged();
        self.saved = next;
        const start = self.index.nodes.items.len - pending.len - @intFromBool(state != null);
        for (pending, 0..) |*entry, i| entry.source = start + i + @as(usize, @intFromBool(state != null and i + 1 == pending.len));
    }
};

test "a short write, sync failure or lost row cannot be replayed or become the next parent" {
    const t = std.testing;
    const Failure = struct {
        var calls: usize = 0;
        fn short(_: c_int, _: Bytes) !void {
            calls += 1;
            return error.WriteFailed;
        }
        fn written(_: c_int, _: Bytes) !void {
            calls += 1;
        }
        fn badSync(_: c_int) c_int {
            return -1;
        }
    };
    try t.expectError(error.SessionWriteOutcomeUnknown, emit(1, "a", Failure.short, Failure.badSync));
    try t.expectEqual(1, Failure.calls);
    try t.expectError(error.SessionSyncFailed, emit(1, "b", Failure.written, Failure.badSync));
    try t.expectEqual(2, Failure.calls);
    var index: records.Index = .{};
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]Bytes{ "ok", "lost" }, 0..) |id, i| try index.add(pool.allocator(), .{ .id = id, .parent = index.leaf(), .kind = .message, .offset = i, .len = 1, .line = i + 1 });
    index.rollback(1);
    try t.expect(!index.ids.contains("lost"));
    try t.expectEqualStrings("ok", index.parentValue(index.leaf()).string);
}

test "failed append rolls back metadata, IDs and leaf; only a verified reopen can advance" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(path);
    const dir = tmp.dir.handle;
    try t.expect(c.fchmod(dir, 0o700) == 0);
    var journal = try Journal.init(a, .{ .name = path }, path, "test");
    defer journal.deinit();
    var history: msg.History = .{};
    defer history.deinit(a);
    _ = try history.append(a, .{ .role = .user });
    const before = "{\"type\":\"session\",\"version\":3,\"format\":\"rho-v1\",\"cwd\":\"/\",\"id\":\"test\"}\n{\"type\":\"session_info\",\"id\":\"first\",\"parentId\":null,\"name\":\"old\"}\n";
    const file = try std.posix.openatZ(dir, journal.name.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .APPEND = true }, 0o600);
    defer _ = c.close(file);
    try os.write(file, before);
    const read_only = try std.posix.openatZ(dir, journal.name.ptr, .{}, 0);
    journal.file = .{ .dir = .{ .private = true, .root = .{ .cwd = path, .fd = c.dup(dir) } }, .name = journal.name, .fd = read_only, .info = try tree.stat(read_only) };
    _ = try journal.index.scan(journal.pool.allocator(), a, read_only, before.len, &journal.problem);
    journal.saved.title = "old";
    try t.expectError(error.SessionWriteOutcomeUnknown, journal.record(history.entries.items, .{ .id = "test" }, "lost"));
    try t.expectError(error.SessionWriteOutcomeUnknown, journal.check());
    try t.expectEqual(1, journal.index.ids.count());
    try t.expectEqualStrings("first", journal.index.parentValue(journal.index.leaf()).string);
    try t.expectEqualStrings("old", journal.saved.title.?);
    try t.expect(c.close(read_only) == 0);
    journal.file.?.fd = -1;
    try t.expectError(error.SessionCloseFailed, journal.finish());
    try t.expectError(error.SessionClosed, journal.record(history.entries.items, .{ .id = "test" }, null));
    try journal.finish(); // never close a reused descriptor
    var reopened = try Journal.init(a, .{ .name = path }, path, "test");
    defer reopened.deinit();
    reopened.file = .{ .dir = .{ .private = true, .root = .{ .cwd = path, .fd = c.dup(dir) } }, .name = reopened.name, .fd = c.dup(file), .info = try tree.stat(file) };
    _ = try reopened.index.scan(reopened.pool.allocator(), a, file, before.len, &reopened.problem);
    try reopened.record(history.entries.items, .{ .id = "test" }, "new");
    try t.expectEqualStrings("new", reopened.saved.title.?);
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const first = try reopened.index.nodes.items[1].read(pool.allocator(), .{ .file = file });
    try t.expectEqualStrings("first", try records.string(first, "parentId"));
    const source = history.entries.items[0].source.?;
    const id = reopened.index.nodes.items[source].id;
    const before_edit = (try tree.stat(file)).size;
    try t.expectError(error.InvalidContent, reopened.edit(id, "{\"content\":[{\"type\":\"text\"}]}", &history, &.{}));
    var cancel: os.Cancel = .{};
    cancel.stop();
    try t.expectError(error.Aborted, reopened.edit(id, "null", &history, &cancel));
    try t.expectEqual(source, reopened.index.leaf().?);
    try t.expectEqual(before_edit, (try tree.stat(file)).size);
    _ = try reopened.edit(id, "null", &history, &.{});
    try t.expectEqual(0, history.entries.items.len);
    _ = try reopened.edit(id, "{\"content\":\"restored\"}", &history, &.{});
    try t.expectEqual(source, history.entries.items[0].source.?);
    try t.expectEqualStrings("restored", history.entries.items[0].message.content[0].text);
    const before_call = reopened.index.nodes.items.len;
    const size = (try tree.stat(file)).size;
    reopened.index.id_bytes = limits.max.frame - 32;
    _ = try history.append(a, .{ .role = .assistant, .stopReason = .toolUse, .content = &.{.{ .call = .{ .id = "a", .name = "write", .arguments = .{ .bytes = "{}" } } }} });
    try t.expectError(error.LimitExceeded, reopened.record(history.entries.items, .{ .id = "test" }, "new"));
    try t.expectEqual(before_call, reopened.index.nodes.items.len);
    try t.expectEqual(size, (try tree.stat(file)).size);
}

test "worker sync does not advance the owner cursor and late cancellation cannot undo it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.expect(c.fchmod(tmp.dir.handle, 0o700) == 0);
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var j = try Journal.init(t.allocator, .{ .name = path }, path, "test");
    defer j.deinit();
    var h: msg.History = .{};
    defer h.deinit(t.allocator);
    var projected: msg.History = .{};
    defer projected.deinit(t.allocator);
    // tmpDir lives inside the checkout, never open it as the user's state directory.
    const fd = try std.posix.openatZ(tmp.dir.handle, j.name.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .APPEND = true }, 0o600);
    var header = std.heap.ArenaAllocator.init(t.allocator);
    defer header.deinit();
    try os.write(fd, try j.encodeHeader(header.allocator()));
    try os.write(fd, "\n");
    j.file = .{ .dir = .{ .private = true, .root = .{ .cwd = path, .fd = c.dup(tmp.dir.handle) } }, .name = j.name, .fd = fd, .info = try tree.stat(fd) };
    j.index.lines = 1;
    _ = try h.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = "keep" }} });
    try j.record(h.entries.items, .{ .id = "test" }, null);
    const old = j.index.leaf().?;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var cancel: os.Cancel = .{};
    const cp = try j.previewCheckpoint(arena.allocator(), .{ .model = .{ .id = "test" }, .system = .{ .tokens = 0 }, .first = old, .firstKeptEntryId = j.index.nodes.items[old].id, .tokensBefore = 10, .history = &.{}, .prefix = &.{}, .previous = null, .previous_details = .{ .readFiles = &.{}, .modifiedFiles = &.{} }, .details = .{ .readFiles = &.{}, .modifiedFiles = &.{} } }, "summary", null, &projected, &cancel);
    var reservation = try j.reserveCheckpoint(cp);
    cancel.stop();
    try t.expectError(error.Aborted, reservation.write(cp.line, &cancel));
    try j.check();
    cancel = .{};
    try reservation.write(cp.line, &cancel);
    cancel.stop();
    try t.expectEqual(old, j.index.leaf().?);
    try t.expectEqual(1, h.entries.items.len);
    j.finishCheckpoint(reservation, &h, &projected);
    try j.check();
    try t.expectEqualStrings(cp.id, j.index.nodes.items[j.index.leaf().?].id);
    try t.expectEqual(.compactionSummary, h.entries.items[0].message.role);
}

test "import cancellation precedes opening the source or creating a copy" {
    var cancel: os.Cancel = .{};
    cancel.stop();
    var problem: usize = 0;
    const a = std.testing.allocator;
    try std.testing.expectError(error.Aborted, @import("import.zig").copy(a, a, .{ .name = "" }, "/", "missing", false, &problem, &cancel));
}
