//! Borrowed events. Listeners finish in registration order before the owner advances.
const std = @import("std");
const msg = @import("message.zig");
const wire = @import("wire.zig");
const Bytes = []const u8;

pub const Delta = struct {
    type: enum { text_start, text_delta, text_end, thinking_start, thinking_delta, thinking_end, toolcall_start, toolcall_delta, toolcall_end },
    contentIndex: usize,
    id: ?Bytes = null,
    toolName: ?Bytes = null,
    delta: ?Bytes = null,
    content: ?Bytes = null,
    toolCall: ?msg.Call = null,
};

pub const ToolView = struct {
    content: []const msg.Block,
    structuredContent: ?wire.Structured = null,
    details: ?wire.Raw = null,
};

const Appended = union(enum) {
    custom_message: []const msg.Block,
    edit: wire.Raw,
    route_state: wire.Raw,
    pub fn jsonStringify(self: Appended, w: *std.json.Stringify) !void {
        switch (self) {
            .custom_message => |content| try w.write(.{ .type = .custom_message, .content = content }),
            .edit, .route_state => |raw| try w.write(raw),
        }
    }
};

pub const Reason = enum { threshold, overflow };
const Result = union(enum) {
    tool: ToolView,
    compaction: wire.Raw,
    pub fn jsonStringify(self: Result, w: *std.json.Stringify) !void {
        switch (self) {
            inline else => |value| try w.write(value),
        }
    }
};

pub const Event = struct {
    type: enum { agent_start, turn_start, message_start, message_update, message_end, tool_execution_start, tool_execution_update, tool_execution_end, turn_end, agent_end, agent_settled, entry_appended, auto_retry_start, auto_retry_end, compaction_start, compaction_end },
    reason: ?Reason = null,
    requestOutcomeUnknown: ?bool = null,
    message: ?msg.Message = null,
    textReplaced: ?bool = null,
    entry: ?Appended = null,
    attempt: ?u8 = null,
    maxAttempts: ?u8 = null,
    delayMs: ?u32 = null,
    errorMessage: ?Bytes = null,
    finalError: ?Bytes = null,
    success: ?bool = null,
    messages: ?[]const msg.Entry = null,
    assistantMessageEvent: ?Delta = null,
    usage: ?msg.Usage = null,
    toolResults: ?[]const msg.Entry = null,
    toolName: ?Bytes = null,
    toolCallId: ?Bytes = null,
    args: ?wire.Raw = null,
    partialResult: ?ToolView = null,
    result: ?Result = null,
    durationMs: ?i64 = null,
    isError: ?bool = null,
    aborted: ?bool = null,
    willRetry: ?bool = null,
};

pub const Listener = struct {
    ctx: *anyopaque,
    notify: *const fn (*anyopaque, Event) anyerror!void,
};

/// Owner-thread state observable by listeners. Call IDs borrow the committed assistant entry.
pub const Progress = struct {
    streaming: ?msg.Role = null,
    ids: [@import("../limits.zig").max.blocks]Bytes = undefined,
    pending: usize = 0,
    settled_aborted: bool = false,

    fn apply(self: *Progress, event: Event) !void {
        switch (event.type) {
            .message_start => self.streaming = event.message.?.role,
            .message_end, .agent_end => self.streaming = null,
            .agent_settled => self.settled_aborted = event.aborted == true,
            .tool_execution_start => {
                if (self.pending == self.ids.len) return error.LimitExceeded;
                self.ids[self.pending] = event.toolCallId.?;
                self.pending += 1;
            },
            .tool_execution_end => {
                for (self.ids[0..self.pending], 0..) |id, i| {
                    if (!std.mem.eql(u8, id, event.toolCallId.?)) continue;
                    self.pending -= 1;
                    self.ids[i] = self.ids[self.pending];
                    break;
                } else return error.UnknownCallId;
            },
            else => {},
        }
    }
};

pub const Sink = struct {
    listeners: []const Listener = &.{},
    progress: ?*Progress = null,
    // An owner wakeup, never a public turn_start for an input that might be cleared.
    beforeClaim: ?struct { ctx: *anyopaque, notify: *const fn (*anyopaque) anyerror!void } = null,

    pub fn emit(self: Sink, event: Event) !void {
        if (self.progress) |state| try state.apply(event);
        for (self.listeners) |listener| try listener.notify(listener.ctx, event);
    }

    /// Raw metadata can precede or interrupt a turn. Borrow the common contiguous suffix.
    pub fn endAgent(self: Sink, gpa: std.mem.Allocator, rows: []const msg.Entry, retrying: bool) !void {
        var entries = rows;
        while (entries.len != 0 and (entries[0].hidden or entries[0].memory != .none)) entries = entries[1..];
        var filtered: std.ArrayList(msg.Entry) = .empty;
        defer filtered.deinit(gpa);
        for (entries) |item| {
            if (!item.hidden and item.memory == .none) continue;
            for (entries) |row| if (row.memory == .none and !row.hidden) try filtered.append(gpa, row);
            entries = filtered.items;
            break;
        }
        try self.emit(.{ .type = .agent_end, .messages = entries, .willRetry = retrying });
    }

    /// Resolve the tool identity before discarding the cumulative assistant snapshot.
    pub fn update(self: Sink, usage: msg.Usage, delta: Delta, blocks: []const msg.Block) !void {
        if (delta.contentIndex >= blocks.len) return error.InvalidContentIndex;
        var out = delta;
        if (out.type == .toolcall_start) {
            const block = blocks[out.contentIndex];
            if (block != .call) return error.InvalidContentIndex;
            out.id = block.call.id;
            out.toolName = block.call.name;
        }
        try self.emit(.{ .type = .message_update, .usage = usage, .assistantMessageEvent = out });
    }
};

test "wire update rejects an invalid tool slot before calling listeners" {
    const sink: Sink = .{};
    const delta: Delta = .{ .type = .toolcall_start, .contentIndex = 0 };
    try std.testing.expectError(error.InvalidContentIndex, sink.update(.{}, delta, &.{}));
    try std.testing.expectError(error.InvalidContentIndex, sink.update(.{}, delta, &.{.{ .text = "" }}));
}
