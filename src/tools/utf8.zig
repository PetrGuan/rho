//! Streaming TextDecoder replacement semantics; callers choose whether to strip a BOM.
const std = @import("std");

pub const Decoder = struct {
    pending: [4]u8 = undefined,
    have: usize = 0,
    need: usize = 0,

    pub fn push(self: *Decoder, s: []const u8, sink: anytype) !void {
        if (self.have == 0 and std.unicode.utf8ValidateSlice(s)) return sink.decoded(s);
        var i: usize = 0;
        while (i < s.len) {
            const byte = s[i];
            if (self.have == 0) {
                if (byte < 128) {
                    const start = i;
                    while (i < s.len and s[i] < 128) i += 1;
                    try sink.decoded(s[start..i]);
                    continue;
                }
                if (byte < 0xc2 or byte > 0xf4) {
                    i += 1;
                    try sink.decoded("�");
                    continue;
                }
                self.need = try std.unicode.utf8ByteSequenceLength(byte);
            } else if (byte & 0xc0 != 0x80 or (self.have == 1 and switch (self.pending[0]) {
                0xe0 => byte < 0xa0,
                0xed => byte > 0x9f,
                0xf0 => byte < 0x90,
                0xf4 => byte > 0x8f,
                else => false,
            })) {
                // Retry the offending byte as a new lead.
                self.have = 0;
                try sink.decoded("�");
                continue;
            }
            self.pending[self.have] = byte;
            self.have += 1;
            i += 1;
            if (self.have == self.need) {
                try sink.decoded(self.pending[0..self.have]);
                self.have = 0;
            }
        }
    }

    pub fn end(self: *Decoder, sink: anytype) !void {
        if (self.have != 0) try sink.decoded("�");
        self.have = 0;
    }
};
