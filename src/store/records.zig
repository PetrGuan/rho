//! Streaming JSONL scanner and immutable byte-offset index. Never repairs its input.
// Pi core/session-manager.ts:287-355, 610-754 (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const scan_limit = 1024 * 1024;
pub const format = "rho-v1";

pub fn idValid(id: Bytes) bool {
    return prefixValid(id) and std.ascii.isAlphanumeric(id[id.len - 1]);
}

pub fn prefixValid(id: Bytes) bool {
    if (id.len == 0 or id.len > 128 or !std.ascii.isAlphanumeric(id[0])) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    return true;
}

pub fn string(v: Value, key: Bytes) !Bytes {
    const s = try wire.str(v, key) orelse return error.InvalidSessionRecord;
    if (s.len == 0) return error.InvalidSessionRecord;
    return s;
}

pub const Header = struct {
    id: Bytes,
    cwd: Bytes,
    version: u64,
    native: bool,
    timestamp: ?Bytes,
    parent_session: ?Bytes,
    end: usize = 0,
    pub fn parse(value: Value) !Header {
        if (!std.mem.eql(u8, try string(value, "type"), "session")) return error.NotSession;
        const version = if (wire.field(value, "version") != null) try wire.number(value, "version") orelse return error.InvalidSessionVersion else 1;
        if (version < 1 or version > 3) return error.UnsupportedSessionVersion;
        const id = try string(value, "id");
        const cwd = try string(value, "cwd");
        if (!std.fs.path.isAbsolute(cwd) or std.mem.findScalar(u8, cwd, 0) != null) return error.InvalidSessionCwd;
        const native = std.mem.eql(u8, try wire.str(value, "format") orelse "", format);
        if (native and (version != 3 or !idValid(id))) return error.NotSession;
        const timestamp = try wire.str(value, "timestamp");
        if (timestamp) |time| if (time.len > 64) return error.InvalidTimestamp;
        return .{ .id = id, .cwd = cwd, .version = version, .native = native, .timestamp = timestamp, .parent_session = try wire.str(value, "parentSession") };
    }
};

const Row = struct { offset: usize, bytes: Bytes, terminated: bool };

fn readAt(fd: c_int, buf: []u8, offset: usize) !usize {
    while (os.signalStatus() == 0) {
        const n = c.pread(fd, buf.ptr, buf.len, @intCast(offset));
        if (n > 0) return @intCast(n);
        if (n == 0 or c.errno(n) != .INTR) return error.SessionReadFailed;
    }
    return error.Aborted;
}

pub const Reader = struct {
    fd: c_int,
    size: usize,
    gpa: Allocator,
    pos: usize = 0,
    window: [32768]u8 = undefined,
    rest: Bytes = "",
    pending: std.ArrayList(u8) = .empty,

    pub fn nextValue(self: *Reader, pool: *std.heap.ArenaAllocator, cancel: *const os.Cancel) !?Value {
        while (try self.next()) |row| {
            try cancel.check();
            _ = pool.reset(.free_all);
            if (try parse(pool.allocator(), row)) |value| return value;
        }
        return null;
    }

    fn next(self: *Reader) !?Row {
        if (self.pos == self.size) return null;
        const offset = self.pos;
        self.pending.clearRetainingCapacity();
        while (true) {
            if (self.rest.len == 0) {
                const n = try readAt(self.fd, self.window[0..@min(self.window.len, self.size - self.pos)], self.pos);
                self.rest = self.window[0..n];
            }
            const len = std.mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
            const lf = len != self.rest.len;
            const part = self.rest[0..len];
            const consumed = len + @as(usize, @intFromBool(lf));
            self.pos += consumed;
            self.rest = self.rest[consumed..];
            if (lf or self.pos == self.size) {
                if (self.pending.items.len == 0) return .{ .offset = offset, .bytes = part, .terminated = lf };
                try limits.append(self.gpa, &self.pending, part, limits.max.record);
                return .{ .offset = offset, .bytes = self.pending.items, .terminated = lf };
            }
            try limits.append(self.gpa, &self.pending, part, limits.max.record);
        }
    }
};

fn parse(a: Allocator, row: Row) !?Value {
    var bytes = row.bytes;
    if (row.offset == 0) bytes = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    if (std.mem.trim(u8, bytes, " \t\r").len == 0) return null;
    return wire.parseLimited(a, bytes, limits.max.record) catch |err| switch (err) {
        error.SyntaxError, error.UnexpectedEndOfInput, error.InvalidUtf8 => null,
        else => return err,
    };
}

pub fn discover(a: Allocator, gpa: Allocator, fd: c_int, size: usize) !?Header {
    var reader: Reader = .{ .gpa = gpa, .fd = fd, .size = @min(size, scan_limit) };
    defer reader.pending.deinit(gpa);
    while (try reader.next()) |row| {
        if (!row.terminated and size > scan_limit) return null;
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        const value = try parse(pool.allocator(), row) orelse continue;
        var h = try Header.parse(value);
        if (!h.native) return null;
        h.cwd = try a.dupe(u8, h.cwd);
        h.id = try a.dupe(u8, h.id);
        h.timestamp = null;
        h.parent_session = null;
        return h;
    }
    return null;
}

pub fn roleOf(v: Value, version: u64) !msg.Role {
    const tag = try string(v, "role");
    if (version < 3 and std.mem.eql(u8, tag, "hookMessage")) return .custom;
    const role = std.meta.stringToEnum(msg.Role, tag) orelse return error.UnsupportedSessionRole;
    // Summary roles are synthesized from their own records, not executable message rows.
    if (role == .compactionSummary or role == .branchSummary) return error.UnsupportedSessionRole;
    return role;
}

// Establish compatibility before classifying any error in the same record as recoverable.
pub fn compatible(kind: Kind, value: Value, version: u64) !void {
    const m = switch (kind) {
        .message => wire.field(value, "message") orelse return error.InvalidSessionRecord,
        .custom_message => value,
        else => return,
    };
    const role = if (kind == .custom_message) msg.Role.custom else try roleOf(m, version);
    if (role == .system) return;
    const body = wire.field(m, "content") orelse return;
    if (body != .array) return;
    for (body.array.items) |part| {
        const tag = try string(part, "type");
        if (std.mem.eql(u8, tag, "text")) continue;
        if ((role == .user or role == .custom or role == .toolResult) and std.mem.eql(u8, tag, "image")) continue;
        if (role == .assistant and (std.mem.eql(u8, tag, "thinking") or std.mem.eql(u8, tag, "toolCall"))) continue;
        return error.UnsupportedSessionBlock;
    }
}

// A broken parent graph has no verifiable active path. Only skip it if a full
// independent scan rules out a pending operation; ambiguous data fails closed.
pub fn inert(gpa: Allocator, fd: c_int, size: usize) !bool {
    var reader: Reader = .{ .gpa = gpa, .fd = fd, .size = size };
    defer reader.pending.deinit(gpa);
    var first = true;
    while (try reader.next()) |row| {
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        if (std.mem.trim(u8, row.bytes, " \t\r").len == 0) continue;
        const value = try parse(pool.allocator(), row) orelse return false;
        if (first) {
            first = false;
            if (!(try Header.parse(value)).native) return false;
            continue;
        }
        const kind = std.meta.stringToEnum(Kind, try string(value, "type")) orelse return false;
        try compatible(kind, value, 3);
        if (kind == .compaction or kind == .context_edit or kind == .branch_summary) return false;
        if (kind != .message) continue;
        const body = wire.field(value, "message") orelse return false;
        const role = try string(body, "role");
        if (std.mem.eql(u8, role, "assistant")) {
            if (!std.mem.eql(u8, try string(body, "stopReason"), "stop")) return false;
        } else if (!std.mem.eql(u8, role, "system") and !std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "custom")) return false;
    }
    return !first;
}

pub fn readRange(fd: c_int, buf: []u8, offset: usize) !void {
    var n: usize = 0;
    while (n < buf.len) n += try readAt(fd, buf[n..], offset + n);
}

pub const Kind = enum { message, model_change, thinking_level_change, session_info, label, usage, custom, custom_message, context_edit, compaction, branch_summary };
pub const Source = union(enum) { file: c_int, staged: Bytes };
pub const Node = struct {
    id: Bytes,
    parent: ?usize,
    kind: Kind,
    role: ?msg.Role = null,
    openai_summary: bool = false,
    offset: usize,
    len: usize,
    line: usize,

    /// Owned by a even if the pending data is flushed while an RPC reply is in flight.
    pub fn raw(self: Node, a: Allocator, source: Source) !Bytes {
        const data = try a.alloc(u8, self.len);
        errdefer a.free(data);
        switch (source) {
            .file => |fd| try readRange(fd, data, self.offset),
            .staged => |bytes| {
                try limits.check(self.offset, self.len, bytes.len);
                @memcpy(data, bytes[self.offset..][0..self.len]);
            },
        }
        return data;
    }
    pub fn read(self: Node, a: Allocator, source: Source) !Value {
        return wire.parseLimited(a, try self.raw(a, source), limits.max.record);
    }
};

pub const Index = struct {
    ids: std.StringHashMapUnmanaged(usize) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    current: ?usize = null,
    id_bytes: usize = 0,
    needs_lf: bool = false,
    lines: usize = 0,
    damaged: usize = 0,
    last_damaged: usize = 0,
    first_damaged_entry: ?usize = null,

    pub fn add(self: *Index, a: Allocator, node: Node) !void {
        try self.reserve(a, node.id, null);
        self.addReserved(node);
    }
    fn checkId(self: *const Index, id: Bytes) !void {
        if (id.len == 0 or id.len > 1024) return error.InvalidEntryId;
        if (self.ids.contains(id)) return error.DuplicateEntryId;
    }
    pub fn reserve(self: *Index, a: Allocator, id: Bytes, extra: ?Bytes) !void {
        try self.checkId(id);
        if (extra) |key| {
            try self.checkId(key);
            if (std.mem.eql(u8, id, key)) return error.DuplicateEntryId;
        }
        const n: u32 = if (extra != null) 2 else 1;
        try limits.check(self.nodes.items.len, n, limits.max.tokens);
        try limits.check(self.id_bytes, id.len + (if (extra) |second| second.len else 0), limits.max.frame);
        try self.nodes.ensureUnusedCapacity(a, n);
        try self.ids.ensureUnusedCapacity(a, n);
    }
    pub fn addReserved(self: *Index, node: Node) void {
        self.ids.putAssumeCapacityNoClobber(node.id, self.nodes.items.len);
        self.current = self.nodes.items.len;
        self.nodes.appendAssumeCapacity(node);
        self.id_bytes += node.id.len;
    }
    pub fn rollback(self: *Index, count: usize) void {
        while (self.nodes.items.len > count) {
            const node = self.nodes.pop().?;
            self.current = node.parent;
            _ = self.ids.remove(node.id);
            self.id_bytes -= node.id.len;
        }
    }
    pub fn leaf(self: *const Index) ?usize {
        return self.current;
    }
    pub fn atEnd(self: *const Index) bool {
        return if (self.current) |i| i + 1 == self.nodes.items.len else self.nodes.items.len == 0;
    }
    pub fn parentValue(self: *const Index, parent: ?usize) Value {
        return if (parent) |idx| .{ .string = self.nodes.items[idx].id } else .null;
    }
    pub fn branch(self: *const Index, a: Allocator, selected: ?usize) ![]usize {
        var chain: std.ArrayList(usize) = .empty;
        var cursor = selected;
        while (cursor) |i| {
            try chain.append(a, i);
            cursor = self.nodes.items[i].parent;
        }
        std.mem.reverse(usize, chain.items);
        return chain.items;
    }

    pub fn scan(self: *Index, owned: Allocator, gpa: Allocator, fd: c_int, size: usize, problem: *usize) !Header {
        var r: Reader = .{ .fd = fd, .size = size, .gpa = gpa };
        defer r.pending.deinit(gpa);
        var header: ?Header = null;
        while (r.pos < size) {
            problem.* = self.lines + 1;
            const row = (try r.next()).?;
            self.lines += 1;
            self.needs_lf = !row.terminated;
            var pool = std.heap.ArenaAllocator.init(gpa);
            defer pool.deinit();
            const data = try parse(pool.allocator(), row) orelse {
                if (std.mem.trim(u8, row.bytes, " \t\r").len > 0) {
                    self.damaged += 1;
                    if (header != null and self.first_damaged_entry == null) self.first_damaged_entry = self.lines;
                    self.last_damaged = self.lines;
                }
                continue;
            };
            if (header == null) {
                var h = try Header.parse(data);
                h.id = try owned.dupe(u8, h.id);
                h.cwd = try owned.dupe(u8, h.cwd);
                if (h.timestamp) |timestamp| h.timestamp = try owned.dupe(u8, timestamp);
                if (h.parent_session) |parent| h.parent_session = try owned.dupe(u8, parent);
                h.end = r.pos;
                header = h;
                continue;
            }
            const kind = std.meta.stringToEnum(Kind, try string(data, "type")) orelse return error.UnsupportedSessionEntry;
            const legacy = header.?.version == 1;
            if (legacy and (wire.field(data, "id") != null or wire.field(data, "parentId") != null)) return error.InvalidSessionVersion;
            const id = if (legacy) try owned.print("{x:0>8}", .{self.nodes.items.len + 1}) else try owned.dupe(u8, try string(data, "id"));
            const parent: ?usize = if (legacy) self.leaf() else blk: {
                const field = wire.field(data, "parentId") orelse return error.MissingParent;
                if (field == .null) break :blk null;
                if (field != .string) return error.InvalidParent;
                if (std.mem.eql(u8, id, field.string)) return error.CyclicParent;
                // Requiring an earlier parent rules out forward links and cycles without recursion.
                break :blk self.ids.get(field.string) orelse return error.MissingOrForwardParent;
            };
            // A hint for navigation only; full compatibility and pairing are checked on the chosen path.
            const role = if (kind == .message) roleOf(wire.field(data, "message") orelse Value.null, header.?.version) catch null else null;
            // Older checkpoints aren't decoded again during projection. Keep the route bit here.
            var restricted = false;
            if (kind == .compaction or kind == .branch_summary) if (wire.field(data, "rhoOpenAIHistory")) |flag| {
                if (flag != .bool) return error.InvalidSessionRecord;
                restricted = flag.bool;
            };
            try self.add(owned, .{ .id = id, .parent = parent, .kind = kind, .role = role, .openai_summary = restricted, .offset = row.offset, .len = row.bytes.len, .line = self.lines });
        }
        const result = header orelse return error.NotSession;
        problem.* = 0;
        return result;
    }
};
