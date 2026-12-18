const std = @import("std");

pub fn main(init: std.process.Init.Minimal) u8 {
    return @import("main.zig").start(init, true);
}
