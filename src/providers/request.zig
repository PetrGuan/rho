//! A request is borrowed only until send returns. Standalone summaries and cache
//! refreshes share the same credential, session and terminal checks as a turn.
const std = @import("std");
const os = @import("../platform.zig");
const rt = @import("../runtime.zig");
const msg = @import("../protocol/message.zig");
const chat = @import("chat.zig");
const Session = @import("../session.zig").Session;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Dispatch = struct {
    clock: rt.Clock,
    due: i64,
    latest: i64,

    pub fn check(self: Dispatch) !void {
        const now = self.clock.now();
        if (now < self.due or now > self.latest) return error.CacheDeadlineMissed;
    }
};

pub const Request = struct { body: Bytes, credential: ?Bytes, cancel: *const os.Cancel, dispatch: ?Dispatch = null };
pub const Provider = struct {
    ctx: *anyopaque,
    /// Borrow request data for the duration of this call. Null means finish the SSE stream.
    send: *const fn (*anyopaque, Request, *chat.Decoder) anyerror!?msg.Message,
    /// Verify availability without issuing a request; resolve request credentials later.
    check: ?*const fn (*anyopaque, chat.Model, *const os.Cancel) anyerror!void = null,
    credential: ?*const fn (*anyopaque, Allocator, chat.Model) anyerror!?Bytes = null,
};

pub fn send(s: *Session, arena: Allocator, decoder: *chat.Decoder, body: Bytes, dispatch: ?Dispatch) !msg.Message {
    try s.cancel.check();
    const credential = if (s.provider.credential) |get| try get(s.provider.ctx, arena, s.model) else null;
    // A backoff or slow projection can outlive the original session file identity.
    if (s.journal) |j| try j.check();
    try s.cancel.check();
    if (dispatch) |window| {
        if (credential != null or !std.mem.eql(u8, s.model.provider, "local")) return error.InvalidCacheRoute;
        try window.check();
    }
    // A successful transport return must flush the final SSE frame even if
    // cancellation races it. Callers check cancellation before using content.
    const direct = try s.provider.send(s.provider.ctx, .{ .body = body, .credential = credential, .cancel = &s.cancel, .dispatch = dispatch }, decoder);
    if (direct) |answer| {
        if (answer.role != .assistant or answer.stopReason == null or answer.stopReason == .pending or answer.stopReason == .toolUse) return error.InvalidDirectResponse;
        for (answer.content) |b| if (b == .call) return error.InvalidDirectResponse;
        return answer;
    }
    return decoder.finish();
}
