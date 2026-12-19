//! Bounded head projection for ls, fd -0 and ripgrep's match/context stream.
// Pi core/tools/{grep,find,ls,truncate}.ts (MIT, Earendil Inc.).
const std = @import("std");
const rt = @import("../runtime.zig");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const cap = 50 * 1024;
pub const Kind = enum { ls, find, grep };

pub const Rows = struct {
    a: Allocator,
    kind: Kind,
    limit: usize,
    buffer: std.ArrayList(u8) = .empty,
    lines: usize = 0,
    bytes: usize = 0,
    kept: usize = 0,
    more: bool = false,
    long: bool = false,

    pub fn add(self: *Rows, line: Bytes) !void {
        if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidUtf8;
        self.bytes = try std.math.add(usize, self.bytes, line.len + @as(usize, @intFromBool(self.lines != 0)));
        self.lines += 1;
        if (self.bytes > cap) return;
        if (self.kept != 0) try self.buffer.append(self.a, '\n');
        try self.buffer.appendSlice(self.a, line);
        self.kept += 1;
    }

    pub fn finish(self: *Rows) !rt.Result {
        const text = self.buffer.items;
        if (self.lines == 0) return .{ .text = switch (self.kind) {
            .ls => "(empty directory)",
            .find => "No files found matching pattern",
            .grep => "No matches found",
        } };
        if (!self.more and !self.long and self.bytes <= cap) return .{ .text = text };
        var notes: std.ArrayList(Bytes) = .empty;
        if (self.more) {
            const noun: Bytes = switch (self.kind) {
                .ls => "entries",
                .find => "results",
                .grep => "matches",
            };
            const extra: Bytes = if (self.kind == .ls) "" else ", or refine pattern";
            try notes.append(self.a, try self.a.print("{d} {s} limit reached. Use limit={d} for more{s}", .{ self.limit, noun, self.limit * 2, extra }));
        }
        if (self.bytes > cap) try notes.append(self.a, "50.0KB limit reached");
        if (self.long) try notes.append(self.a, "Some lines truncated to 500 chars. Use read tool to see full lines");
        const truncation = .{ .truncated = true, .truncatedBy = "bytes", .content = text, .totalBytes = self.bytes, .totalLines = self.lines, .outputLines = self.kept, .outputBytes = text.len, .maxBytes = cap };
        return .{
            .text = try self.a.print("{s}\n\n[{s}]", .{ text, try std.mem.join(self.a, ". ", notes.items) }),
            .details = .{ .bytes = try wire.encode(self.a, .{
                .entryLimitReached = if (self.more and self.kind == .ls) self.limit else null,
                .resultLimitReached = if (self.more and self.kind == .find) self.limit else null,
                .matchLimitReached = if (self.more and self.kind == .grep) self.limit else null,
                .linesTruncated = if (self.long) @as(?bool, true) else null,
                .truncation = if (self.bytes > cap) @as(?@TypeOf(truncation), truncation) else null,
            }) },
        };
    }
};

fn rgText(a: Allocator, obj: std.json.Value) !Bytes {
    if (try wire.str(obj, "text")) |text| return text;
    const encoded = try wire.str(obj, "bytes") orelse return error.InvalidSearchRecord;
    const dec = std.base64.standard.Decoder;
    const raw = try a.alloc(u8, try dec.calcSizeForSlice(encoded));
    try dec.decode(raw, encoded);
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    const Sink = struct {
        arena: Allocator,
        text: std.ArrayList(u8) = .empty,
        pub fn decoded(self: *@This(), s: Bytes) !void {
            try limits.append(self.arena, &self.text, s, limits.max.frame);
        }
    };
    var sink: Sink = .{ .arena = a };
    var decoder: @import("utf8.zig").Decoder = .{};
    try decoder.push(raw, &sink);
    try decoder.end(&sink);
    return sink.text.items;
}

fn clip(line: Bytes) Bytes {
    if (line.len <= 500) return line;
    var units: usize = 0;
    var end: usize = 0;
    while (end < line.len and units < 500) {
        const n = std.unicode.utf8ByteSequenceLength(line[end]) catch unreachable;
        units += if (n == 4) @as(usize, 2) else 1;
        if (units <= 500) end += n;
    }
    return line[0..end];
}

pub const Stream = struct {
    rows: *Rows,
    gpa: Allocator,
    cancel: *const os.Cancel,
    single_file: ?Bytes = null,
    context: usize = 0,
    frame: std.ArrayList(u8) = .empty,
    matches: usize = 0,
    last: Bytes = "",
    through: u64 = 0,

    pub fn deinit(self: *Stream) void {
        self.frame.deinit(self.gpa);
    }

    pub fn push(self: *Stream, data: Bytes) !void {
        const separator: u8 = if (self.rows.kind == .find) 0 else '\n';
        var pos: usize = 0;
        while (pos < data.len) {
            try self.cancel.check();
            const end = std.mem.findScalarPos(u8, data, pos, separator) orelse data.len;
            try limits.append(self.gpa, &self.frame, data[pos..end], limits.max.frame);
            if (end == data.len) return;
            const line = self.frame.items;
            if (self.rows.kind == .find) {
                if (self.rows.lines == self.rows.limit) self.rows.more = true else try self.rows.add(std.mem.cutPrefix(u8, line, "./") orelse line);
            } else try self.event(line);
            self.frame.clearRetainingCapacity();
            pos = end + 1;
        }
    }

    fn event(self: *Stream, line: Bytes) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const record = try wire.parse(a, line);
        const kind = try wire.str(record, "type") orelse return error.InvalidSearchRecord;
        const hit = std.mem.eql(u8, kind, "match");
        if (!hit and !std.mem.eql(u8, kind, "context")) return;
        const data = wire.field(record, "data") orelse return error.InvalidSearchRecord;
        const raw_path = self.single_file orelse try rgText(a, wire.field(data, "path") orelse return error.InvalidSearchRecord);
        const path = std.mem.cutPrefix(u8, raw_path, "./") orelse raw_path;
        const number = try wire.number(data, "line_number") orelse return error.InvalidSearchRecord;
        const before_limit = self.matches < self.rows.limit;
        const in_window = std.mem.eql(u8, self.last, path) and number <= self.through;
        if (before_limit or in_window) {
            const s = try rgText(a, wire.field(data, "lines") orelse return error.InvalidSearchRecord);
            const without_lf = std.mem.cutSuffix(u8, s, "\n") orelse s;
            const body = std.mem.cutSuffix(u8, without_lf, "\r") orelse without_lf;
            const prefix = clip(body);
            const marker: Bytes = if (prefix.len < body.len) "... [truncated]" else "";
            if (marker.len > 0) self.rows.long = true;
            const sep: u8 = if (hit and before_limit) ':' else '-';
            try self.rows.add(try a.print("{s}{c}{d}{c} {s}{s}", .{ path, sep, number, sep, prefix, marker }));
        }
        if (hit and before_limit) {
            self.matches += 1;
            if (self.matches == self.rows.limit) {
                self.last = try self.rows.a.dupe(u8, path);
                self.through = number +| self.context;
            }
        } else if (hit) self.rows.more = true;
        // An extra match proves truncation; include the previous match's trailing context first.
        if (self.rows.more and !(in_window and number < self.through)) return error.SearchComplete;
    }
};
