//! Pi theme/{theme-schema,theme-tokens,theme}.ts (MIT, Earendil Inc.).
//! Validate the entire document, but retain only the token currently rendered by Rho.
const std = @import("std");
const colors = @import("../platform/colors.zig");
const wire = @import("../protocol/wire.zig");
const Bytes = []const u8;
const Value = std.json.Value;

pub const File = struct { name: Bytes, accent: colors.Accent };
const required = [_]Bytes{
    "accent",        "border",          "borderAccent",    "borderMuted",     "success",           "error",              "warning",       "muted",         "dim",               "text",           "thinkingText",
    "selectedBg",    "userMessageBg",   "userMessageText", "customMessageBg", "customMessageText", "customMessageLabel", "toolPendingBg", "toolSuccessBg", "toolErrorBg",       "toolTitle",      "toolOutput",
    "toolDiffAdded", "toolDiffRemoved", "toolDiffContext", "mdHeading",       "mdLink",            "mdLinkUrl",          "mdCode",        "mdCodeBlock",   "mdCodeBlockBorder", "mdQuote",        "mdQuoteBorder",
    "mdHr",          "mdListBullet",    "syntaxComment",   "syntaxKeyword",   "syntaxFunction",    "syntaxVariable",     "syntaxString",  "syntaxNumber",  "syntaxType",        "syntaxOperator", "syntaxPunctuation",
    "thinkingOff",   "thinkingMinimal", "thinkingLow",     "thinkingMedium",  "thinkingHigh",      "thinkingXhigh",      "bashMode",
};
const optional = [_]Bytes{ "scrollbarTrack", "scrollbarThumb", "searchMatchBg", "searchMatchText", "thinkingMax" };

fn contains(keys: []const Bytes, key: Bytes) bool {
    for (keys) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

// The JSON scanner has checked the grammar. Keep the decimal point exact: a
// rounded float could make a fractional index indistinguishable from an integer.
fn paletteIndex(raw: Bytes) !u8 {
    const end = std.mem.findAny(u8, raw, "eE") orelse raw.len;
    const mantissa = raw[0..end];
    const fraction = if (std.mem.findScalar(u8, mantissa, '.')) |dot| end - dot - 1 else 0;
    var value: u16 = 0;
    var zeros: usize = 0;
    for (mantissa) |b| {
        if (b == '.' or b == '-') continue;
        if (b == '0') {
            if (value != 0) zeros += 1;
            continue;
        }
        if (zeros > 1) return error.InvalidThemeColor;
        value = value * (if (zeros == 0) @as(u16, 10) else 100) + (b - '0');
        if (value > 255) return error.InvalidThemeColor;
        zeros = 0;
    }
    if (value == 0) return 0;
    if (raw[0] == '-') return error.InvalidThemeColor;
    const exponent: i32 = if (end == raw.len) 0 else std.fmt.parseInt(i32, raw[end + 1 ..], 10) catch return error.InvalidThemeColor;
    const scale = @as(i64, exponent) + @as(i64, @intCast(zeros)) - @as(i64, @intCast(fraction));
    const factor: u16 = switch (scale) {
        0 => 1,
        1 => 10,
        2 => 100,
        else => return error.InvalidThemeColor,
    };
    return std.math.cast(u8, value * factor) orelse error.InvalidThemeColor;
}

fn resolve(start: Value, vars: Value) !colors.Accent {
    var value = start;
    for (0..vars.object.count() + 1) |_| {
        if (value == .number_string) return .{ .indexed = try paletteIndex(value.number_string) };
        if (value != .string) return error.InvalidThemeColor;
        const s = value.string;
        if (s.len == 0) return .foreground;
        if (s[0] == '#' or std.ascii.startsWithIgnoreCase(s, "okhsl(") or std.ascii.startsWithIgnoreCase(s, "oklch(")) {
            return .{ .rgb = try @import("theme_color.zig").parse(s) };
        }
        value = vars.object.get(s) orelse return error.UnknownThemeVariable;
    }
    return error.CyclicThemeVariable;
}

pub fn parse(a: std.mem.Allocator, raw: Bytes) !File {
    try wire.validate(a, raw, 64 * 1024);
    const doc = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false });
    if (doc != .object) return error.InvalidTheme;
    for (doc.object.keys()) |key| if (!contains(&.{ "$schema", "name", "appearance", "colors", "vars", "export" }, key)) return error.UnknownThemeField;
    if (wire.field(doc, "$schema")) |schema| if (schema != .string) return error.InvalidTheme;
    if (wire.field(doc, "appearance")) |scheme| {
        if (scheme != .string or !contains(&.{ "light", "dark" }, scheme.string)) return error.InvalidTheme;
    }
    const name = try wire.str(doc, "name") orelse return error.InvalidTheme;
    if (name.len == 0 or name.len > 256 or name[0] == '-' or contains(&.{ "system", "light", "dark" }, name)) return error.InvalidThemeName;
    var it = (try std.unicode.Utf8View.init(name)).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, '/', '\\', '"', 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => return error.InvalidThemeName,
        else => if (@import("../cli.zig").whitespace(cp)) return error.InvalidThemeName,
    };
    const vars = wire.field(doc, "vars") orelse Value{ .object = .empty };
    if (vars != .object or vars.object.count() > 128) return error.InvalidTheme;
    for (vars.object.values()) |v| _ = try resolve(v, vars);
    if (wire.field(doc, "export")) |extra| {
        if (extra != .object) return error.InvalidTheme;
        for (extra.object.keys(), extra.object.values()) |key, v| {
            if (!contains(&.{ "pageBg", "cardBg", "infoBg" }, key)) return error.UnknownThemeField;
            _ = try resolve(v, vars);
        }
    }
    const tokens = wire.field(doc, "colors") orelse return error.MissingThemeColors;
    if (tokens != .object) return error.InvalidTheme;
    for (required) |key| if (!tokens.object.contains(key)) return error.MissingThemeColor;
    for (tokens.object.keys(), tokens.object.values()) |key, v| {
        if (!contains(&required, key) and !contains(&optional, key)) return error.UnknownThemeColor;
        _ = try resolve(v, vars);
    }
    return .{ .name = name, .accent = try resolve(tokens.object.get("accent").?, vars) };
}

test "strict theme snapshots reject invalid siblings, recover, then reject the same error on reload" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tokens: Value = .{ .object = .empty };
    for (required) |key| try tokens.object.put(a, key, .{ .string = "" });
    try tokens.object.put(a, "accent", .{ .string = "brand" });
    const raw = try wire.encode(a, .{ .name = "iris", .colors = tokens, .vars = .{ .brand = "violet", .violet = "#a8f" } });
    const extra = try std.mem.concat(a, u8, &.{ "{\"unsupported\":true,", raw[1..] });
    try t.expectError(error.UnknownThemeField, parse(a, extra));
    try t.expectEqual(colors.Rgb{ 170, 136, 255 }, (try parse(a, raw)).accent.rgb);
    try t.expectError(error.UnknownThemeField, parse(a, extra));
    try t.expectError(error.MissingThemeColor, parse(a, "{\"name\":\"iris\",\"colors\":{\"accent\":42}}"));
    try t.expectError(error.CyclicThemeVariable, parse(a, "{\"name\":\"iris\",\"vars\":{\"a\":\"b\",\"b\":\"a\"}}"));
    try tokens.object.put(a, "border", .{ .integer = 256 });
    try t.expectError(error.InvalidThemeColor, parse(a, try wire.encode(a, .{ .name = "iris", .colors = tokens, .vars = .{ .brand = 4 } })));
}

test "palette indices use the exact decimal value, including exponent notation" {
    const t = std.testing;
    for ([_]Bytes{ "42.0", "4.2e1", "4200E-2", "0.0042e+4" }) |number| try t.expectEqual(42, try paletteIndex(number));
    try t.expectEqual(105, try paletteIndex("1.05e2"));
    try t.expectEqual(0, try paletteIndex("-0.0"));
    for ([_]Bytes{ "42.5", "256.0", "-1.0", "42.000000000000001", "255.000000000000001", "1e-400" }) |number| try t.expectError(error.InvalidThemeColor, paletteIndex(number));
}
