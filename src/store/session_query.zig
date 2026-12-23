//! Field-local matching, following Pi session-selector-search.ts (MIT, Earendil Inc.).
const std = @import("std");
const sys = @import("system");
const cli = @import("../cli.zig");
const unicode = @import("../platform/unicode.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

// Keep ICU optional, as for history search. A compiled matcher borrows its current subject.
const Regex = struct {
    lib: std.DynLib,
    handle: *sys.URegularExpression,
    close: @TypeOf(&sys.uregex_close),
    set: @TypeOf(&sys.uregex_setText),
    find: @TypeOf(&sys.uregex_find),

    fn symbol(lib: *std.DynLib, comptime name: [:0]const u8) !@TypeOf(&@field(sys, name)) {
        return lib.lookup(@TypeOf(&@field(sys, name)), name) orelse error.UnicodeLibraryUnavailable;
    }

    fn init(a: Allocator, pattern: Bytes) !Regex {
        if (pattern.len == 0) return error.InvalidSessionRegex;
        var lib = try std.DynLib.openZ("/usr/lib/libicucore.A.dylib");
        errdefer lib.close();
        const open = try symbol(&lib, "uregex_open");
        const close = try symbol(&lib, "uregex_close");
        const text = try std.unicode.utf8ToUtf16LeAlloc(a, pattern);
        var status: sys.UErrorCode = 0;
        const re = open(text.ptr, @intCast(text.len), sys.UREGEX_CASE_INSENSITIVE, null, &status) orelse return error.InvalidSessionRegex;
        errdefer close(re);
        if (status > 0) return error.InvalidSessionRegex;
        (try symbol(&lib, "uregex_setStackLimit"))(re, 1024 * 1024, &status);
        (try symbol(&lib, "uregex_setTimeLimit"))(re, 100, &status);
        if (status > 0) return error.RegexLimitUnavailable;
        return .{ .lib = lib, .handle = re, .close = close, .set = try symbol(&lib, "uregex_setText"), .find = try symbol(&lib, "uregex_find") };
    }

    fn matches(self: Regex, a: Allocator, field: Bytes) !bool {
        const text = try std.unicode.utf8ToUtf16LeAllocZ(a, field);
        var status: sys.UErrorCode = 0;
        self.set(self.handle, text.ptr, @intCast(text.len), &status);
        defer {
            var reset: sys.UErrorCode = 0;
            self.set(self.handle, &[_]u16{0}, 0, &reset);
        }
        const found = self.find(self.handle, 0, &status);
        if (status > 0) return error.SessionRegexLimit;
        return found != 0;
    }
};

fn normalize(a: Allocator, fold: *unicode.Fold, text: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, text.len);
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var space = false;
    while (it.nextCodepoint()) |cp| {
        if (cli.whitespace(cp)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) try out.append(a, ' ');
        space = false;
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(try fold.scalar(cp), &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

fn subsequence(needle: Bytes, field: Bytes) bool {
    var query = std.unicode.Utf8View.initUnchecked(needle).iterator();
    var text = std.unicode.Utf8View.initUnchecked(field).iterator();
    while (query.nextCodepoint()) |wanted| {
        while (text.nextCodepoint()) |cp| {
            if (cp == wanted) break;
        } else return false;
    }
    return true;
}

pub const Fields = struct { name: Bytes = "", id: Bytes, cwd: Bytes, messages: Bytes = "" };
const Token = struct { value: Bytes, phrase: bool };
pub const Query = struct {
    tokens: std.ArrayList(Token) = .empty,
    regex: ?Regex = null,
    fold: unicode.Fold = .{},
    named: bool,

    pub fn init(a: Allocator, raw: Bytes, named: bool) !Query {
        if (raw.len > 1024) return error.SessionQueryTooLong;
        var q = Query{ .named = named };
        errdefer q.deinit();
        const input = try cli.trimPipe(raw);
        if (std.mem.cutPrefix(u8, input, "re:")) |rest| {
            q.regex = try Regex.init(a, try cli.trimPipe(rest));
            return q;
        }
        const text = try normalize(a, &q.fold, input);
        const balanced = std.mem.countScalar(u8, text, '"') % 2 == 0;
        var phrase = false;
        var start: usize = 0;
        for (0..text.len + 1) |i| {
            const quote = balanced and i < text.len and text[i] == '"';
            if (i != text.len and !quote and (phrase or text[i] != ' ')) continue;
            const part = std.mem.trim(u8, text[start..i], " ");
            if (part.len != 0) {
                if (q.tokens.items.len == 32) return error.SessionQueryTooLong;
                try q.tokens.append(a, .{ .value = part, .phrase = phrase });
            }
            if (quote) phrase = !phrase;
            start = i + 1;
        }
        return q;
    }

    pub fn deinit(self: *Query) void {
        if (self.regex) |*re| {
            re.close(re.handle);
            re.lib.close();
        }
        self.fold.deinit();
    }

    pub fn empty(self: *const Query) bool {
        return self.tokens.items.len == 0 and self.regex == null;
    }

    pub fn score(self: *Query, a: Allocator, fields: Fields) !?u8 {
        if (self.named and (try cli.trimPipe(fields.name)).len == 0) return null;
        if (self.regex) |re| {
            if (fields.name.len != 0 and try re.matches(a, fields.name)) return 0;
            for ([_]Bytes{ fields.id, fields.cwd, fields.messages }) |field| if (try re.matches(a, field)) return 1;
            return null;
        }
        if (self.empty()) return 0;
        const name = try normalize(a, &self.fold, fields.name);
        const cwd = try normalize(a, &self.fold, fields.cwd);
        const id = try normalize(a, &self.fold, fields.id);
        var messages: ?Bytes = null;
        var rank: u8 = 0;
        for (self.tokens.items) |token| {
            const s = token.value;
            if (std.mem.find(u8, name, s) != null) continue;
            rank += 1;
            if (std.mem.find(u8, id, s) != null or std.mem.find(u8, cwd, s) != null) continue;
            if (messages == null) messages = try normalize(a, &self.fold, fields.messages);
            if (std.mem.find(u8, messages.?, s) != null) continue;
            if (token.phrase or (!subsequence(s, name) and !subsequence(s, cwd))) return null;
            rank += 1;
        }
        return rank;
    }
};

test "session query separates fields and folds Unicode, whitespace and whole words" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields: Fields = .{ .id = "a-b-c", .name = "Fuzzy", .cwd = "/work", .messages = "Brave node\n  CVE café" };
    for ([_]Bytes{ "fzy \"NODE cve\" CAFÉ", "re:\\bbrave\\b", "FUZZY wrk" }) |s| {
        var q = try Query.init(a, s, true);
        defer q.deinit();
        try t.expect(try q.score(a, fields) != null);
        var blank = fields;
        blank.name = " \u{3000}";
        try t.expect(try q.score(a, blank) == null);
    }
    for ([_]Bytes{ "zzybra", "\"Fuzzy Brave\"", "re:fuzzy.*brave", "abc", "bve", "\"fzy\"", "\"node" }) |s| {
        var q = try Query.init(a, s, false);
        defer q.deinit();
        try t.expect(try q.score(a, fields) == null);
    }
    for ([_]Bytes{ "re:", "re:(" }) |s| try t.expectError(error.InvalidSessionRegex, Query.init(a, s, false));
}
