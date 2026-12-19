//! Byte budgets, not preallocations. See docs/design-spec.md §4.
const std = @import("std");

pub const max = struct {
    pub const frame = 8 * 1024 * 1024;
    pub const record = 32 * 1024 * 1024;
    pub const history = 64 * 1024 * 1024;
    pub const depth = 128;
    pub const tokens = 128 * 1024;
    pub const tasks = 4;
    pub const events = 256;
    pub const queued_bytes = frame;
    pub const image_pixels = 32 * 1024 * 1024;
    pub const blocks = 256;
    pub const diff = 256 * 1024;
    pub const edit_scan = 256 * 1024 * 1024;
    pub const turns = 64;
};

/// Check before adding: even release builds must not wrap a peer-supplied length.
pub fn check(used: usize, extra: usize, limit: usize) !void {
    if (used > limit or extra > limit - used) return error.LimitExceeded;
}

pub fn append(a: std.mem.Allocator, list: *std.ArrayList(u8), data: []const u8, limit: usize) !void {
    try check(list.items.len, data.len, limit);
    try list.appendSlice(a, data);
}

pub fn imageSize(width: usize, height: usize) !void {
    if (width == 0 or height == 0 or width > max.image_pixels / height) return error.InvalidImageSize;
}

test "limits include the boundary and never wrap" {
    inline for (.{ max.frame, max.record, max.history, max.depth, max.tokens, max.tasks, max.events, max.queued_bytes, max.blocks, max.diff, max.edit_scan, max.turns }) |limit| {
        try check(0, limit - 1, limit);
        try check(limit - 1, 1, limit);
        try std.testing.expectError(error.LimitExceeded, check(limit, 1, limit));
        try std.testing.expectError(error.LimitExceeded, check(2, std.math.maxInt(usize), limit));
    }
    try imageSize(max.image_pixels - 1, 1);
    try imageSize(max.image_pixels, 1);
    try std.testing.expectError(error.InvalidImageSize, imageSize(max.image_pixels + 1, 1));
    try std.testing.expectError(error.InvalidImageSize, imageSize(std.math.maxInt(usize), 2));
}
