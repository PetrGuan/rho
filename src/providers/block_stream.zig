//! Stream buffers never appear on a partial message. Each tool owns its own JSON bytes.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const wire = @import("../protocol/wire.zig");
const Bytes = []const u8;

/// SSE framing is shared; only the protocol state can recognize a terminal event.
pub fn Stream(comptime State: type) type {
    return struct {
        const Self = @This();
        state: State,
        framer: wire.Framer,
        bytes: usize = 0,
        events: usize = 0,
        closed: bool = false,
        done: bool = false,

        pub fn init(a: std.mem.Allocator, options: State.Options) Self {
            return .{ .state = State.init(a, options), .framer = .{ .allocator = std.heap.c_allocator, .kind = .sse } };
        }
        pub fn deinit(self: *Self) void {
            self.framer.deinit();
        }
        pub fn feed(self: *Self, bytes: Bytes) !void {
            if (self.closed) return error.StreamClosed;
            if (self.done) return;
            errdefer self.closed = true;
            const n = @min(bytes.len, limits.max.record - self.bytes);
            self.bytes += n;
            self.framer.feed(bytes[0..n], self) catch |err| {
                if (self.done) return;
                return err;
            };
            if (n != bytes.len) return error.LimitExceeded;
        }
        pub fn onFrame(self: *Self, event: Bytes, data: Bytes) !void {
            if (std.mem.eql(u8, event, "error")) return error.ProviderError;
            if (data.len == 0) return;
            try limits.check(self.events, 1, limits.max.tokens);
            self.events += 1;
            if (std.mem.eql(u8, data, "[DONE]")) {
                try self.state.endMarker();
                self.done = true;
            } else {
                var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer scratch.deinit();
                self.done = try self.state.event(scratch.allocator(), event, data);
            }
            if (self.done) return error.TerminalReceived;
        }
        pub fn finish(self: *Self) !msg.Message {
            if (self.closed) return error.StreamClosed;
            self.closed = true;
            // A disconnected peer can leave a syntactically valid but unterminated data line.
            if (!self.done and (self.framer.has_data or self.framer.line.items.len != 0 or self.framer.name.items.len != 0)) return error.IncompleteSseFrame;
            return self.state.finish();
        }
    };
}

pub const Builder = struct {
    arena: std.mem.Allocator,
    blocks: std.ArrayList(msg.Block) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    bytes: usize = 0,

    pub const Slot = struct {
        key: u64,
        index: usize,
        closed: bool = false,
        data: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,
        redacted: std.ArrayList(u8) = .empty,
    };

    pub fn find(self: *Builder, key: u64) ?*Slot {
        for (self.slots.items) |*slot| if (slot.key == key) return slot;
        return null;
    }
    pub fn add(self: *Builder, key: u64, block: msg.Block) !*Slot {
        if (self.find(key) != null) return error.DuplicateBlock;
        try limits.check(self.blocks.items.len, 1, limits.max.blocks);
        try self.slots.ensureUnusedCapacity(self.arena, 1);
        const index = self.blocks.items.len;
        try self.blocks.append(self.arena, block);
        self.slots.appendAssumeCapacity(.{ .key = key, .index = index });
        return &self.slots.items[index];
    }
    pub fn tool(self: *Builder, key: u64, id: Bytes, name: Bytes) !*Slot {
        if (id.len == 0 or id.len > 1024 or name.len == 0 or name.len > 1024) return error.InvalidToolCall;
        for (self.blocks.items) |b| if (b == .call and std.mem.eql(u8, b.call.id, id)) return error.DuplicateToolId;
        return self.add(key, .{ .call = .{
            .id = try self.arena.dupe(u8, id),
            .name = try self.arena.dupe(u8, name),
            .arguments = .{ .bytes = "{}" },
        } });
    }
    pub fn append(self: *Builder, slot: *Slot, kind: enum { text, thinking, signature, redacted, arguments }, bytes: Bytes) !void {
        if (slot.closed) return error.BlockClosed;
        try limits.check(self.bytes, bytes.len, limits.max.record);
        self.bytes += bytes.len;
        const b = &self.blocks.items[slot.index];
        switch (kind) {
            .text => {
                if (b.* != .text) return error.BlockKindMismatch;
                try limits.append(self.arena, &slot.data, bytes, limits.max.frame);
                b.text = slot.data.items;
            },
            .thinking, .signature, .redacted => {
                if (b.* != .thinking) return error.BlockKindMismatch;
                if (kind == .redacted) {
                    if (bytes.len == 0) return;
                    try limits.append(self.arena, &slot.redacted, bytes, limits.max.frame);
                    b.thinking = .{ .thinking = "[Reasoning redacted]", .redacted = true };
                } else if (b.thinking.redacted != true) {
                    if (kind == .signature) {
                        try limits.append(self.arena, &slot.signature, bytes, limits.max.frame);
                        b.thinking.thinkingSignature = slot.signature.items;
                    } else {
                        try limits.append(self.arena, &slot.data, bytes, limits.max.frame);
                        b.thinking.thinking = slot.data.items;
                    }
                }
            },
            .arguments => {
                if (b.* != .call) return error.BlockKindMismatch;
                try limits.append(self.arena, &slot.data, bytes, limits.max.frame);
            },
        }
    }
    pub fn close(self: *Builder, slot: *Slot) !void {
        if (slot.closed) return error.BlockClosed;
        const block = &self.blocks.items[slot.index];
        if (slot.redacted.items.len != 0) {
            const encoder = std.base64.standard.Encoder;
            try limits.check(0, encoder.calcSize(slot.redacted.items.len), limits.max.frame);
            const buf = try self.arena.alloc(u8, encoder.calcSize(slot.redacted.items.len));
            block.thinking.thinkingSignature = encoder.encode(buf, slot.redacted.items);
        }
        slot.closed = true;
    }
    pub fn finish(self: *Builder, reason: msg.Stop, require_tool_end: bool) !void {
        var calls: usize = 0;
        for (self.slots.items) |*slot| {
            const block = &self.blocks.items[slot.index];
            if (block.* == .call) {
                calls += 1;
                if (reason != .toolUse) {
                    if (reason == .stop) return error.InvalidFinishReason;
                    block.call.argumentsError = "output truncated";
                    continue;
                }
                if (!slot.closed and require_tool_end) return error.UnfinishedToolCall;
                // A block can close before the provider reports max_tokens.
                var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer scratch.deinit();
                if (try wire.parse(scratch.allocator(), slot.data.items) != .object) return error.InvalidToolArguments;
                block.call.arguments.bytes = slot.data.items;
            }
            if (!slot.closed) try self.close(slot);
        }
        if (reason == .toolUse and calls == 0) return error.MissingToolCall;
    }
};
