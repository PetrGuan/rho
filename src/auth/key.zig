//! Request grants never enter the history, events or model request JSON.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

// Resizing or moving a region behind the allocator would bypass wiping the old bytes.
const backing = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;
pub const private: Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .free = free, .resize = Allocator.noResize, .remap = Allocator.noRemap } };
fn alloc(_: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    return backing.rawAlloc(n, alignment, ra);
}
fn free(_: *anyopaque, region: []u8, alignment: std.mem.Alignment, ra: usize) void {
    std.crypto.secureZero(u8, region);
    backing.rawFree(region, alignment, ra);
}

pub const Key = struct {
    bytes: []u8,
    pub fn deinit(self: Key) void {
        private.free(self.bytes);
    }
    pub fn jsonStringify(_: Key, _: *std.json.Stringify) !void {
        @compileError("API keys are not output values");
    }
};

pub const Origin = enum { runtime, stored, environment };
pub const Grant = union(Origin) {
    runtime: Bytes,
    stored: Key,
    environment: Bytes,

    pub fn value(self: Grant) Bytes {
        return switch (self) {
            .stored => |key| key.bytes,
            .runtime, .environment => |bytes| bytes,
        };
    }
    pub fn deinit(self: Grant) void {
        if (self == .stored) self.stored.deinit();
    }
    pub fn jsonStringify(_: Grant, _: *std.json.Stringify) !void {
        @compileError("Request credentials are not output values");
    }
};

pub const max_key = 4096;
pub fn validateOpenAI(key: Bytes) !void {
    if (key.len == 0) return error.MissingOpenAIKey;
    if (key.len > max_key) return error.InvalidOpenAIKey;
    for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "-._~+/=", byte) == null) return error.InvalidOpenAIKey;
}
