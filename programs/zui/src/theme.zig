//! Themes as TOML (programs/zig_toml). The default is the zinc palette shared with the
//! operator's other apps (GUI_SPEC §3.6), from `zinc.toml`; a theme file overrides any part of
//! it. Metrics are logical pixels; `scale` turns them into device pixels.

const std = @import("std");
const toml = @import("toml");
const zr = @import("zraster");
const Pixel = zr.Pixel;

pub const Theme = struct {
    ground: Pixel,
    card: Pixel,
    card2: Pixel,
    rule: Pixel,
    ink: Pixel,
    ink2: Pixel,
    accent: Pixel,
    signal: Pixel,
    danger: Pixel,
    /// Corner radius of cards, buttons and fields.
    radius: u16,
    /// UI text size, pixels per em.
    font_size: f32,
    mono_size: f32,
    padding: u16,
    /// Device pixels per logical pixel.
    scale: u16,

    /// zinc.toml, built in.
    pub const default_toml = @embedFile("zinc.toml");

    /// The zinc theme: `default_toml` parsed.
    pub fn zinc(allocator: std.mem.Allocator) Error!Theme {
        return parse(allocator, default_toml, blank);
    }

    pub const Error = toml.ParseError || error{ BadTheme, BadColor };

    /// Everything zero: what `default_toml` is parsed over, so it must set every field.
    const blank = Theme{ .ground = 0, .card = 0, .card2 = 0, .rule = 0, .ink = 0, .ink2 = 0, .accent = 0, .signal = 0, .danger = 0, .radius = 0, .font_size = 0, .mono_size = 0, .padding = 0, .scale = 1 };

    /// `text` over `base` (or over zinc when null). Unknown keys are ignored; a known key with
    /// a bad value is an error.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8, base: ?Theme) Error!Theme {
        var t: Theme = base orelse try zinc(allocator);
        var doc = try toml.parseToml(allocator, text);
        defer doc.deinit(allocator);
        const colors = .{
            .{ "ground", "ground" }, .{ "card", "card" },   .{ "card-2", "card2" },
            .{ "rule", "rule" },     .{ "ink", "ink" },     .{ "ink-2", "ink2" },
            .{ "accent", "accent" }, .{ "signal", "signal" }, .{ "danger", "danger" },
        };
        if (try section(&doc, "colors")) |c| {
            inline for (colors) |kv| {
                if (c.get(kv[0])) |v| switch (v) {
                    .string => |str| @field(t, kv[1]) = try parseColor(str),
                    else => return error.BadTheme,
                };
            }
        }
        if (try section(&doc, "metrics")) |m| {
            if (m.get("radius")) |v| t.radius = try intIn(v, 0, 64);
            if (m.get("padding")) |v| t.padding = try intIn(v, 0, 64);
            if (m.get("font-size")) |v| t.font_size = try sizeIn(v);
            if (m.get("mono-size")) |v| t.mono_size = try sizeIn(v);
        }
        if (try section(&doc, "display")) |d| {
            if (d.get("scale")) |v| t.scale = try intIn(v, 1, 8);
        }
        return t;
    }
};

fn section(doc: *const toml.Table, name: []const u8) Theme.Error!?*const toml.Table {
    const v = doc.get(name) orelse return null;
    return switch (v) {
        .table => |t| t,
        else => error.BadTheme,
    };
}

fn intIn(v: toml.Value, lo: i64, hi: i64) Theme.Error!u16 {
    return switch (v) {
        .integer => |i| if (i >= lo and i <= hi) @intCast(i) else error.BadTheme,
        else => error.BadTheme,
    };
}

fn sizeIn(v: toml.Value) Theme.Error!f32 {
    const f: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.BadTheme,
    };
    if (!(f >= 4 and f <= 96)) return error.BadTheme;
    return @floatCast(f);
}


/// `#rrggbb`, `#rrggbbaa` or `rgba(r, g, b, a)` with `a` in 0..1, premultiplied.
pub fn parseColor(s: []const u8) error{BadColor}!Pixel {
    if (s.len > 0 and s[0] == '#') {
        if (s.len != 7 and s.len != 9) return error.BadColor;
        const v = std.fmt.parseInt(u32, s[1..], 16) catch return error.BadColor;
        if (s.len == 7) return color.rgb(@intCast(v));
        return color.rgba(@intCast(v >> 8), @truncate(v));
    }
    const pre = "rgba(";
    if (!std.mem.startsWith(u8, s, pre) or !std.mem.endsWith(u8, s, ")")) return error.BadColor;
    var it = std.mem.splitScalar(u8, s[pre.len .. s.len - 1], ',');
    var ch: [3]u8 = undefined;
    for (&ch) |*c| {
        const f = std.mem.trim(u8, it.next() orelse return error.BadColor, " ");
        c.* = std.fmt.parseInt(u8, f, 10) catch return error.BadColor;
    }
    const af = std.mem.trim(u8, it.next() orelse return error.BadColor, " ");
    if (it.next() != null) return error.BadColor;
    const a = std.fmt.parseFloat(f64, af) catch return error.BadColor;
    if (!(a >= 0 and a <= 1)) return error.BadColor;
    return color.premultiply(ch[0], ch[1], ch[2], @intFromFloat(@floor(a * 255 + 0.5)));
}

const testing = std.testing;
const color = zr.color;

test "colours: hex, hex with alpha, rgba()" {
    try testing.expectEqual(color.rgb(0x1c1c1e), try parseColor("#1c1c1e"));
    try testing.expectEqual(color.rgba(0x93b4f5, 0x80), try parseColor("#93B4F580"));
    // 0.08 * 255 = 20.4 -> 20
    try testing.expectEqual(color.rgba(0xffffff, 20), try parseColor("rgba(255,255,255,0.08)"));
    try testing.expectEqual(color.rgba(0x102030, 128), try parseColor("rgba( 16, 32 ,48, 0.5 )"));
    for ([_][]const u8{ "", "#12345", "#1234567", "#gg0000", "rgb(1,2,3)", "rgba(256,0,0,1)", "rgba(0,0,0,1.5)", "rgba(0,0,0)", "rgba(0,0,0,-0.1)", "red" }) |bad| {
        try testing.expectError(error.BadColor, parseColor(bad));
    }
}

test "the default theme is the zinc palette of GUI_SPEC §3.6" {
    const t = try Theme.zinc(testing.allocator);
    try testing.expectEqual(color.rgb(0x1c1c1e), t.ground);
    try testing.expectEqual(color.rgb(0x232326), t.card);
    try testing.expectEqual(color.rgb(0x2c2c30), t.card2);
    try testing.expectEqual(color.rgba(0xffffff, 20), t.rule);
    try testing.expectEqual(color.rgb(0xf4f4f5), t.ink);
    try testing.expectEqual(color.rgb(0xa1a1aa), t.ink2);
    try testing.expectEqual(color.rgb(0x93b4f5), t.accent);
    try testing.expectEqual(color.rgb(0xfbbf24), t.signal);
    try testing.expectEqual(color.rgb(0xf87171), t.danger);
    try testing.expectEqual(@as(u16, 1), t.scale);
    try testing.expectEqual(@as(u16, 6), t.radius);
    try testing.expectEqual(@as(u16, 8), t.padding);
    try testing.expectEqual(@as(f32, 13), t.font_size);
    try testing.expectEqual(@as(f32, 13), t.mono_size);
}

test "a theme file overrides part of a base theme" {
    const t = try Theme.parse(testing.allocator,
        \\[colors]
        \\accent = "#ff0000"
        \\[display]
        \\scale = 2
        \\[metrics]
        \\font-size = 14.5
        \\[future]
        \\whatever = 1
    , null);
    try testing.expectEqual(color.rgb(0xff0000), t.accent);
    try testing.expectEqual(color.rgb(0x1c1c1e), t.ground);
    try testing.expectEqual(@as(u16, 2), t.scale);
    try testing.expectEqual(@as(f32, 14.5), t.font_size);
}

test "bad values are refused" {
    try testing.expectError(error.BadColor, Theme.parse(testing.allocator, "[colors]\nink = \"blue\"\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[colors]\nink = 3\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[display]\nscale = 0\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[display]\nscale = 9\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[metrics]\nfont-size = 900\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[metrics]\nradius = -1\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "colors = 1\n", null));
    try testing.expect(std.meta.isError(Theme.parse(testing.allocator, "[colors\n", null)));
}
