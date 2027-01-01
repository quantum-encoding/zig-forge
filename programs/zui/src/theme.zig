//! Themes as TOML (programs/zig_toml): what a program, a window's frame, the bar and the background are drawn
//! with. `all` has the ones a user chooses from, by name; `zinc.toml` (GUI_SPEC §3.6) is what a theme file is read
//! over, so it may give any part. Metrics are logical pixels; `scale` turns them into device pixels.

const std = @import("std");
const toml = @import("toml");
const zr = @import("zraster");
const Pixel = zr.Pixel;

pub const Named = struct {
    /// In a settings file and between programs; and what the user reads.
    name: []const u8,
    label: []const u8,
    toml: []const u8,
};

/// Another theme is a file beside these and its line here.
pub const all = [_]Named{
    .{ .name = "dark", .label = "Dark", .toml = @embedFile("dark.toml") },
    .{ .name = "light", .label = "Light", .toml = @embedFile("light.toml") },
};
pub const default = &all[0];

/// The one of `all` that is called so.
pub fn named(name: []const u8) ?*const Named {
    for (&all) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// A colour by what it is for: it follows when the theme changes.
pub const Tone = enum { ground, card, card2, ink, ink2, accent, signal, danger };

pub const Theme = struct {
    ground: Pixel,
    card: Pixel,
    card2: Pixel,
    /// Lines between things.
    rule: Pixel,
    /// Around what can be used: a button, a field, a list.
    edge: Pixel,
    ink: Pixel,
    ink2: Pixel,
    /// With `ground` for the ink on it.
    accent: Pixel,
    signal: Pixel,
    danger: Pixel,
    /// Over what is under the pointer, and what is held down.
    hover: Pixel,
    pressed: Pixel,
    /// Corner radius of cards, buttons and fields.
    radius: u16,
    /// UI text size, pixels per em.
    font_size: f32,
    mono_size: f32,
    padding: u16,
    /// Device pixels per logical pixel.
    scale: u16,
    frame: Frame,
    bar: Bar,
    icons: Icons,
    background: Background,
    /// Behind the login screen and the questions of the seat.
    login: Background,
    terminal: Terminal,

    /// A window's title bar and border; `front` is the window in use.
    pub const Frame = struct {
        /// Of the title bar, and of the text in it.
        height: u16,
        size: f32,
        radius: u16,
        /// Of the line around it. The window keeps its place when that changes: the room is for the wider.
        width: u16,
        width_front: u16,
        title: Pixel,
        title_front: Pixel,
        ink: Pixel,
        ink_front: Pixel,
        edge: Pixel,
        edge_front: Pixel,
        /// Over the title's buttons.
        hover: Pixel,
        pressed: Pixel,
    };

    /// The session's bar.
    pub const Bar = struct {
        ground: Pixel,
        edge: Pixel,
        /// Behind the program in use.
        active: Pixel,
        separator: Pixel,
        /// For an open window.
        dot: Pixel,
    };

    pub const Icons = struct {
        /// The dark square that some stand on, and the drawing on it.
        tile: Pixel,
        tile_edge: Pixel,
        ink: Pixel,
        line: Pixel,
        menu: Pixel,
        menu_ink: Pixel,
        gear: Pixel,
        gear_ink: Pixel,
        folder: Pixel,
        folder_back: Pixel,
        paper: Pixel,
        paper_ink: Pixel,
    };

    /// Light that falls off around a point: `colors[i]` at `stops[i]` of the way from there to the farthest corner.
    pub const Background = struct {
        /// Shares of the display's width and height.
        center_x: f32,
        center_y: f32,
        /// 1: each pixel is rounded at a height of its own, so that no steps are seen between the colours. 0: to the
        /// nearest colour.
        grain: u16,
        colors: [most]Pixel,
        stops: [most]f32,
        n: u8,

        pub const most = 4;
    };

    pub const Terminal = struct {
        ground: Pixel,
        ink: Pixel,
        cursor: Pixel,
        cursor_ink: Pixel,
        selection: Pixel,
        selection_ink: Pixel,
        /// The sixteen that programs ask for by number: as a ground; as text on the window's own ground; and as text on
        /// any other. One list cannot do: white is no text on a light window, and is what is written on blue.
        ansi: [16]Pixel,
        bare: [16]Pixel,
        over: [16]Pixel,
    };

    /// zinc.toml, built in.
    pub const zinc_toml = @embedFile("zinc.toml");

    /// The zinc theme: `zinc_toml` parsed.
    pub fn zinc(allocator: std.mem.Allocator) Error!Theme {
        return parse(allocator, zinc_toml, blank);
    }

    /// The desktop's own theme, as long as nobody has chosen.
    pub fn standard(allocator: std.mem.Allocator) Error!Theme {
        return of(allocator, default);
    }

    pub fn of(allocator: std.mem.Allocator, which: *const Named) Error!Theme {
        return parse(allocator, which.toml, null);
    }

    pub const Error = toml.ParseError || error{ BadTheme, BadColor };

    /// Everything zero: what `zinc_toml` is parsed over, so it must set every field.
    const blank = blk: {
        var t = std.mem.zeroes(Theme);
        t.scale = 1;
        break :blk t;
    };

    pub fn tone(t: *const Theme, what: Tone) Pixel {
        return switch (what) {
            inline else => |x| @field(t, @tagName(x)),
        };
    }

    /// The tint of what is selected, from 0 to 255.
    pub fn tint(t: *const Theme, strength: u8) Pixel {
        return zr.color.scale(t.accent, strength);
    }

    /// `text` over `base` (or over zinc when null). Unknown keys are ignored; a known key with
    /// a bad value is an error.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8, base: ?Theme) Error!Theme {
        var t: Theme = base orelse try zinc(allocator);
        var doc = try toml.parseToml(allocator, text);
        defer doc.deinit(allocator);
        if (try section(&doc, "colors")) |c| inline for (colors) |f| try read(c, f[0], &@field(t, f[1]));
        if (try section(&doc, "metrics")) |m| inline for (metrics) |f| try read(m, f[0], &@field(t, f[1]));
        if (try section(&doc, "display")) |d| {
            if (d.get("scale")) |v| t.scale = try intIn(v, 1, 8);
        }
        inline for (groups) |g| if (try section(&doc, g)) |s| {
            const to = &@field(t, g);
            inline for (comptime std.meta.fieldNames(@TypeOf(to.*))) |f| if (comptime !std.mem.eql(u8, f, "n")) {
                if (comptime (std.mem.eql(u8, g, "background") or std.mem.eql(u8, g, "login")) and (std.mem.eql(u8, f, "colors") or std.mem.eql(u8, f, "stops"))) continue;
                try read(s, comptime key(f), &@field(to, f));
            };
        };
        inline for (.{ "background", "login" }) |g| if (try section(&doc, g)) |s| try readLight(s, &@field(t, g));
        return t;
    }

    const colors = .{
        .{ "ground", "ground" }, .{ "card", "card" },     .{ "card-2", "card2" },
        .{ "rule", "rule" },     .{ "edge", "edge" },     .{ "ink", "ink" },
        .{ "ink-2", "ink2" },    .{ "accent", "accent" }, .{ "signal", "signal" },
        .{ "danger", "danger" }, .{ "hover", "hover" },   .{ "pressed", "pressed" },
    };
    const metrics = .{ .{ "radius", "radius" }, .{ "padding", "padding" }, .{ "font-size", "font_size" }, .{ "mono-size", "mono_size" } };
    /// Each a section whose keys are the fields' names.
    const groups = .{ "frame", "bar", "icons", "background", "login", "terminal" };
};

fn key(comptime field: []const u8) []const u8 {
    comptime {
        var k: [field.len]u8 = undefined;
        for (field, &k) |c, *o| o.* = if (c == '_') '-' else c;
        const done = k;
        return &done;
    }
}

/// The value of `name`, if it is there, as the type it goes to.
fn read(from: *const toml.Table, name: []const u8, to: anytype) Theme.Error!void {
    const v = from.get(name) orelse return;
    switch (@TypeOf(to)) {
        *Pixel => to.* = try colorOf(v),
        *u16 => to.* = try intIn(v, 0, 64),
        *f32 => to.* = if (std.mem.startsWith(u8, name, "center")) try numberIn(v, 0, 1) else try numberIn(v, 4, 96),
        *[16]Pixel => {
            if (v != .array or v.array.items.items.len != to.len) return error.BadTheme;
            for (v.array.items.items, to) |x, *c| c.* = try colorOf(x);
        },
        else => comptime unreachable,
    }
}

/// The colours and where they are come together, as many of the one as of the other.
fn readLight(from: *const toml.Table, to: *Theme.Background) Theme.Error!void {
    const colors = from.get("colors") orelse return if (from.get("stops") == null) {} else error.BadTheme;
    const stops = from.get("stops") orelse return error.BadTheme;
    if (colors != .array or stops != .array) return error.BadTheme;
    const n = colors.array.items.items.len;
    if (n == 0 or n > Theme.Background.most or stops.array.items.items.len != n) return error.BadTheme;
    var last: f32 = 0;
    for (colors.array.items.items, stops.array.items.items, 0..) |c, s, i| {
        to.colors[i] = try colorOf(c);
        // Seen through, there is nothing behind it.
        if (zr.color.alpha(to.colors[i]) != 255) return error.BadTheme;
        to.stops[i] = try numberIn(s, last, 1);
        last = to.stops[i];
    }
    to.n = @intCast(n);
}

fn colorOf(v: toml.Value) Theme.Error!Pixel {
    return switch (v) {
        .string => |s| parseColor(s),
        else => error.BadTheme,
    };
}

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

fn numberIn(v: toml.Value, lo: f64, hi: f64) Theme.Error!f32 {
    const f: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.BadTheme,
    };
    if (!(f >= lo and f <= hi)) return error.BadTheme;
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

test "every key of a theme is in each of the files" {
    const a = testing.allocator;
    for ([_][]const u8{ Theme.zinc_toml, all[0].toml, all[1].toml }) |text| {
        var doc = try toml.parseToml(a, text);
        defer doc.deinit(a);
        inline for (Theme.colors) |f| try testing.expect((try section(&doc, "colors")).?.get(f[0]) != null);
        inline for (Theme.metrics) |f| try testing.expect((try section(&doc, "metrics")).?.get(f[0]) != null);
        inline for (Theme.groups) |g| {
            const s = (try section(&doc, g)).?;
            inline for (comptime std.meta.fieldNames(@FieldType(Theme, g))) |f| {
                if (comptime std.mem.eql(u8, f, "n")) continue;
                try testing.expect(s.get(comptime key(f)) != null);
            }
        }
    }
}

test "themes by name" {
    const a = testing.allocator;
    try testing.expectEqualStrings("dark", default.name);
    try testing.expectEqual(@as(?*const Named, null), named("zinc"));
    try testing.expectEqual(@as(?*const Named, null), named(""));
    const dark = try Theme.standard(a);
    const light = try Theme.of(a, named("light").?);
    try testing.expectEqual(color.rgb(0x131a26), dark.ground);
    try testing.expectEqual(color.rgb(0x62c0f5), dark.frame.edge_front);
    try testing.expectEqual(@as(u16, 2), dark.frame.width_front);
    try testing.expectEqual(@as(u8, 4), dark.background.n);
    try testing.expectEqual(@as(f32, 0.26), dark.background.stops[1]);
    try testing.expectEqual(color.rgb(0xffffff), light.card);
    try testing.expectEqual(light.ink2, light.tone(.ink2));
    // From one to the other nothing of a program moves.
    inline for (.{ "radius", "font_size", "mono_size", "padding", "scale" }) |f| try testing.expectEqual(@field(dark, f), @field(light, f));
}

/// By the formula of WCAG 2, of two colours that nothing is seen through.
fn contrast(a: Pixel, b: Pixel) f64 {
    const S = struct {
        fn channel(v: u8) f64 {
            const c = @as(f64, @floatFromInt(v)) / 255;
            return if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4);
        }
        fn light(p: Pixel) f64 {
            return 0.2126 * channel(color.red(p)) + 0.7152 * channel(color.green(p)) + 0.0722 * channel(color.blue(p));
        }
    };
    const x = S.light(a);
    const y = S.light(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

fn expectContrast(what: []const u8, a: Pixel, b: Pixel, least: f64) !void {
    const c = contrast(a, b);
    if (c >= least) return;
    std.debug.print("{s}: {d:.2}, and it should be {d:.1}\n", .{ what, c, least });
    return error.TooFaint;
}

test "contrast: every text of the desktop's themes at 4.5 to 1, and what can be used at 3 to 1" {
    try testing.expectApproxEqAbs(@as(f64, 21), contrast(color.rgb(0), color.rgb(0xffffff)), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 4.48), contrast(color.rgb(0x777777), color.rgb(0xffffff)), 0.01);
    for (&all) |*which| {
        const t = try Theme.of(testing.allocator, which);
        errdefer std.debug.print("in {s}\n", .{which.name});
        const over = color.over;
        for ([_]Pixel{ t.ground, t.card, t.card2, over(t.hover, t.card2), over(t.pressed, t.card2), over(t.tint(70), t.card), over(t.tint(60), t.card2) }) |ground| {
            try expectContrast("ink", t.ink, ground, 4.5);
        }
        try expectContrast("ink-2, selected", t.ink2, over(t.tint(70), t.card), 4.5);
        for ([_]Pixel{ t.ground, t.card, t.card2 }) |ground| {
            try expectContrast("ink-2", t.ink2, ground, 4.5);
            try expectContrast("danger", t.danger, ground, 4.5);
            try expectContrast("accent", t.accent, ground, 3);
        }
        try expectContrast("on accent", t.ground, t.accent, 4.5);
        try expectContrast("on accent, held", t.ground, over(t.pressed, t.accent), 4.5);
        try expectContrast("on danger", t.ground, t.danger, 4.5);
        const f = t.frame;
        try expectContrast("title", f.ink, f.title, 4.5);
        try expectContrast("title in front", f.ink_front, f.title_front, 4.5);
        try expectContrast("danger in a title", t.danger, f.title_front, 4.5);
        try expectContrast("edge in front", f.edge_front, f.title_front, 3);
        for ([_]Pixel{ t.bar.ground, t.bar.active }) |ground| {
            try expectContrast("bar", t.ink, ground, 4.5);
            try expectContrast("dot", t.bar.dot, ground, 3);
        }
        try expectContrast("bar, secondary", t.ink2, t.bar.ground, 4.5);
        const c = t.terminal;
        for ([_][2]Pixel{ .{ c.ink, c.ground }, .{ c.selection_ink, c.selection }, .{ c.cursor_ink, c.cursor } }) |x| try expectContrast("terminal", x[0], x[1], 4.5);
        // Also with the two exchanged, which is what a program means by "inverse".
        for (c.bare) |ink| try expectContrast("terminal's colours", ink, c.ground, 4.5);
    }
    const light = try Theme.of(testing.allocator, named("light").?);
    for ([_]Pixel{ light.ground, light.card, light.card2 }) |ground| try expectContrast("edge", light.edge, ground, 3);
}

test "contrast: in the light terminal black, white and plain text can be read on each of the colours" {
    const c = (try Theme.of(testing.allocator, named("light").?)).terminal;
    for (c.ansi, 0..) |ground, i| {
        errdefer std.debug.print("on colour {d}\n", .{i});
        switch (i) {
            // On black no black, and on the two whites no white: nothing but another colour could be read there.
            0 => {},
            else => for ([_]Pixel{ c.ink, c.over[0] }) |ink| try expectContrast("black", ink, ground, 4.5),
        }
        switch (i) {
            7, 15 => {},
            else => for ([_]Pixel{ c.over[7], c.over[15] }) |ink| try expectContrast("white", ink, ground, 4.5),
        }
    }
    // Black and white alike are read on a colour of one lightness only, so no two of these are to be told apart by
    // that, nor can one of them be written on another. By their hue they are.
    for (c.ansi[1..7], 1..) |a, i| for (c.ansi[1..i]) |b| {
        const far = @max(@abs(@as(i32, color.red(a)) - color.red(b)), @abs(@as(i32, color.green(a)) - color.green(b)), @abs(@as(i32, color.blue(a)) - color.blue(b)));
        try testing.expect(far > 50);
    };
    // White as a ground is to be seen in a white window: a program marks a line with it.
    try testing.expect(contrast(c.ansi[7], c.ground) > 1.15);
}

test "what a light is made of is checked" {
    const bad = [_][]const u8{
        "colors = [\"#000000\"]",
        "stops = [0]",
        "colors = []\nstops = []",
        "colors = [\"#000000\", \"#ffffff\"]\nstops = [0]",
        "colors = [\"#000000\", \"#ffffff\"]\nstops = [0.5, 0.4]",
        "colors = [\"#00000080\"]\nstops = [0]",
        "colors = [1]\nstops = [0]",
        "colors = \"#000000\"\nstops = 0",
        "center-x = 2",
        "colors = [\"#000000\", \"#000000\", \"#000000\", \"#000000\", \"#000000\"]\nstops = [0, 0, 0, 0, 0]",
    };
    for (bad) |b| {
        var buf: [256]u8 = undefined;
        try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, try std.fmt.bufPrint(&buf, "[background]\n{s}\n", .{b}), null));
    }
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[terminal]\nansi = [\"#000000\"]\n", null));
    try testing.expectError(error.BadTheme, Theme.parse(testing.allocator, "[frame]\nheight = 65\n", null));
    try testing.expectError(error.BadColor, Theme.parse(testing.allocator, "[bar]\ndot = \"blue\"\n", null));
}
