//! How a bar looks. A style puts the things of the model in places and draws them; what they are, what a click
//! does, the menu, the questions and what a screen reader is told are the same for all (`panel.zig`).
//!
//! Another style is a file with a `Style` in it, and its line in `all`.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const model = @import("model.zig");
const p = @import("zwp").protocol;
const Rect = zr.Rect;

pub const all = [_]*const Style{
    &@import("dock.zig").style,
    &@import("taskbar.zig").style,
};
pub const default = all[0];

/// The one that a settings file calls `name`, or the default.
pub fn named(name: []const u8) *const Style {
    for (all) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return default;
}

pub const Style = struct {
    /// In the settings file, and what the user reads.
    name: []const u8,
    label: []const u8,
    /// Logical pixels at the output's lower edge that are the bar's: other windows are kept off them, and
    /// the panel's window is so high while nothing is open.
    height: u16,
    /// Put everything in its place. `b` is as wide as the output and `height` high.
    layout: *const fn (m: *const model.Model, ui: *const zui.Ui, b: Rect, out: *Places) void,
    paint: *const fn (m: *const model.Model, q: *zui.Painter, places: *const Places, hand: Hand) void,
};

pub const Place = struct {
    item: model.Item,
    /// What is drawn for it, and where a click on it counts. Of two that overlap the later is clicked.
    at: Rect,
    /// Room for the name in logical pixels: as much of it is shown, and told. Null: it is not written there,
    /// and told whole.
    room: ?f32 = null,
};

pub const Places = struct {
    /// What the bar covers. The rest of its window is see-through.
    ground: Rect = .{},
    /// Empty where there is no room for it.
    clock: Rect = .{},
    buf: [max]Place = undefined,
    n: usize = 0,

    /// Things past this many have no place.
    pub const max = 256;

    pub fn add(o: *Places, place: Place) void {
        if (o.n == max or place.at.isEmpty()) return;
        o.buf[o.n] = place;
        o.n += 1;
    }
    pub fn slice(o: *const Places) []const Place {
        return o.buf[0..o.n];
    }
    pub fn of(o: *const Places, item: model.Item) ?*const Place {
        for (o.slice()) |*x| if (item.eql(x.item)) return x;
        return null;
    }
    pub fn hit(o: *const Places, x: f32, y: f32) ?model.Item {
        var i = o.n;
        while (i > 0) {
            i -= 1;
            if (o.buf[i].at.contains(@intFromFloat(@floor(x)), @intFromFloat(@floor(y)))) return o.buf[i].item;
        }
        return null;
    }
};

/// What the pointer does.
pub const Hand = struct {
    over: ?model.Item = null,
    pressed: ?model.Item = null,

    pub const Look = enum { plain, over, pressed };
    pub fn look(h: Hand, item: model.Item) Look {
        return if (item.eql(h.pressed)) .pressed else if (item.eql(h.over)) .over else .plain;
    }
};

pub const Cut = [p.max_title_bytes + 3]u8;

/// `text`, or as much of its beginning as fits in `room` logical pixels with an ellipsis.
pub fn fit(ui: *const zui.Ui, text: []const u8, room: f32, buf: *Cut) []const u8 {
    const size = ui.theme.font_size;
    if (ui.textWidth(.ui, size, text) <= room) return text;
    const dots = "\u{2026}";
    var n = text.len;
    while (n > 0) {
        n -= 1;
        // Only between characters.
        if (text[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], text[0..n]);
        @memcpy(buf[n..][0..dots.len], dots);
        const s = buf[0 .. n + dots.len];
        if (ui.textWidth(.ui, size, s) <= room) return s;
    }
    return "";
}
