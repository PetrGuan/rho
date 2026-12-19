//! Script-free, flat view of the selected raw branch. All transcript values go
//! through a single text context, never attributes, URL targets, scripts or CSS.
const std = @import("std");
const limits = @import("limits.zig");
const wire = @import("protocol/wire.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

const header =
    \\<!doctype html><html lang="en"><head><meta charset="utf-8">
    \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>ρ Rho · Local session</title>
    \\<style>
    \\:root{color-scheme:light dark;font:1rem/1.5 system-ui,sans-serif}
    \\body{margin:2rem auto;padding:0 1rem;max-width:65rem;overflow-wrap:anywhere}
    \\h1{font-size:1.35rem}details{border-top:1px solid #8888;padding:.6rem 0}
    \\summary{cursor:pointer;font-weight:600}code{font-size:.82rem;font-weight:400}
    \\pre{white-space:pre-wrap;overflow-wrap:anywhere;unicode-bidi:plaintext;tab-size:4}
    \\</style></head><body><h1>ρ Rho · Local session</h1>
    \\<p>Raw active branch. Earlier versions and hidden messages may contain private data. Images are omitted.</p>
    \\<p>Session <code>
;

pub const Document = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn append(self: *Document, data: Bytes) !void {
        try limits.append(self.gpa, &self.bytes, data, limits.max.history);
    }
    pub fn start(self: *Document, session: Bytes) !void {
        try self.append(header);
        try self.text(session);
        try self.append("</code></p>\n");
    }
    fn text(self: *Document, data: Bytes) !void {
        var it = (try std.unicode.Utf8View.init(data)).iterator();
        var start_at: usize = 0;
        while (it.i < data.len) {
            const pos = it.i;
            const ch = it.nextCodepoint().?;
            const escaped: Bytes = switch (ch) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#39;",
                '\r' => if (it.i < data.len and data[it.i] == '\n') "" else "\n",
                0...8, 11, 12, 14...31, 127...159, 0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => "�",
                else => continue,
            };
            try self.append(data[start_at..pos]);
            try self.append(escaped);
            start_at = it.i;
        }
        try self.append(data[start_at..]);
    }
    fn content(self: *Document, a: Allocator, body: Value) !void {
        if (body == .string) return self.text(body.string);
        if (body != .array) return error.InvalidContent;
        for (body.array.items, 0..) |part, i| {
            if (i != 0) try self.append("\n");
            const kind = try wire.str(part, "type") orelse return error.InvalidContent;
            if (std.mem.eql(u8, kind, "text")) {
                try self.text(try wire.str(part, "text") orelse return error.InvalidContent);
            } else if (std.mem.eql(u8, kind, "toolCall")) {
                try self.append("[call] ");
                try self.text(try wire.str(part, "name") orelse "tool");
                if (wire.field(part, "arguments")) |args| {
                    try self.append(" ");
                    try self.text(try wire.encode(a, args));
                }
            } else if (std.mem.eql(u8, kind, "image")) {
                try self.append("[image omitted]");
            } else if (std.mem.eql(u8, kind, "thinking")) {
                try self.append("[reasoning omitted]");
            } else try self.append("[unsupported block]");
        }
    }
    pub fn row(self: *Document, a: Allocator, data: Value) !void {
        const id = try wire.str(data, "id") orelse return error.InvalidSessionRecord;
        const kind = try wire.str(data, "type") orelse return error.InvalidSessionRecord;
        const m = if (std.mem.eql(u8, kind, "message")) wire.field(data, "message") orelse return error.InvalidContent else data;
        const role = if (std.mem.eql(u8, kind, "message")) try wire.str(m, "role") orelse return error.InvalidContent else kind;
        const open = std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant");
        try self.append(if (open) "<details open><summary>" else "<details><summary>");
        try self.text(role);
        if (try wire.str(m, "toolName")) |tool| {
            try self.append(" · ");
            try self.text(tool);
        }
        try self.append(" · <code>");
        try self.text(id);
        // An initial LF immediately following the pre tag is dropped by HTML parsers.
        try self.append("</code></summary><pre><!---->");
        if (wire.field(m, "content")) |body| {
            try self.content(a, body);
            if (try wire.str(m, "errorMessage")) |reason| {
                try self.append("\n");
                try self.text(reason);
            }
        } else if (std.mem.eql(u8, kind, "context_edit")) {
            try self.append("Target: ");
            try self.text(try wire.str(data, "targetId") orelse return error.InvalidContextEdit);
            try self.append("\n");
            const value = wire.field(data, "replacement") orelse return error.InvalidContextEdit;
            if (value == .null) try self.append("[hidden in context]") else try self.content(a, wire.field(value, "content") orelse return error.InvalidContextEdit);
        } else {
            for ([_]Bytes{ "summary", "modelId", "thinkingLevel", "name", "label", "customType", "kind" }) |field| {
                if (try wire.str(data, field)) |value| {
                    try self.text(value);
                    break;
                }
            }
        }
        try self.append("</pre></details>\n");
    }
};

test "an opaque ID, markup, bidi and terminal controls stay inert text" {
    const t = std.testing;
    var out = Document{ .gpa = t.allocator };
    defer out.bytes.deinit(t.allocator);
    try out.text("月🌙\"'<>\x1b&\u{202e}\r\nend\r");
    try t.expectEqualStrings("月🌙&quot;&#39;&lt;&gt;�&amp;�\nend\n", out.bytes.items);
}
