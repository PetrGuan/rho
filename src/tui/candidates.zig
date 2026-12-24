//! Explicit Tab only. Candidates are text, never attachments, tool approvals or executable paths.
// Pi tui/src/autocomplete.ts:getSuggestions, applyCompletion, getFileSuggestions (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const sys = @import("system");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const cli = @import("../cli.zig");
const Catalog = @import("../resources.zig").Catalog;
const commands = @import("commands.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const max_choices = 256;

fn separator(cp: u21) bool {
    return cli.whitespace(cp) or switch (cp) {
        '。', '、', '，', '．', '：', '；', '！', '？', '（', '）', '「', '」', '【', '】', '《', '》', '“', '”', '‘', '’', '…', '—' => true,
        else => false,
    };
}
fn startsSpace(text: Bytes) bool {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    return cli.whitespace(it.nextCodepoint() orelse return false);
}
fn safe(name: Bytes) bool {
    var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 0x7f...0x9f, '"', '\\', 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => return false,
        else => {},
    };
    return true;
}
fn needsQuotes(value: Bytes) bool {
    var it = std.unicode.Utf8View.initUnchecked(value).iterator();
    while (it.nextCodepoint()) |cp| if (separator(cp)) return true;
    return false;
}

pub const Token = struct {
    start: usize,
    end: usize,
    raw: Bytes,
    command: bool = false,
    theme: bool = false,
    model: bool = false,
    delimiter: ?u8 = null,
    arguments: bool = false,
    mention: bool = false,
    quoted: bool = false,
    space: bool = false,

    /// Never infer a prefix through a folded paste, or from a truncated start of a quoted token.
    pub fn parse(text: Bytes, cursor: usize) ?Token {
        const before = text[0..cursor];
        const line = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        if (cursor - line > 4096) return null;
        var it = std.unicode.Utf8View.initUnchecked(before[line..]).iterator();
        var start = line;
        var quoted = false;
        while (it.i < it.bytes.len) {
            const at = line + it.i;
            const cp = it.nextCodepoint().?;
            if (cp == '"') {
                if (!quoted and (at == start or std.mem.eql(u8, text[start..at], "@"))) quoted = true else quoted = false;
            } else if (!quoted and (separator(cp) or (at == start and (cp == '(' or cp == '[' or cp == '{' or cp == '<' or cp == '`')))) start = line + it.i;
        }
        const prefix = before[start..];
        const after = text[cursor..];
        if (start == 0 and std.mem.startsWith(u8, prefix, "/")) {
            if (prefix.len > 257 or std.mem.findScalar(u8, prefix[1..], '/') != null or !safe(prefix)) return null;
            if (after.len != 0 and !startsSpace(after)) return null;
            const rest = cli.trimPipe(after) catch return null;
            return .{ .start = 0, .end = cursor, .command = true, .raw = prefix[1..], .space = after.len == 0, .delimiter = if (after.len == 0) null else after[0], .arguments = rest.len != 0 };
        }
        if (after.len == 0 and start == "/theme ".len and std.mem.startsWith(u8, before, "/theme ")) {
            return .{ .start = 0, .end = cursor, .command = true, .theme = true, .raw = prefix };
        }
        if (after.len == 0 and std.mem.startsWith(u8, before, "/model ") and line == 0) {
            return .{ .start = 0, .end = cursor, .command = true, .model = true, .raw = before["/model ".len..] };
        }
        // Built-in arguments are opaque IDs, export names or summary instructions, not paths.
        if (start > 0) {
            const leading = cli.trimPipe(before[0..start]) catch return null;
            if ((commands.builtin(leading) catch return null) != null) return null;
        }
        const mention = std.mem.startsWith(u8, prefix, "@");
        const path = prefix[@intFromBool(mention)..];
        const raw = if (quoted) std.mem.cutPrefix(u8, path, "\"") orelse return null else path;
        if (raw.len >= std.posix.PATH_MAX or !safe(raw) or std.mem.startsWith(u8, raw, "/") or std.mem.startsWith(u8, raw, "~")) return null;
        const end = cursor + @intFromBool(quoted and std.mem.startsWith(u8, after, "\""));
        return .{ .start = start, .end = end, .raw = raw, .mention = mention, .quoted = quoted, .space = mention and !startsSpace(text[end..]) };
    }
};

pub const Item = struct {
    value: Bytes,
    label: ?Bytes = null,
    session: ?SessionKey = null,
    directory: bool = false,
    inside_quote: bool = false,

    fn earlier(_: void, a: Item, b: Item) bool {
        if (a.directory != b.directory) return a.directory;
        const x = std.mem.trimStart(u8, a.value, "\"");
        const y = std.mem.trimStart(u8, b.value, "\"");
        const order = std.ascii.orderIgnoreCase(x, y);
        return if (order == .eq) std.mem.lessThan(u8, x, y) else order == .lt;
    }
};

pub const SessionKey = struct {
    cwd: Bytes,
    id: Bytes,

    pub fn own(self: SessionKey, a: Allocator) !SessionKey {
        return .{ .cwd = try a.dupe(u8, self.cwd), .id = try a.dupe(u8, self.id) };
    }
    pub fn find(self: SessionKey, items: []const Item) ?usize {
        for (items, 0..) |item, i| {
            const key = item.session orelse continue;
            if (std.mem.eql(u8, self.cwd, key.cwd) and std.mem.eql(u8, self.id, key.id)) return i;
        }
        return null;
    }
};

pub fn settings(a: Allocator, query: Bytes, s: *const @import("../session.zig").Session) ![]const Item {
    var list: std.ArrayList(Item) = .empty;
    for (std.enums.values(commands.Setting)) |setting| {
        const name = @tagName(setting);
        if (std.ascii.findIgnoreCase(name, query) == null) continue;
        try list.append(a, .{
            .value = try a.print("/settings {s}", .{name}),
            .label = try a.print("{s} {s}", .{ if (setting.selected(s)) @as(Bytes, "*") else " ", name }),
        });
    }
    return list.items;
}

pub fn branches(a: Allocator, query: Bytes, nodes: []const @import("../store/records.zig").Node, leaf: ?usize) ![]const Item {
    var list: std.ArrayList(Item) = .empty;
    const nearest = try a.alloc(?usize, nodes.len);
    for (nodes, 0..) |node, i| {
        nearest[i] = if (node.parent) |p| nearest[p] else null;
        if (node.kind == .context_edit or !safe(node.id)) continue;
        const kind = if (node.role) |role| @tagName(role) else @tagName(node.kind);
        if (std.ascii.findIgnoreCase(node.id, query) == null and std.ascii.findIgnoreCase(kind, query) == null) continue;
        nearest[i] = i;
    }
    const current = if (leaf) |i| nearest[i] else null;
    var end = nodes.len;
    while (end > 0 and list.items.len < max_choices) {
        end -= 1;
        if (nearest[end] != end) continue;
        const node = nodes[end];
        const kind = if (node.role) |role| @tagName(role) else @tagName(node.kind);
        const parent = if (node.parent) |p| nearest[p] else null;
        const id = try std.json.Stringify.valueAlloc(a, node.id, .{});
        const prefix = if (current == end) @as(Bytes, "*") else " ";
        try list.append(a, .{
            .value = try a.print("/tree {s}", .{node.id}),
            .label = if (parent) |p|
                try a.print("{s} {s} {s} <- {s}", .{ prefix, id, kind, try std.json.Stringify.valueAlloc(a, nodes[p].id, .{}) })
            else
                try a.print("{s} {s} {s}", .{ prefix, id, kind }),
        });
    }
    return list.items;
}

test "tree matches keep exact identifiers and skip filtered parents" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const nodes = [_]@import("../store/records.zig").Node{
        .{ .id = "first", .parent = null, .kind = .message, .role = .user, .offset = 0, .len = 0, .line = 1 },
        .{ .id = "ignored", .parent = 0, .kind = .context_edit, .offset = 0, .len = 0, .line = 2 },
        .{ .id = " exact ", .parent = 1, .kind = .message, .role = .user, .offset = 0, .len = 0, .line = 3 },
    };
    const list = try branches(pool.allocator(), "USER", &nodes, 2);
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("/tree  exact ", list[0].value);
    try t.expectEqualStrings("* \" exact \" user <- \"first\"", list[0].label.?);
    try t.expectEqual(0, (try branches(pool.allocator(), "ignored", &nodes, 2)).len);
}

fn addCommand(a: Allocator, list: *std.ArrayList(Item), token: Token, name: Bytes) !void {
    const bare = std.mem.cutPrefix(u8, name, "skill:") orelse name;
    if (!std.ascii.startsWithIgnoreCase(name, token.raw) and !std.ascii.startsWithIgnoreCase(bare, token.raw)) return;
    if (!safe(name)) return;
    if (list.items.len == max_choices) return error.TooManyChoices;
    try list.append(a, .{ .value = try a.print("/{s}{s}", .{ name, if (token.space) @as(Bytes, " ") else "" }) });
}

pub fn models(a: Allocator, token: Token, scope: []const @import("../models/scope.zig").Member) ![]const Item {
    var list: std.ArrayList(Item) = .empty;
    for (scope) |model| {
        if (!safe(model.id) or !@import("../local_models.zig").matches(token.raw, model.id)) continue;
        if (list.items.len == 1024) return error.TooManyChoices;
        const item = Item{
            .value = try a.print("/model {s}", .{model.id}),
            .label = if ((try cli.trimPipe(model.id)).len == model.id.len) null else try a.print("/model \"{s}\"", .{model.id}),
        };
        if (std.mem.eql(u8, token.raw, model.id)) try list.insert(a, 0, item) else try list.append(a, item);
    }
    return list.items;
}

pub fn slash(a: Allocator, token: Token, catalog: ?Catalog) ![]const Item {
    var list: std.ArrayList(Item) = .empty;
    if (token.theme) {
        if (catalog != null) for ([_]Bytes{ "system", "light", "dark", "light/dark" }) |name| {
            if (std.ascii.startsWithIgnoreCase(name, token.raw)) try list.append(a, .{ .value = try a.print("/theme {s}", .{name}) });
        };
        if (catalog) |current| for (current.themes) |file| {
            if (std.ascii.startsWithIgnoreCase(file.name, token.raw)) try list.append(a, .{ .value = try a.print("/theme {s}", .{file.name}) });
        };
        return list.items;
    }
    for (std.enums.values(commands.Builtin)) |action| {
        if (token.arguments and !commands.acceptsArguments(action, token.delimiter.?)) continue;
        if (catalog != null or commands.offline(action)) try addCommand(a, &list, token, @tagName(action));
    }
    if (catalog) |current| for (current.invocations()) |cmd| {
        if (std.meta.stringToEnum(commands.Builtin, cmd.name) != null) continue;
        if (cmd.source == .skill and token.delimiter != null and token.delimiter != ' ') continue;
        try addCommand(a, &list, token, cmd.name);
    };
    std.mem.sortUnstable(Item, list.items, {}, Item.earlier);
    return list.items;
}

fn reserved(name: Bytes) bool {
    return std.ascii.eqlIgnoreCase(name, ".git") or std.ascii.eqlIgnoreCase(name, ".rho") or std.ascii.eqlIgnoreCase(name, ".pi");
}

fn pathItem(a: Allocator, token: Token, base: Bytes, name: Bytes, directory: bool) !Item {
    const quote = token.quoted or needsQuotes(base) or needsQuotes(name);
    // A literal first component must not become a trigger or wrapper on the next Tab.
    const escape = std.mem.findScalar(u8, "!@~([{<`", if (base.len == 0) name[0] else base[0]) != null;
    var out: std.ArrayList(u8) = .empty;
    if (quote) try out.append(a, '"');
    if (escape) try out.appendSlice(a, "./");
    try out.appendSlice(a, base);
    try out.appendSlice(a, name);
    if (directory) try out.append(a, '/');
    if (quote) try out.append(a, '"');
    if (token.space and !directory) try out.append(a, ' ');
    return .{ .value = out.items, .directory = directory, .inside_quote = directory and quote };
}

/// A single local directory, descriptor-relative throughout. Never read a candidate's body.
pub fn paths(a: Allocator, token: Token, cwd: Bytes, credentials: tree.CredentialFiles, cancel: *const os.Cancel) ![]const Item {
    try cancel.check();
    const deadline = os.nowMs(.MONOTONIC) + 500;
    const cut = if (std.mem.findScalarLast(u8, token.raw, '/')) |i| i + 1 else 0;
    const base = token.raw[0..cut];
    const needle = token.raw[cut..];
    var parts = std.mem.splitScalar(u8, base, '/');
    while (parts.next()) |part| if (reserved(part)) return error.OutsideWorktree;
    const root = try tree.Root.launch(cwd);
    defer root.close();
    const path = try std.mem.concat(a, u8, &.{ base, "_" });
    const parent = try tree.Parent.open(root.fd, path, false, cancel);
    defer parent.close();
    const fd = try std.posix.openat(parent.dir, ".", .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    const dir = c.fdopendir(fd) orelse {
        _ = c.close(fd);
        return error.DirectoryReadFailed;
    };
    defer _ = c.closedir(dir);
    var volume: sys.struct_statfs = undefined;
    if (sys.fstatfs(fd, &volume) != 0 or volume.f_flags & sys.MNT_LOCAL == 0) return error.UnsupportedVolume;
    var list: std.ArrayList(Item) = .empty;
    var scanned: usize = 0;
    while (true) {
        try cancel.check();
        if (os.nowMs(.MONOTONIC) >= deadline) return error.CompletionTimeout;
        c._errno().* = 0;
        const row = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.DirectoryReadFailed;
            break;
        };
        if (row.namlen == 0 or row.namlen >= row.name.len or row.name[row.namlen] != 0) return error.InvalidDirectoryEntry;
        const name = row.name[0..row.namlen];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        scanned += 1;
        if (scanned > 4096) return error.DirectoryTooLarge;
        if (!std.ascii.startsWithIgnoreCase(name, needle) or (name[0] == '.' and needle.len == 0) or reserved(name) or !safe(name)) continue;
        const z = try std.posix.toPosixPath(name);
        const info = try tree.lookup(fd, &z) orelse return error.FileChanged;
        const directory = c.S.ISDIR(info.mode);
        if (!directory and !c.S.ISREG(info.mode)) continue;
        if (base.len + name.len + @intFromBool(directory) >= std.posix.PATH_MAX) continue;
        credentials.check(fd, name, info) catch |err| switch (err) {
            error.ProtectedCredential => continue,
            else => return err,
        };
        if (list.items.len == max_choices) return error.TooManyChoices;
        try list.append(a, try pathItem(a, token, base, name, directory));
    }
    try cancel.check();
    try root.verify();
    const again = try tree.Parent.open(root.fd, path, false, cancel);
    defer again.close();
    if (!tree.sameFile(try tree.stat(fd), try tree.stat(again.dir))) return error.FileChanged;
    if (os.nowMs(.MONOTONIC) >= deadline) return error.CompletionTimeout;
    std.mem.sortUnstable(Item, list.items, {}, Item.earlier);
    return list.items;
}

test "the token is cursor-relative and retains directory, quote and trigger context" {
    const t = std.testing;
    for ([_]Bytes{ "@/etc", "/a/b", "bad\x00name", "~/path", "quote\\test" }) |bad| try t.expect(Token.parse(bad, bad.len) == null);
    const before = "look，(@\"a b/part";
    const token = Token.parse(before ++ "\" after", before.len).?;
    try t.expect(token.quoted and token.mention and !token.command and !token.space);
    try t.expectEqualStrings("a b/part", token.raw);
    try t.expectEqual("look，(".len, token.start);
    try t.expectEqual(before.len + 1, token.end);
    const slash_token = Token.parse("/tre id", 4).?;
    try t.expect(slash_token.command and !slash_token.space);
}

test "unavailable resources leave only built-ins that can still run" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const list = try slash(pool.allocator(), Token.parse("/", 1).?, null);
    try std.testing.expectEqual(6, list.len);
    for (list) |item| try std.testing.expect(commands.offline(try commands.builtin(std.mem.trimEnd(u8, item.value, " "))));
}
