//! Nonblocking, bounded hidden input. Pi cli/auth-terminal.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;

/// The caller owns and wipes data after the consumer has finished borrowing it.
pub const Line = struct {
    data: []u8,
    len: usize = 0,
    invalid: bool = false,

    pub fn read(self: *Line, fd: c_int, comptime kind: enum { redirect, api_key }) !?[]const u8 {
        var chunk: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        // Drain one bounded line before accepting a simultaneously ready browser result.
        var budget = self.data.len + 1;
        while (budget != 0) {
            const n = c.read(fd, &chunk, @min(chunk.len, budget));
            if (n < 0) switch (c.errno(n)) {
                .INTR, .AGAIN => return null,
                else => return error.TerminalLost,
            };
            if (n == 0) return error.Aborted;
            budget -= @intCast(n);
            for (chunk[0..@intCast(n)]) |ch| {
                switch (ch) {
                    '\r', '\n' => return if (self.invalid) error.InvalidOpenAIKey else self.data[0..self.len],
                    3, 4, 26 => return error.Aborted,
                    8, 127 => self.len -|= 1,
                    0x21...0x7e => {
                        if (self.len == self.data.len) {
                            self.invalid = true;
                        } else {
                            self.data[self.len] = ch;
                            self.len += 1;
                        }
                    },
                    else => self.invalid = true,
                }
                // Don't restore echo halfway through an invalid or oversized key paste.
                if (kind == .redirect and self.invalid) return if (ch == 27) error.Aborted else error.InvalidRedirect;
            }
        }
        return null;
    }
};
