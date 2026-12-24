//! Owner-side llama catalog and search state. Pi extensions/llama/{ui,model-kind,provider}.ts
//! Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const limits = @import("limits.zig");
const validModel = @import("protocol/message.zig").validModel;
pub const service = @import("models/llama.zig");
pub const Cancel = @import("platform.zig").Cancel;

test {
    _ = service;
}

pub const Model = struct {
    id: Bytes,
    source: enum { preset, models_dir, cache, unknown } = .unknown,
    args: []const Bytes = &.{},
    status: enum { loaded, sleeping, loading, unloading, downloading, unloaded } = .unloaded,
    chat: bool = true,
    decision: bool = false,
    failed: bool = false,
    context_window: u64 = 0,
    thinking: bool = false,

    pub fn probeTemplate(self: Model) bool {
        return self.chat and (self.status == .loaded or self.status == .sleeping);
    }
};
pub const Kind = union(enum) { preset, models_dir, unknown, cache, preset_repo: Bytes, preset_draft: Bytes };

fn sameRepo(cache: Bytes, repo: Bytes) bool {
    if (std.mem.findScalar(u8, repo, ':') != null) return std.ascii.eqlIgnoreCase(cache, repo);
    return repo.len != 0 and cache.len > repo.len + 1 and cache[repo.len] == ':' and std.ascii.startsWithIgnoreCase(cache, repo);
}
pub fn classify(model: Model, catalog: []const Model) Kind {
    switch (model.source) {
        .preset => return .preset,
        .models_dir => return .models_dir,
        .unknown => return .unknown,
        .cache => {},
    }
    for ([_]Bytes{ "--hf-repo", "--hf-repo-draft" }, 0..) |flag, kind| {
        for (catalog) |preset| {
            if (preset.source != .preset or preset.args.len < 2) continue;
            for (preset.args[0 .. preset.args.len - 1], preset.args[1..]) |arg, value| {
                if (std.mem.eql(u8, arg, flag) and sameRepo(model.id, value)) {
                    return if (kind == 0) .{ .preset_repo = preset.id } else .{ .preset_draft = preset.id };
                }
            }
        }
    }
    return .cache;
}

pub fn repository(text: Bytes) bool {
    if (!validModel(text)) return false;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => return false,
        else => {},
    };
    const pair = std.mem.cutScalar(u8, text, '/') orelse return false;
    if (pair[0].len == 0 or pair[1].len == 0 or std.mem.findAny(u8, pair[0], ":\\") != null or std.mem.findAny(u8, pair[1], "/\\") != null) return false;
    if (std.mem.cutScalar(u8, pair[1], ':')) |tag| return tag[0].len != 0 and tag[1].len != 0 and std.mem.findScalar(u8, tag[1], ':') == null;
    return true;
}

pub fn matches(query: Bytes, id: Bytes) bool {
    if (std.mem.findScalar(u8, query, ':') != null and repository(query)) return std.ascii.eqlIgnoreCase(query, id);
    var i: usize = 0;
    var it = (std.unicode.Utf8View.init(id) catch return false).iterator();
    while (i < query.len) {
        const cp = it.nextCodepointSlice() orelse return false;
        if (std.ascii.startsWithIgnoreCase(query[i..], cp)) i += cp.len;
    }
    return true;
}

pub const Ticket = u64;
pub const Load = struct { ticket: Ticket, id: Bytes };
pub const Selector = struct {
    gpa: Allocator,
    version: Ticket = 0,
    phase: enum { idle, searching, loading, closed } = .idle,
    query: Bytes = "",
    rows: []const Bytes = &.{},
    selected: usize = 0,
    browsed: bool = false,
    pin_selection: bool = false,
    loading: Bytes = "",
    active: Bytes = "",

    pub fn deinit(self: *Selector) void {
        self.close();
        self.gpa.free(self.active);
    }
    fn freeRows(self: *Selector) void {
        for (self.rows) |id| self.gpa.free(id);
        self.gpa.free(self.rows);
        self.rows = &.{};
    }
    pub fn close(self: *Selector) void {
        self.phase = .closed;
        self.freeRows();
        self.gpa.free(self.query);
        self.query = "";
        self.gpa.free(self.loading);
        self.loading = "";
    }
    /// A pending search can still show matches from the previous result set.
    pub fn begin(self: *Selector, text: Bytes) !Ticket {
        if (self.phase == .closed) return error.SelectorClosed;
        const query = std.mem.trim(u8, text, " \t\r\n");
        if (query.len > 4096 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        const next = try std.math.add(Ticket, self.version, 1);
        const copy = try self.gpa.dupe(u8, query);
        errdefer self.gpa.free(copy);
        const changed = !std.mem.eql(u8, self.query, query);
        if (changed) {
            try self.replace(query, self.rows, null);
            self.browsed = false;
        }
        self.gpa.free(self.query);
        self.query = copy;
        self.gpa.free(self.loading);
        self.loading = "";
        self.version = next;
        self.phase = .searching;
        return next;
    }
    fn replace(self: *Selector, query: Bytes, ids: []const Bytes, preferred: ?Bytes) !void {
        try limits.check(0, ids.len, 1024);
        var list: std.ArrayList(Bytes) = .empty;
        errdefer {
            for (list.items) |id| self.gpa.free(id);
            list.deinit(self.gpa);
        }
        var selected: ?usize = null;
        var total: usize = 0;
        for (ids) |id| {
            if (!validModel(id) or !std.unicode.utf8ValidateSlice(id)) return error.InvalidModel;
            try limits.check(total, id.len, 1024 * 1024);
            total += id.len;
            if (!matches(query, id)) continue;
            if (preferred) |wanted| if (std.mem.eql(u8, wanted, id)) {
                selected = list.items.len;
            };
            try list.ensureUnusedCapacity(self.gpa, 1);
            list.appendAssumeCapacity(try self.gpa.dupe(u8, id));
        }
        const rows = try list.toOwnedSlice(self.gpa);
        self.freeRows();
        self.rows = rows;
        self.selected = selected orelse 0;
        self.pin_selection = selected != null;
    }
    pub fn publish(self: *Selector, ticket: Ticket, ids: []const Bytes) !bool {
        if (self.phase != .searching or self.version != ticket) return false;
        try self.replace(self.query, ids, if (self.pin_selection) self.rows[self.selected] else null);
        self.phase = .idle;
        return true;
    }
    pub fn move(self: *Selector, up: bool) void {
        const n = self.rows.len;
        if (n == 0 or self.phase == .loading) return;
        if (self.browsed and !self.pin_selection) {
            self.selected = if (up) n - 1 else 0;
        } else self.selected = (self.selected + if (up) n - 1 else 1) % n;
        self.browsed = true;
        self.pin_selection = true;
    }
    /// The caller owns Load.id; the selector independently pins the intended target.
    pub fn confirm(self: *Selector, a: Allocator) !Load {
        if (self.phase == .loading or self.phase == .closed) return error.SelectorUnavailable;
        if (self.browsed and !self.pin_selection) return error.ModelNotFound;
        const id = if (!self.browsed and repository(self.query)) self.query else if (self.rows.len != 0) self.rows[self.selected] else return error.ModelNotFound;
        const next = try std.math.add(Ticket, self.version, 1);
        const pinned = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(pinned);
        const copy = try a.dupe(u8, id);
        self.loading = pinned;
        self.phase = .loading;
        self.version = next;
        return .{ .ticket = next, .id = copy };
    }
    pub fn finishLoad(self: *Selector, ticket: Ticket, loaded: ?Model) bool {
        if (self.phase != .loading or self.version != ticket) return false;
        self.phase = .idle;
        defer self.loading = "";
        if (loaded) |model| if (model.chat and !model.failed and model.status == .loaded and std.mem.eql(u8, model.id, self.loading)) {
            self.gpa.free(self.active);
            self.active = self.loading;
            return true;
        };
        self.gpa.free(self.loading);
        return false;
    }
};

test "out-of-order searches cannot replace a browsed identity, and a failed load preserves the active model" {
    const t = std.testing;
    var s: Selector = .{ .gpa = t.allocator };
    defer s.deinit();
    const first = try s.begin("qw");
    try t.expect(try s.publish(first, &.{ "qwen/a", "qwen/b", "qwen/c" }));
    const old = try s.begin("qwe");
    const latest = try s.begin("qwen");
    s.move(false);
    s.move(false);
    try t.expect(try s.publish(latest, &.{ "qwen/new", "qwen/c", "qwen/b" }));
    try t.expect(!try s.publish(old, &.{"qwen/late"}));
    const load = try s.confirm(t.allocator);
    defer t.allocator.free(load.id);
    try t.expectEqualStrings("qwen/c", load.id);
    try t.expect(s.finishLoad(load.ticket, .{ .id = load.id, .status = .loaded }));
    const refresh = try s.begin("qwen");
    try t.expect(try s.publish(refresh, &.{"qwen/new"}));
    try t.expectError(error.ModelNotFound, s.confirm(t.allocator));
    const again = try s.begin("qwen");
    try t.expect(try s.publish(again, &.{ "qwen/best", "qwen/new" }));
    try t.expectError(error.ModelNotFound, s.confirm(t.allocator));
    s.move(false);
    const next = try s.confirm(t.allocator);
    defer t.allocator.free(next.id);
    try t.expectEqualStrings("qwen/best", next.id);
    try t.expect(!s.finishLoad(next.ticket, null));
    try t.expectEqualStrings("qwen/c", s.active);
}

test "typed repositories win until browsing; fixed preset tags never match another quantization" {
    const t = std.testing;
    for ([_]bool{ false, true }) |browse| {
        var s: Selector = .{ .gpa = t.allocator };
        defer s.deinit();
        const id = try s.begin("org/mo");
        try t.expect(try s.publish(id, &.{ "org/model:Q4", "org/model:Q8" }));
        if (browse) s.move(false);
        const load = try s.confirm(t.allocator);
        defer t.allocator.free(load.id);
        try t.expectEqualStrings(if (browse) "org/model:Q8" else "org/mo", load.id);
        s.close();
        try t.expect(!s.finishLoad(load.ticket, .{ .id = load.id, .status = .loaded }));
    }
    const rows = [_]Model{.{ .id = "preset", .source = .preset, .args = &.{ "--hf-repo", "ORG/Model:Q4", "--hf-repo-draft", "org/other" } }};
    try t.expect(classify(.{ .id = "org/model:q4", .source = .cache }, &rows) == .preset_repo);
    try t.expect(classify(.{ .id = "org/model:Q8", .source = .cache }, &rows) == .cache);
    try t.expect(!matches("org/model:Q4", "org/model:Q4_K_M"));
    try t.expect(matches("org/model:Q4", "ORG/Model:q4"));
    try t.expect(classify(.{ .id = "org/other:q8", .source = .cache }, &rows) == .preset_draft);
}
