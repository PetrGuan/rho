//! Theme colors are converted to numeric channels before they reach the terminal.
//! Oklab and Okhsl (Björn Ottosson, MIT), via Pi tui/src/{colors,oklab}.ts (see THIRD_PARTY_NOTICES).
const std = @import("std");
const Rgb = @import("../platform/colors.zig").Rgb;
const Bytes = []const u8;
const Linear = [3]f64;
extern "c" fn pow(x: f64, y: f64) f64;
extern "c" fn cbrt(x: f64) f64;

fn cube(x: f64) f64 {
    return x * x * x;
}

const Hue = struct {
    x: f64,
    y: f64,

    fn linear(self: Hue, light: f64, radius: f64) Linear {
        const a = self.x * radius;
        const b = self.y * radius;
        const l = cube(light + 0.3963377774 * a + 0.2158037573 * b);
        const m = cube(light - 0.1055613458 * a - 0.0638541728 * b);
        const s = cube(light - 0.0894841775 * a - 1.2914855480 * b);
        return .{
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        };
    }

    // For the cusp first find the zero-channel boundary, then scale the peak to 1.
    fn boundary(self: Hue, light: f64, upper: f64, cusp: bool) f64 {
        var lo: f64 = 0;
        var hi = upper;
        for (0..24) |_| {
            const mid = (lo + hi) * 0.5;
            const v = self.linear(light, mid);
            if (@min(v[0], v[1], v[2]) < 0 or (!cusp and @max(v[0], v[1], v[2]) > 1)) hi = mid else lo = mid;
        }
        return lo;
    }

    fn chroma(self: Hue, light: f64, saturation: f64) f64 {
        if (light <= 1e-6 or light >= 1 - 1e-6 or saturation == 0) return 0;
        const limit = self.boundary(light, 1, false);
        if (limit == 0 or saturation == 1) return limit;
        const slope = self.boundary(1, 1, true);
        const peak = self.linear(1, slope);
        const height = 1 / cbrt(@max(peak[0], peak[1], peak[2]));
        const scale = limit / (slope * @min(light, (1 - light) * height / (1 - height)));
        const a = self.x;
        const b = self.y;
        const s = 0.11516993 + 1 / (7.4477897 + 4.1590124 * b + a * (-2.19557347 + 1.75198401 * b + a * (-2.13704948 - 10.02301043 * b + a * (-4.24894561 + 5.38770819 * b + 4.69891013 * a))));
        const t = 0.11239642 + 1 / (1.6132032 - 0.68124379 * b + a * (0.40370612 + 0.90148123 * b + a * (-0.27087943 + 0.6122399 * b + a * (0.00299215 - 0.45399568 * b - 0.14661872 * a))));
        const mid = 0.9 * scale * pow(pow(light * s, -4) + pow((1 - light) * t, -4), -0.25);
        const base = 1 / @sqrt(pow(0.4 * light, -2) + pow(0.8 * (1 - light), -2));
        if (saturation < 0.8) return saturation * base / (1 - saturation * (1.25 - base / mid));
        const u = (saturation - 0.8) * 5;
        const k = 0.3125 * mid * mid / base;
        return mid + u * k / (1 - u + u * k / (limit - mid));
    }
};

fn number(text: Bytes) !f64 {
    for (text) |b| switch (b) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return error.InvalidThemeColor,
    };
    const n = std.fmt.parseFloat(f64, text) catch return error.InvalidThemeColor;
    if (!std.math.isFinite(n)) return error.InvalidThemeColor;
    return n;
}
fn fraction(text: Bytes) !f64 {
    const n = if (std.mem.cutSuffix(u8, text, "%")) |s| try number(s) / 100 else try number(text);
    if (n < 0 or n > 1) return error.InvalidThemeColor;
    return n;
}

pub fn parse(text: Bytes) !Rgb {
    var rgb: Rgb = undefined;
    if (std.mem.cutPrefix(u8, text, "#")) |hex| {
        if (hex.len != 3 and hex.len != 6) return error.InvalidThemeColor;
        for (hex) |b| if (!std.ascii.isHex(b)) return error.InvalidThemeColor;
        const width = hex.len / 3;
        for (&rgb, 0..) |*v, i| {
            const n = try std.fmt.parseInt(u8, hex[i * width ..][0..width], 16);
            v.* = if (width == 1) n * 17 else n;
        }
        return rgb;
    }
    const hsl = std.ascii.startsWithIgnoreCase(text, "okhsl(");
    if ((!hsl and !std.ascii.startsWithIgnoreCase(text, "oklch(")) or text[text.len - 1] != ')') return error.InvalidThemeColor;
    var it = std.mem.tokenizeAny(u8, text[6 .. text.len - 1], " \t\r\n");
    const first = it.next() orelse return error.InvalidThemeColor;
    const second = it.next() orelse return error.InvalidThemeColor;
    const third = it.next() orelse return error.InvalidThemeColor;
    if (it.next() != null) return error.InvalidThemeColor;
    const degrees = if (hsl) first else third;
    const angle = @mod(try number(if (std.ascii.endsWithIgnoreCase(degrees, "deg")) degrees[0 .. degrees.len - 3] else degrees), 360.0) * (std.math.pi / 180.0);
    const hue: Hue = .{ .x = @cos(angle), .y = @sin(angle) };
    const l = try fraction(if (hsl) third else first);
    const light = if (hsl) (l * l + 0.206 * l) / ((1.206 / 1.03) * (l + 0.03)) else l;
    const c = if (hsl) hue.chroma(light, try fraction(second)) else try number(second);
    if (!std.math.isFinite(c) or c < 0) return error.InvalidThemeColor;
    // A ray near pure blue can leave and re-enter sRGB. Keep a valid original point.
    var linear = hue.linear(light, @min(c, 1));
    if (!hsl and (c > 1 or @min(linear[0], linear[1], linear[2]) < -1e-7 or @max(linear[0], linear[1], linear[2]) > 1 + 1e-7)) {
        linear = hue.linear(light, hue.boundary(light, @min(c, 1), false));
    }
    for (linear, &rgb) |v, *channel| {
        const x = std.math.clamp(v, 0, 1);
        channel.* = @intFromFloat(@round(255 * (if (x <= 0.0031308) x * 12.92 else 1.055 * pow(x, 1.0 / 2.4) - 0.055)));
    }
    return rgb;
}

pub fn indexed(rgb: Rgb) u8 {
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    var best: u8 = 16;
    var distance: i32 = std.math.maxInt(i32);
    for (16..256) |i| {
        const n = i - 16;
        const candidate: Rgb = if (i < 232) .{ levels[n / 36], levels[n / 6 % 6], levels[n % 6] } else @splat(@intCast(8 + (i - 232) * 10));
        var d: i32 = 0;
        for (rgb, candidate) |v, w| {
            const delta = @as(i32, v) - w;
            d += delta * delta;
        }
        if (d < distance) {
            best = @intCast(i);
            distance = d;
        }
    }
    return best;
}

test "theme colors normalize to sRGB and reject malformed or nonfinite components" {
    const t = std.testing;
    try t.expectEqual(Rgb{ 170, 187, 204 }, try parse("#abc"));
    try t.expectEqual(Rgb{ 167, 152, 215 }, try parse("okhsl(295 50% 67%)"));
    try t.expectEqual(Rgb{ 255, 255, 255 }, try parse("oklch(100% 0.3 150deg)"));
    try t.expectEqual(Rgb{ 0, 0, 255 }, try parse("oklch(0.4520137183853429 0.31321437166460114 264.052020638055)"));
    try t.expectEqual(97, indexed(.{ 116, 89, 180 }));
    for ([_]Bytes{ "#1_3", "#ffff", "oklch(50% -1 0)", "okhsl(1e999 0 0)", "okhsl(5 101% .2)" }) |bad| try t.expectError(error.InvalidThemeColor, parse(bad));
}
