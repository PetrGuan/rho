//! Explicit @file input is separate from the model's bounded read tool.
// Pi cli/file-processor.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("protocol/message.zig");
const limits = @import("limits.zig");
const File = @import("tools/read.zig").File;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Files = struct { text: Bytes, images: []const msg.Block };

pub fn imageType(s: Bytes) ?Bytes {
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
    return fromBlock(a, data, mime, false);
}

pub fn fromBlock(a: Allocator, data: Bytes, mime: Bytes, tool: bool) !msg.Image {
    try limits.check(0, data.len, limits.max.frame);
    // A tool's original block is opaque history. Only the request copy is decoded.
    if (tool) return .{ .mimeType = mime, .data = data };
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(data));
    try decoder.decode(bytes, data);
    const actual = imageType(bytes) orelse return error.InvalidImage;
    if (!std.mem.eql(u8, actual, mime)) return error.InvalidImage;
    return attach(a, bytes, actual, data, null);
}

pub fn original(a: Allocator, bytes: Bytes, mime: Bytes) !msg.Image {
    const image = try encode(a, bytes, mime);
    try limits.check(0, image.data.len, limits.max.frame);
    return attach(a, bytes, mime, image.data, null);
}

const Projection = struct {
    profile: ?msg.ImageLimits,
    validate_only: bool = false,
    hint: ?Bytes = null,
};

pub fn checkedEncoded(a: Allocator, data: Bytes, mime: Bytes) !msg.Image {
    var projection = Projection{ .profile = null, .validate_only = true };
    const image = try prepare(a, .{ .data = data, .mimeType = mime }, &projection);
    if (!std.mem.eql(u8, image.mimeType, mime)) return error.InvalidImage;
    return image;
}

/// Work on the final request, never on the queued message, journal or tool event.
fn prepare(a: Allocator, item: msg.Image, projection: *Projection) !msg.Image {
    try limits.check(0, item.data.len, limits.max.frame);
    const decoder = std.base64.standard.Decoder;
    const raw = try a.alloc(u8, try decoder.calcSizeForSlice(item.data));
    try decoder.decode(raw, item.data);
    const mime = imageType(raw) orelse return error.InvalidImage;
    return attach(a, raw, mime, item.data, projection);
}

const ResizeJob = struct {
    input: msg.Image,
    projection: Projection,
    pool: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    outcome: union(enum) { pending, failed, result: msg.Image } = .pending,

    const Event = union(enum) { unrelated, failed, exited, result: msg.Image };

    // Only the worker writes before join. Exit is observed by the owner after join.
    fn receive(self: *ResizeJob, event: Event) void {
        if (self.outcome != .pending) return;
        switch (event) {
            .unrelated => {},
            .failed, .exited => self.outcome = .failed,
            .result => |image| self.outcome = .{ .result = image },
        }
    }
    fn work(self: *ResizeJob) void {
        const image = prepare(self.pool.allocator(), self.input, &self.projection) catch return self.receive(.failed);
        self.receive(.{ .result = image });
    }
    fn launch(self: *ResizeJob) !void {
        const thread = try std.Thread.spawn(.{}, work, .{self});
        thread.join();
    }
};

fn isolated(a: Allocator, item: msg.Image, projection: *Projection, comptime launch: anytype) !?msg.Image {
    var job = ResizeJob{ .input = item, .projection = .{ .profile = projection.profile } };
    defer job.pool.deinit();
    job.input.data = job.pool.allocator().dupe(u8, item.data) catch return null;
    launch(&job) catch return null;
    job.receive(.exited);
    if (job.outcome != .result) return null;
    var result = job.outcome.result;
    result.data = if (result.data.ptr == job.input.data.ptr) item.data else try a.dupe(u8, result.data);
    if (job.projection.hint) |hint| projection.hint = try a.dupe(u8, hint);
    return result;
}

fn resize(a: Allocator, item: msg.Image, projection: *Projection, comptime launch: anytype) !msg.Image {
    try limits.check(0, item.data.len, limits.max.frame);
    if (projection.profile != null) {
        if (try isolated(a, item, projection, launch)) |result| return result;
    }
    return prepare(a, item, projection);
}

pub fn project(a: Allocator, content: []const msg.Block, profile: ?msg.ImageLimits, budget: *usize) ![]const msg.Block {
    var out: std.ArrayList(msg.Block) = .empty;
    var start: usize = 0;
    for (content, 0..) |block, i| {
        if (block != .image) continue;
        const item = block.image;
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        var projection = Projection{ .profile = profile };
        const prepared: ?msg.Image = if (budget.* == 0) null else resize(scratch.allocator(), item, &projection, ResizeJob.launch) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (prepared == null or prepared.?.data.len > budget.*) {
            try out.appendSlice(a, content[start..i]);
            try out.append(a, .{ .text = "[Image omitted: unavailable or exceeds request limit.]" });
            start = i + 1;
            continue;
        }
        var image = prepared.?;
        budget.* -= image.data.len;
        if (projection.hint == null and std.mem.eql(u8, image.mimeType, item.mimeType) and image.data.ptr == item.data.ptr) continue;
        if (image.data.ptr != item.data.ptr) image.data = try a.dupe(u8, image.data);
        try out.appendSlice(a, content[start..i]);
        try out.append(a, .{ .image = image });
        if (projection.hint) |hint| try out.append(a, .{ .text = try a.dupe(u8, hint) });
        start = i + 1;
    }
    if (start == 0) return content;
    try out.appendSlice(a, content[start..]);
    return out.items;
}

fn displayDimensions(stored: [2]usize, orientation: i64) [2]usize {
    return if (orientation >= 5 and orientation <= 8) .{ stored[1], stored[0] } else stored;
}

/// Query ImageIO lazily. The normal text path never loads the image frameworks.
fn attach(a: Allocator, bytes: Bytes, mime: Bytes, encoded: ?Bytes, projection: ?*Projection) !msg.Image {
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
    const bmp = std.mem.eql(u8, mime, "image/bmp");
    if (projection == null and encoded != null) return .{ .mimeType = mime, .data = encoded.? };
    const status = try symbol(&io, *const fn (Ref, usize) callconv(.c) c_int, "CGImageSourceGetStatusAtIndex");
    const dictionary = try symbol(&cf, *const fn (?Ref, [*]const Ref, [*]const Ref, isize, ?Ref, ?Ref) callconv(.c) ?Ref, "CFDictionaryCreate");
    const yes = (try symbol(&cf, *const Ref, "kCFBooleanTrue")).*;
    const profile = if (projection) |p| p.profile else null;
    var side = @max(dimensions[0], dimensions[1]);
    var orientation: i64 = 1;
    if (profile) |p| {
        if (p.maxWidth == 0 or p.maxHeight == 0) return error.InvalidImageSize;
        if (get(props, (try symbol(&io, *const Ref, "kCGImagePropertyOrientation")).*)) |n| _ = number(n, 4, &orientation);
        dimensions = displayDimensions(dimensions, orientation);
        side = @max(1, @min(side, side * p.maxWidth / dimensions[0], side * p.maxHeight / dimensions[1]));
    }
    // Consumers may ignore EXIF. Apply even a mirror-only transform to the request copy.
    const transform = orientation >= 2 and orientation <= 8;
    if ((projection != null and projection.?.validate_only) or (!bmp and !transform and (profile == null or (side == @max(dimensions[0], dimensions[1]) and encoded.?.len <= profile.?.maxBytes)))) {
        if (encoded == null) return encode(a, bytes, mime);
        // Metadata alone may survive a truncated image. Force the first frame to decode.
        const decode = try symbol(&io, *const fn (Ref, usize, Ref) callconv(.c) ?Ref, "CGImageSourceCreateImageAtIndex");
        const key = (try symbol(&io, *const Ref, "kCGImageSourceShouldCacheImmediately")).*;
        const options = dictionary(null, &[_]Ref{key}, &[_]Ref{yes}, 1, null, null) orelse return error.OutOfMemory;
        defer release(options);
        const frame = decode(source, 0, options) orelse return error.InvalidImage;
        defer release(frame);
        if (status(source, 0) != 0) return error.InvalidImage;
        return .{ .mimeType = mime, .data = encoded.? };
    }
    var graphics = try std.DynLib.openZ("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics");
    defer graphics.close();
    const newString = try symbol(&cf, *const fn (?Ref, [*:0]const u8, u32) callconv(.c) ?Ref, "CFStringCreateWithCString");
    const newData = try symbol(&cf, *const fn (?Ref, isize) callconv(.c) ?Ref, "CFDataCreateMutable");
    const length = try symbol(&cf, *const fn (Ref) callconv(.c) isize, "CFDataGetLength");
    const ptr = try symbol(&cf, *const fn (Ref) callconv(.c) [*]const u8, "CFDataGetBytePtr");
    const destination = try symbol(&io, *const fn (Ref, Ref, usize, ?Ref) callconv(.c) ?Ref, "CGImageDestinationCreateWithData");
    const addImage = try symbol(&io, *const fn (Ref, Ref, ?Ref) callconv(.c) void, "CGImageDestinationAddImage");
    const thumbnail = try symbol(&io, *const fn (Ref, usize, Ref) callconv(.c) ?Ref, "CGImageSourceCreateThumbnailAtIndex");
    const width = try symbol(&graphics, *const fn (Ref) callconv(.c) usize, "CGImageGetWidth");
    const height = try symbol(&graphics, *const fn (Ref) callconv(.c) usize, "CGImageGetHeight");
    const integer = try symbol(&cf, *const fn (?Ref, isize, *const usize) callconv(.c) ?Ref, "CFNumberCreate");
    const keys = [_]Ref{
        (try symbol(&io, *const Ref, "kCGImageSourceCreateThumbnailFromImageAlways")).*,
        (try symbol(&io, *const Ref, "kCGImageSourceCreateThumbnailWithTransform")).*,
        (try symbol(&io, *const Ref, "kCGImageSourceThumbnailMaxPixelSize")).*,
    };
    const finalize = try symbol(&io, *const fn (Ref) callconv(.c) bool, "CGImageDestinationFinalize");
    const png = newString(null, "public.png", 0x08000100) orelse return error.OutOfMemory;
    defer release(png);
    for (0..16) |_| {
        const max = integer(null, 4, &side) orelse return error.OutOfMemory;
        defer release(max);
        const values = [_]Ref{ yes, yes, max };
        const options = dictionary(null, &keys, &values, keys.len, null, null) orelse return error.OutOfMemory;
        defer release(options);
        const picture = thumbnail(source, 0, options) orelse return error.InvalidImage;
        defer release(picture);
        if (status(source, 0) != 0) return error.InvalidImage;
        const w = width(picture);
        const h = height(picture);
        try limits.imageSize(w, h);
        const out = newData(null, 0) orelse return error.OutOfMemory;
        defer release(out);
        const dest = destination(out, png, 1, null) orelse return error.InvalidImage;
        defer release(dest);
        addImage(dest, picture, null);
        if (!finalize(dest)) return error.InvalidImage;
        const n = length(out);
        if (n <= 0) return error.InvalidImageSize;
        const size = std.base64.standard.Encoder.calcSize(@intCast(n));
        if (profile) |p| if (size > p.maxBytes or w > p.maxWidth or h > p.maxHeight) {
            if (side == 1) break;
            side = @max(1, side / 2);
            continue;
        };
        if (size > limits.max.frame) return error.InvalidImageSize;
        if (projection) |p| {
            const hint: Bytes = if (bmp) "[Image converted from image/bmp to image/png.]" else "";
            if (dimensions[0] != w or dimensions[1] != h) {
                p.hint = try a.print("{s}{s}[Image: original {d}x{d}, displayed at {d}x{d}. Multiply coordinates by {d:.2} to map to original image.]", .{ hint, if (bmp) @as(Bytes, "\n") else "", dimensions[0], dimensions[1], w, h, @as(f64, @floatFromInt(dimensions[0])) / @as(f64, @floatFromInt(w)) });
            } else if (bmp) p.hint = hint;
        }
        return encode(a, ptr(out)[0..@intCast(n)], "image/png");
    }
    return error.InvalidImageSize;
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
            if (attach(a, bytes, mime, null, null)) |image| {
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

test "only EXIF transpose and quarter turns swap the axes used for the resize budget" {
    for (1..9) |orientation| {
        const dimensions = displayDimensions(.{ 4000, 1500 }, @intCast(orientation));
        try std.testing.expectEqual(if (orientation >= 5) [2]usize{ 1500, 4000 } else [2]usize{ 4000, 1500 }, dimensions);
    }
}

test "resize settlement ignores unrelated events, joins before fallback and keeps original bytes" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const pic = msg.Image{ .mimeType = "image/png", .data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMQMgkDAAD4AJ3MaiF4AAAAAElFTkSuQmCC" };
    const Fake = struct {
        fn earlyExit(job: *ResizeJob) !void {
            @constCast(job.input.data)[0] = '!';
            job.receive(.unrelated);
            job.receive(.exited);
            job.receive(.{ .result = job.input });
        }
        fn unavailable(_: *ResizeJob) !void {
            return error.WorkerUnavailable;
        }
    };
    var job = ResizeJob{ .input = pic, .projection = .{ .profile = .{} } };
    defer job.pool.deinit();
    job.receive(.unrelated);
    try t.expect(job.outcome == .pending);
    job.receive(.{ .result = pic });
    job.receive(.failed);
    job.receive(.exited);
    try t.expect(job.outcome == .result);
    inline for (.{ Fake.earlyExit, Fake.unavailable }) |launch| {
        var p = Projection{ .profile = .{} };
        const image = try resize(pool.allocator(), pic, &p, launch);
        try t.expect(image.data.ptr == pic.data.ptr and image.data[0] == 'i' and p.hint == null);
    }
}

test "mixed tool images convert at delivery without changing the original blocks" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bmp: [62]u8 = @splat(0);
    bmp[0] = 'B';
    bmp[1] = 'M';
    bmp[2] = bmp.len;
    bmp[10] = 54;
    bmp[14] = 40;
    bmp[18] = 2;
    bmp[22] = 1;
    bmp[26] = 1;
    bmp[28] = 24;
    bmp[34] = 8;
    const img = try original(a, &bmp, "image/bmp");
    const blocks = [_]msg.Block{ .{ .text = "before" }, .{ .image = img }, .{ .text = "after" } };
    var budget: usize = limits.max.record;
    const unchanged = try project(a, &blocks, null, &budget);
    try t.expectEqualStrings("image/png", unchanged[1].image.mimeType);
    try t.expectEqualStrings("[Image converted from image/bmp to image/png.]", unchanged[2].text);
    const resized = try project(a, &blocks, .{ .maxWidth = 1 }, &budget);
    try t.expectEqualStrings("before", resized[0].text);
    try t.expect(std.mem.find(u8, resized[2].text, "original 2x1, displayed at 1x1") != null);
    try t.expectEqualStrings("after", resized[3].text);
    try t.expectEqualStrings("image/bmp", blocks[1].image.mimeType);
    const bad = [_]msg.Block{.{ .image = try fromBlock(a, "YWJj", "image/png", true) }};
    try t.expect((try project(a, &bad, .{}, &budget))[0] == .text);
    const truncated = [_]msg.Block{.{ .image = .{ .data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1Pe", .mimeType = "image/png" } }};
    try t.expect((try project(a, &truncated, null, &budget))[0] == .text);
    const mislabeled = try fromBlock(a, unchanged[1].image.data, "image/jpeg", true);
    budget = mislabeled.data.len;
    const pair = [_]msg.Block{ .{ .image = mislabeled }, .{ .image = mislabeled } };
    const limited = try project(a, &pair, null, &budget);
    try t.expectEqualStrings("image/png", limited[0].image.mimeType);
    try t.expect(limited[1] == .text and budget == 0);
    try t.expectEqualStrings("image/jpeg", pair[0].image.mimeType);
}
