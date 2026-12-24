//! One transient status row; only the final folded result enters scrollback.
const std = @import("std");
const events = @import("../protocol/events.zig");
const limits = @import("../limits.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Status = struct {
    active: std.StringHashMapUnmanaged(usize) = .empty,
    visible: bool = false,

    pub fn reset(self: *Status, gpa: Allocator) void {
        var keys = self.active.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        self.active.deinit(gpa);
        self.* = .{};
    }
    pub fn clear(self: *Status, term: anytype) !void {
        if (self.visible) try term.write("\r\x1b[2K");
        self.visible = false;
    }
    fn update(self: *Status, gpa: Allocator, e: events.Event) !?usize {
        const id = e.toolCallId orelse return null;
        switch (e.type) {
            .tool_execution_start => {
                if (self.active.contains(id)) return null;
                try limits.check(self.active.count(), 1, limits.max.blocks);
                const key = try gpa.dupe(u8, id);
                errdefer gpa.free(key);
                try self.active.put(gpa, key, 0);
                return 0;
            },
            .tool_execution_update => {
                const bytes = self.active.getPtr(id) orelse return null;
                const partial = e.partialResult orelse return null;
                var size: usize = 0;
                for (partial.content) |block| if (block.visibleText()) |text| {
                    size +|= text.len;
                };
                if (bytes.* == size) return null;
                bytes.* = size;
                return size;
            },
            .tool_execution_end => {
                const item = self.active.fetchRemove(id) orelse return null;
                gpa.free(item.key);
                return item.value;
            },
            else => return null,
        }
    }
    pub fn render(self: *Status, gpa: Allocator, term: anytype, e: events.Event) !void {
        const size = try self.update(gpa, e) orelse return;
        const done = e.type == .tool_execution_end;
        if (!term.ansi and e.type == .tool_execution_update) return;
        try self.clear(term);
        const name = e.toolName orelse "unknown";
        const effect = std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "bash");
        var buf: [256]u8 = undefined;
        var progress: [64]u8 = undefined;
        const label: Bytes = if (done) (if (e.isError == true) "failed" else "done") else if (e.type == .tool_execution_update)
            try std.fmt.bufPrint(&progress, "preview {d} B", .{size})
        else if (effect) "requested" else "running";
        const safe = for (name) |ch| {
            if (ch < 32 or ch > 126) break false;
        } else true;
        const line = try std.fmt.bufPrint(&buf, "[tool {s} {s}]", .{ if (safe) name[0..@min(120, name.len)] else "custom", label });
        const width = if (term.ansi) @max(1, term.columns() -| 1) else line.len;
        try term.write(line[0..@min(width, line.len)]);
        if (done or !term.ansi) try term.write("\r\n") else self.visible = true;
    }
};

test "parallel tools sharing a name replace snapshots by id and reject late progress" {
    const t = std.testing;
    var status: Status = .{};
    defer status.reset(t.allocator);
    for ([_]Bytes{ "one", "two" }) |id| _ = try status.update(t.allocator, .{ .type = .tool_execution_start, .toolName = "read", .toolCallId = id });
    const event = events.Event{ .type = .tool_execution_update, .toolCallId = "two", .partialResult = .{ .content = &.{.{ .text = "abc" }} } };
    try t.expectEqual(3, (try status.update(t.allocator, event)).?);
    try t.expect(try status.update(t.allocator, event) == null);
    try t.expectEqual(0, status.active.get("one").?);
    try t.expectEqual(3, (try status.update(t.allocator, .{ .type = .tool_execution_end, .toolCallId = "two" })).?);
    try t.expect(try status.update(t.allocator, event) == null);
}
