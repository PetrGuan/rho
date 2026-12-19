//! Explicit @file input is separate from the model's bounded read tool.
// Pi cli/file-processor.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("protocol/message.zig");
const limits = @import("limits.zig");
const File = @import("tools/read.zig").File;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Files = struct { text: Bytes, images: []const msg.Block };

fn imageType(s: Bytes) ?Bytes {
    if (std.mem.startsWith(u8, s, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, s, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, s, "GIF87a") or std.mem.startsWith(u8, s, "GIF89a")) return "image/gif";
    if (s.len >= 12 and std.mem.eql(u8, s[0..4], "RIFF") and std.mem.eql(u8, s[8..12], "WEBP")) return "image/webp";
    if (s.len >= 26 and std.mem.startsWith(u8, s, "BM")) {
        const dib = std.mem.readInt(u32, s[14..18], .little);
        if (dib == 12 or (dib >= 40 and dib <= 124)) return "image/bmp";
    }
    return null;
}

const Ref = *anyopaque;
fn symbol(lib: *std.DynLib, comptime T: type, name: [:0]const u8) !T {
    return lib.lookup(T, name) orelse error.ImageLibraryUnavailable;
}

pub fn fromEncoded(a: Allocator, data: Bytes, mime: Bytes) !msg.Image {
    try limits.check(0, data.len, limits.max.frame);
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(data));
    try decoder.decode(bytes, data);
    const actual = imageType(bytes) orelse return error.InvalidImage;
    if (std.mem.eql(u8, actual, "image/bmp") or !std.mem.eql(u8, actual, mime)) return error.InvalidImage;
    return attach(a, bytes, actual, data);
}

/// Query ImageIO lazily. The normal text path never loads the image frameworks.
fn attach(a: Allocator, bytes: Bytes, mime: Bytes, encoded: ?Bytes) !msg.Image {
    var cf = try std.DynLib.openZ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation");
    defer cf.close();
    var io = try std.DynLib.openZ("/System/Library/Frameworks/ImageIO.framework/ImageIO");
    defer io.close();
    const release = try symbol(&cf, *const fn (Ref) callconv(.c) void, "CFRelease");
    const dataCreate = try symbol(&cf, *const fn (?Ref, [*]const u8, isize) callconv(.c) ?Ref, "CFDataCreate");
    const sourceCreate = try symbol(&io, *const fn (Ref, ?Ref) callconv(.c) ?Ref, "CGImageSourceCreateWithData");
    const copyProperties = try symbol(&io, *const fn (Ref, usize, ?Ref) callconv(.c) ?Ref, "CGImageSourceCopyPropertiesAtIndex");
    const get = try symbol(&cf, *const fn (Ref, Ref) callconv(.c) ?Ref, "CFDictionaryGetValue");
    const number = try symbol(&cf, *const fn (Ref, isize, *i64) callconv(.c) u8, "CFNumberGetValue");
    const data = dataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer release(data);
    const source = sourceCreate(data, null) orelse return error.InvalidImage;
    defer release(source);
    const props = copyProperties(source, 0, null) orelse return error.InvalidImage;
    defer release(props);
    var dimensions: [2]usize = undefined;
    for (&dimensions, [_][:0]const u8{ "kCGImagePropertyPixelWidth", "kCGImagePropertyPixelHeight" }) |*dim, key| {
        const k = try symbol(&io, *const Ref, key);
        const n = get(props, k.*) orelse return error.InvalidImage;
        var value: i64 = 0;
        if (number(n, 4, &value) == 0 or value <= 0) return error.InvalidImage;
        dim.* = @intCast(value);
    }
    try limits.imageSize(dimensions[0], dimensions[1]);
    if (encoded) |image| return .{ .mimeType = mime, .data = image };
    if (!std.mem.eql(u8, mime, "image/bmp")) return encode(a, bytes, mime);
    // Convert BMP, but do not resize until the final model has been selected.
    const newString = try symbol(&cf, *const fn (?Ref, [*:0]const u8, u32) callconv(.c) ?Ref, "CFStringCreateWithCString");
    const newData = try symbol(&cf, *const fn (?Ref, isize) callconv(.c) ?Ref, "CFDataCreateMutable");
    const length = try symbol(&cf, *const fn (Ref) callconv(.c) isize, "CFDataGetLength");
    const ptr = try symbol(&cf, *const fn (Ref) callconv(.c) [*]const u8, "CFDataGetBytePtr");
    const destination = try symbol(&io, *const fn (Ref, Ref, usize, ?Ref) callconv(.c) ?Ref, "CGImageDestinationCreateWithData");
    const addImage = try symbol(&io, *const fn (Ref, Ref, usize, ?Ref) callconv(.c) void, "CGImageDestinationAddImageFromSource");
    const finalize = try symbol(&io, *const fn (Ref) callconv(.c) bool, "CGImageDestinationFinalize");
    const png = newString(null, "public.png", 0x08000100) orelse return error.OutOfMemory;
    defer release(png);
    const out = newData(null, 0) orelse return error.OutOfMemory;
    defer release(out);
    const dest = destination(out, png, 1, null) orelse return error.InvalidImage;
    defer release(dest);
    addImage(dest, source, 0, null);
    if (!finalize(dest)) return error.InvalidImage;
    const n = length(out);
    if (n <= 0 or n > limits.max.frame) return error.InvalidImageSize;
    return encode(a, ptr(out)[0..@intCast(n)], "image/png");
}

fn encode(a: Allocator, bytes: Bytes, mime: Bytes) !msg.Image {
    const encoder = std.base64.standard.Encoder;
    const buf = try a.alloc(u8, encoder.calcSize(bytes.len));
    return .{ .mimeType = mime, .data = encoder.encode(buf, bytes) };
}

pub fn collect(a: Allocator, cwd: Bytes, files: []const Bytes) !Files {
    var text: std.ArrayList(u8) = .empty;
    var images: std.ArrayList(msg.Block) = .empty;
    var used: usize = 0;
    var input_bytes: usize = 0;
    try limits.check(0, files.len, limits.max.blocks);
    for (files) |name| {
        const path = if (std.mem.cutPrefix(u8, name, "~/")) |rel|
            try std.fs.path.resolveAlloc(a, &.{ std.mem.span(std.c.getenv("HOME") orelse return error.NoHome), rel })
        else
            try std.fs.path.resolveAlloc(a, &.{ cwd, name });
        var file = try File.explicit(path);
        defer file.close();
        const bytes = try file.all(a, limits.max.frame - input_bytes);
        input_bytes += bytes.len;
        if (bytes.len == 0) continue;
        const head = try std.fmt.allocPrint(a, "<file name=\"{s}\">", .{path});
        try limits.append(a, &text, head, limits.max.frame);
        if (imageType(bytes)) |mime| {
            if (attach(a, bytes, mime, null)) |image| {
                try limits.check(images.items.len, 1, limits.max.blocks - 1);
                try limits.check(used, image.data.len, limits.max.frame);
                used += image.data.len;
                try images.append(a, .{ .image = image });
                if (!std.mem.eql(u8, image.mimeType, mime)) try text.appendSlice(a, "[Image converted from image/bmp to image/png.]");
            } else |err| {
                if (err == error.OutOfMemory) return err;
                try text.appendSlice(a, "[Image omitted: could not be converted to a supported inline image format.]");
            }
        } else {
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
            try text.append(a, '\n');
            try limits.append(a, &text, std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes, limits.max.frame);
            try text.append(a, '\n');
        }
        try limits.append(a, &text, "</file>\n", limits.max.frame);
        try limits.check(used, text.items.len, limits.max.frame);
    }
    return .{ .text = text.items, .images = images.items };
}
