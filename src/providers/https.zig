//! A single host-owned exchange. Authentication and cancellation never enter a JSON body.
const std = @import("std");
const Cancel = @import("../platform.zig").Cancel;
const Bytes = []const u8;

pub const Request = struct {
    url: Bytes,
    method: enum { GET, POST, PUT, PATCH, DELETE },
    body: Bytes = "",
    content_type: ?Bytes = null,
};
pub const Reader = struct {
    ctx: *anyopaque,
    next: *const fn (*anyopaque, *const Cancel) anyerror!?Bytes,
    close: *const fn (*anyopaque) void,
};
pub const Transport = struct {
    ctx: *anyopaque,
    /// Bind credentials to the validated destination. Release partial resources on failure.
    open: *const fn (*anyopaque, Request, *const Cancel) anyerror!Reader,
};

pub fn base(url: Bytes) !Bytes {
    if (url.len > 8192 or std.mem.findAny(u8, url, "{}") != null) return error.InvalidAccountEndpoint;
    return @import("account_catalog.zig").baseUrl(url);
}
