//! Only the UI owner resolves a selection. A preview never replaces the committed setting.
// Pi theme/{theme,theme-controller,system-theme}.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const cli = @import("../cli.zig");
const Terminal = @import("../platform/tty.zig").Terminal;
const colors = @import("../platform/colors.zig");
const Accent = colors.Accent;
const Rgb = colors.Rgb;
const Scheme = colors.Scheme;
const Bytes = []const u8;
const File = @import("theme_file.zig").File;

fn env(name: [*:0]const u8) Bytes {
    return std.mem.span(std.c.getenv(name) orelse return "");
}
fn hint(value: Bytes) Scheme {
    const last = std.mem.cutScalarLast(u8, value, ';');
    const bg = std.mem.trim(u8, if (last) |pair| pair[1] else value, " \t");
    if (bg.len > 2) return .dark;
    for (bg) |b| if (!std.ascii.isDigit(b)) return .dark;
    const index = std.fmt.parseInt(u4, bg, 10) catch return .dark;
    return if (index <= 6 or index == 8) .dark else .light;
}
const Mode = enum { basic, indexed, rgb };
fn mode(override: ?bool) Mode {
    if (override) |rgb| return if (rgb) .rgb else .indexed;
    const term = env("TERM");
    if (std.ascii.endsWithIgnoreCase(term, "-direct")) return .rgb;
    if (!std.ascii.startsWithIgnoreCase(term, "screen") and env("STY").len == 0) {
        const colorterm = env("COLORTERM");
        if (std.ascii.eqlIgnoreCase(colorterm, "truecolor") or std.ascii.eqlIgnoreCase(colorterm, "24bit")) return .rgb;
        if (!std.ascii.startsWithIgnoreCase(term, "tmux") and env("TMUX").len == 0) {
            if (std.mem.eql(u8, term, "xterm-kitty") or std.mem.eql(u8, term, "xterm-ghostty")) return .rgb;
            const program = env("TERM_PROGRAM");
            for ([_]Bytes{ "kitty", "ghostty", "wezterm", "iTerm.app", "vscode" }) |name| if (std.ascii.eqlIgnoreCase(program, name)) return .rgb;
        }
    }
    return if (std.mem.find(u8, term, "256") != null) .indexed else .basic;
}

extern "c" fn pow(x: f64, y: f64) f64;
extern "c" fn cbrt(x: f64) f64;
const Linear = struct {
    r: f64,
    g: f64,
    b: f64,
    fn channel(c: u8) f64 {
        const x = @as(f64, @floatFromInt(c)) / 255;
        return if (x <= 0.04045) x / 12.92 else pow((x + 0.055) / 1.055, 2.4);
    }
    fn of(rgb: Rgb) Linear {
        return .{ .r = channel(rgb[0]), .g = channel(rgb[1]), .b = channel(rgb[2]) };
    }
    fn luminance(c: Linear) f64 {
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b;
    }
    // Oklab lightness from Pi tui/src/oklab.ts. Copyright (c) 2021 Björn Ottosson, MIT (THIRD_PARTY_NOTICES).
    fn lightness(c: Linear) f64 {
        const l = cbrt(0.4122214694707629 * c.r + 0.5363325372617349 * c.g + 0.0514459932675022 * c.b);
        const m = cbrt(0.2119034958178251 * c.r + 0.6806995506452344 * c.g + 0.1073969535369405 * c.b);
        const s = cbrt(0.0883024591900564 * c.r + 0.2817188391361215 * c.g + 0.6299787016738222 * c.b);
        return 0.210454268309314 * l + 0.793617774702305 * m - 0.0040720430116193 * s;
    }
};
fn contrast(a: f64, b: f64) f64 {
    return (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
}
fn appearance(bg: Linear, fg: ?Rgb) Scheme {
    const white = contrast(1, bg.luminance());
    const black = contrast(0, bg.luminance());
    // Foreground direction can only affect the decision if both extremes are readable.
    if (white >= 4.5 and black >= 4.5) if (fg) |rgb| {
        const delta = Linear.of(rgb).lightness() - bg.lightness();
        if (@abs(delta) > 0.05) return if (delta > 0) .dark else .light;
    };
    return if (white >= black) .dark else .light;
}

const Name = union(enum) {
    system,
    light,
    dark,
    custom: Accent,

    fn lookup(text: Bytes, files: []const File) ?Name {
        if (std.mem.eql(u8, text, "system")) return .system;
        if (std.mem.eql(u8, text, "light")) return .light;
        if (std.mem.eql(u8, text, "dark")) return .dark;
        for (files) |file| if (std.mem.eql(u8, text, file.name)) return .{ .custom = file.accent };
        return null;
    }
};
const Setting = struct {
    light: Name = .system,
    dark: Name = .system,

    fn parse(value: Bytes, files: []const File) ?Setting {
        const names = cli.themeNames(value) catch return null;
        return .{ .light = Name.lookup(names.light, files) orelse return null, .dark = Name.lookup(names.dark, files) orelse return null };
    }
    fn automatic(self: Setting, format: Mode) bool {
        if (self.light == .system or !std.meta.eql(self.light, self.dark)) return true;
        return format == .basic and self.light == .custom and basicAccent(self.light.custom) == null;
    }
};

fn basicAccent(accent: Accent) ?Accent {
    if (accent == .foreground) return accent;
    if (accent == .indexed and accent.indexed < 8) return .{ .ansi = accent.indexed };
    return null;
}

// Rounded accent tokens from Pi light.json and dark.json; indexed RGB is the xterm cube color.
const light_rgb = Rgb{ 116, 89, 180 };
const dark_rgb = Rgb{ 167, 152, 215 };
fn fixed(format: Mode, scheme: Scheme) Accent {
    const light = scheme == .light;
    return switch (format) {
        .basic => .{ .ansi = if (light) 4 else 6 },
        .indexed => .{ .indexed = if (light) 97 else 140 },
        .rgb => .{ .rgb = if (light) light_rgb else dark_rgb },
    };
}
fn system(format: Mode, reported: colors.Colors, scheme: Scheme) Accent {
    if (format == .basic) return fixed(format, scheme);
    const bg = Linear.of(reported.bg orelse return .{ .indexed = 5 }).luminance();
    if (reported.palette) |palette| {
        const accent = palette[5];
        if (contrast(bg, Linear.of(accent).luminance()) >= 4.5) return if (format == .rgb) .{ .rgb = accent } else .{ .indexed = 5 };
    }
    const fallback = fixed(format, scheme);
    const rgb = if (fallback == .rgb) fallback.rgb else if (scheme == .light) Rgb{ 135, 95, 175 } else Rgb{ 175, 135, 215 };
    if (contrast(bg, Linear.of(rgb).luminance()) >= 4.5) return fallback;
    const white = scheme == .dark;
    if (format == .indexed) return .{ .indexed = if (white) 231 else 16 };
    return .{ .rgb = @splat(if (white) 255 else 0) };
}

pub const Controller = struct {
    selection: Setting = .{},
    manual: [256]u8 = undefined,
    manual_len: usize = 0,
    dismissed: ?u64 = null,
    format: Mode = .basic,
    fallback: Scheme = .dark,
    scheme: Scheme = .dark,
    generated: Accent = .{ .ansi = 5 },

    pub fn configure(self: *Controller, t: *Terminal, name: Bytes, true_color: ?bool, files: []const File) !bool {
        const setting = Setting.parse(if (self.manual_len == 0) name else self.manual[0..self.manual_len], files);
        self.selection = setting orelse .{};
        self.format = mode(true_color);
        self.fallback = hint(env("COLORFGBG"));
        try t.watchColors(self.selection.automatic(self.format));
        self.rebuild(t.palette.current);
        t.accent = self.resolve(self.selection);
        return setting != null;
    }
    pub fn rebuild(self: *Controller, reported: colors.Colors) void {
        self.scheme = if (reported.bg) |bg| appearance(Linear.of(bg), reported.fg) else reported.scheme orelse self.fallback;
        self.generated = system(self.format, reported, self.scheme);
    }
    fn resolve(self: *const Controller, setting: Setting) Accent {
        const name = if (self.scheme == .light) setting.light else setting.dark;
        return switch (name) {
            .system => self.generated,
            .light => fixed(self.format, .light),
            .dark => fixed(self.format, .dark),
            .custom => |accent| switch (self.format) {
                .rgb => accent,
                .indexed => if (accent == .rgb) .{ .indexed = @import("theme_color.zig").indexed(accent.rgb) } else accent,
                .basic => basicAccent(accent) orelse fixed(.basic, self.scheme),
            },
        };
    }
    // Never scan a large draft, follow a path or keep a borrowed candidate across frames.
    pub fn preview(self: *const Controller, text: Bytes, files: []const File) Accent {
        if (text.len <= 256 + "/theme ".len) if (std.mem.cutPrefix(u8, text, "/theme ")) |value| {
            if (value.len != 0) return self.resolve(Setting.parse(value, files) orelse .{});
        };
        return self.resolve(self.selection);
    }
    pub fn select(self: *Controller, t: *Terminal, command: Bytes, files: []const File) !void {
        const value = try cli.trimPipe(command["/theme".len..]);
        if (value.len == 0) return t.write("[Use /theme system, light, dark or LIGHT/DARK · Tab previews · Enter applies for this run]\r\n");
        const next = Setting.parse(value, files) orelse return t.write("[Theme unavailable · previous selection kept]\r\n");
        self.selection = next;
        self.manual_len = value.len;
        @memcpy(self.manual[0..value.len], value);
        try t.watchColors(next.automatic(self.format));
        try t.write(if (t.color) "[Theme applied for this run]\r\n" else "[Theme selected for this run · terminal color disabled]\r\n");
    }
};

test "appearance uses reported background before scheme and COLORFGBG; a preview cannot change selection" {
    const t = std.testing;
    try t.expectEqual(Scheme.dark, hint("1;xpm;8"));
    try t.expectEqual(Scheme.light, hint("0; 07"));
    try t.expectEqual(Scheme.dark, hint("0;16"));
    var ui: Controller = .{ .format = .rgb, .selection = Setting.parse("light / dark", &.{}).? };
    ui.rebuild(.{ .scheme = .light });
    try t.expectEqual(light_rgb, ui.preview("", &.{}).rgb);
    try t.expectEqual(dark_rgb, ui.preview("/theme dark", &.{}).rgb);
    ui.rebuild(.{ .scheme = .light, .bg = .{ 0, 0, 0 } });
    try t.expectEqual(light_rgb, ui.preview("/theme light", &.{}).rgb);
    try t.expectEqual(dark_rgb, ui.preview("", &.{}).rgb);
    for ([_]u8{ 0, 255 }) |fg| try t.expectEqual(if (fg == 0) Scheme.light else Scheme.dark, appearance(Linear.of(@splat(117)), @as(Rgb, @splat(fg))));
}

test "reload resolves a chosen name against the new snapshot and recovers after a missing file" {
    const t = std.testing;
    var terminal: Terminal = .{ .fd = -1, .ansi = true, .color = true };
    var ui: Controller = .{};
    var files = [_]File{.{ .name = "iris", .accent = .{ .rgb = .{ 116, 89, 180 } } }};
    try t.expect(try ui.configure(&terminal, "iris", true, &files));
    try t.expectEqual(light_rgb, terminal.accent.rgb);
    try t.expect(ui.selection.automatic(.basic) and !ui.selection.automatic(.rgb));
    ui.rebuild(.{ .scheme = .dark });
    try t.expectEqual(dark_rgb, ui.preview("/theme iris/dark", &files).rgb);
    try t.expectEqual(light_rgb, ui.preview("", &files).rgb);
    @memcpy(ui.manual[0..4], "iris");
    ui.manual_len = 4;
    try t.expect(!try ui.configure(&terminal, "dark", true, &.{}));
    try t.expect(terminal.palette.automatic and terminal.accent.indexed == 5);
    files[0].accent = .{ .rgb = .{ 255, 0, 0 } };
    try t.expect(try ui.configure(&terminal, "dark", false, &files));
    try t.expect(!terminal.palette.automatic and terminal.accent.indexed == 196);
}
