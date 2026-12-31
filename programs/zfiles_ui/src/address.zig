//! Where one is, as a bar: a button for each folder of the path. What does not fit is folded into the
//! first button, from the left. A click behind the last one is to type an address.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const names = @import("names.zig");
const fit = @import("rows.zig").fit;
const Rect = zr.Rect;
const Ui = zui.Ui;

/// Longest path a system call takes, with its end.
pub const max = 4096;

/// The parts of a path one after another: each `path[0..end]` is a folder's path, or at last the
/// whole. What `trash` holds begins with that, as one part.
pub const Parts = struct {
    path: []const u8,
    trash: ?[]const u8 = null,
    at: usize = 0,

    pub const Part = struct { name: []const u8, end: usize };

    pub fn next(p: *Parts) ?Part {
        if (p.at == 0) {
            if (p.path.len == 0) return null;
            if (p.trash) |t| if (names.within(p.path, t)) {
                p.at = t.len;
                return .{ .name = "Trash", .end = p.at };
            };
            p.at = 1;
            return .{ .name = "/", .end = 1 };
        }
        var from = p.at;
        while (from < p.path.len and p.path[from] == '/') from += 1;
        if (from == p.path.len) return null;
        p.at = std.mem.indexOfScalarPos(u8, p.path, from, '/') orelse p.path.len;
        return .{ .name = p.path[from..p.at], .end = p.at };
    }
};

pub const Address = struct {
    node: zui.Node = .{},
    /// Without a "/" at its end, but for the root. The caller's.
    path: []const u8 = "",
    trash: ?[]const u8 = null,
    pressed: Hit = .none,
    ctx: *anyopaque,
    cb: *const Callbacks,

    pub const Callbacks = struct {
        /// The folder `path[0..end]` was clicked.
        go: *const fn (*anyopaque, end: usize) void,
        /// The first button, for the `folded` parts that are not shown, was clicked; below it is here.
        fold: *const fn (*anyopaque, folded: usize, x: i32, y: i32) void,
        edit: *const fn (*anyopaque) void,
    };

    const Hit = union(enum) { none, fold, part: usize, rest };
    const pad = 7;
    const gap = 2;
    const dots = "\u{2026}";

    pub fn widget(self: *Address) zui.Widget {
        return zui.widget.make(Address, self);
    }
    pub fn measure(_: *Address, ui: *Ui) zui.widget.Size {
        return .{ .w = 160, .h = ui.lineHeight(.ui, ui.theme.font_size) + ui.theme.padding + ui.theme.padding / 2 };
    }

    pub fn set(self: *Address, path: []const u8) void {
        self.path = path;
        self.pressed = .none;
        self.node.invalidate();
    }

    fn parts(self: *const Address) Parts {
        return .{ .path = self.path, .trash = self.trash };
    }

    fn textWidth(ui: *const Ui, text: []const u8) i32 {
        return @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, text)));
    }

    fn nameWidth(ui: *const Ui, name: []const u8) i32 {
        var b: [names.max_shown]u8 = undefined;
        return textWidth(ui, names.safe(&b, name)) + 2 * pad;
    }

    /// Behind the last button there is always room to click.
    const behind = 28;

    fn room(self: *const Address) i32 {
        return self.node.bounds.w - 2 * inset - behind;
    }
    const inset = 3;

    /// How many parts do not fit. The last always does, cut if it must be.
    pub fn folded(self: *const Address, ui: *const Ui) usize {
        var all: i32 = 0;
        var n: usize = 0;
        var it = self.parts();
        while (it.next()) |p| : (n += 1) all += nameWidth(ui, p.name) + gap;
        if (all <= self.room()) return 0;
        const left = self.room() - textWidth(ui, dots) - 2 * pad - gap;
        it = self.parts();
        for (0..n) |i| {
            if (all <= left or i + 1 == n) return i;
            all -= nameWidth(ui, it.next().?.name) + gap;
        }
        return 0;
    }

    /// The buttons that are shown, from the left.
    pub const Buttons = struct {
        a: *const Address,
        ui: *const Ui,
        it: Parts,
        folded: usize,
        x: i32,
        first: bool = true,

        const Button = struct { r: Rect, name: []const u8, hit: Hit, last: bool };

        pub fn next(s: *Buttons) ?Button {
            const b = s.a.node.bounds;
            const first = s.first;
            s.first = false;
            const p: ?Parts.Part = if (first and s.folded > 0) null else s.it.next() orelse return null;
            const whole = if (p) |x| nameWidth(s.ui, x.name) else textWidth(s.ui, dots) + 2 * pad;
            const end = @as(i32, @intCast(b.right())) - inset - behind;
            const w = std.math.clamp(whole, 0, @max(0, end - s.x));
            const r = Rect.init(s.x, b.y + inset, w, @max(0, b.h - 2 * inset));
            s.x += w + gap;
            return .{ .r = r, .name = if (p) |x| x.name else dots, .hit = if (p) |x| .{ .part = x.end } else .fold, .last = if (p) |x| x.end == s.a.path.len else false };
        }
    };

    pub fn buttons(self: *const Address, ui: *const Ui) Buttons {
        const n = self.folded(ui);
        var it = self.parts();
        for (0..n) |_| _ = it.next();
        return .{ .a = self, .ui = ui, .it = it, .folded = n, .x = self.node.bounds.x + inset };
    }

    fn hitAt(self: *const Address, ui: *const Ui, x: f32, y: f32) Hit {
        const px: i32 = @intFromFloat(std.math.clamp(@floor(x), -1e6, 1e6));
        const py: i32 = @intFromFloat(std.math.clamp(@floor(y), -1e6, 1e6));
        if (!self.node.bounds.contains(px, py)) return .none;
        var it = self.buttons(ui);
        // The bar's edge above and below a button is the button's.
        while (it.next()) |b| if (px >= b.r.x and px < b.r.right()) return b.hit;
        return .rest;
    }

    pub fn event(self: *Address, ui: *Ui, e: zui.Event) bool {
        if (e != .button) return false;
        const b = e.button;
        if (b.button != zui.event.button_left) return true;
        const at = self.hitAt(ui, b.x, b.y);
        if (b.pressed) {
            self.pressed = at;
            self.node.invalidate();
            return true;
        }
        const was = self.pressed;
        self.pressed = .none;
        self.node.invalidate();
        if (!std.meta.eql(was, at)) return true;
        const r = self.node.bounds;
        switch (at) {
            .none => {},
            .fold => self.cb.fold(self.ctx, self.folded(ui), r.x, @intCast(r.bottom() + 4)),
            .part => |end| self.cb.go(self.ctx, end),
            .rest => self.cb.edit(self.ctx),
        }
        return true;
    }

    pub fn describe(self: *Address, v: zui.describe.View) zui.describe.View {
        const b = self.node.bounds;
        const inner = v.within(b.inset(1));
        var it = self.buttons(v.ui);
        while (it.next()) |x| {
            var safe_buf: [names.max_shown]u8 = undefined;
            var cut: [names.max_shown + 3]u8 = undefined;
            const name = names.safe(&safe_buf, x.name);
            const seen = fit(v.ui, name, @floatFromInt(@max(0, x.r.w - 2 * pad)), &cut);
            _ = inner.add(.{ .role = .button, .at = x.r, .name = .{ .text = seen, .cut = seen.ptr != name.ptr }, .chosen = x.last });
        }
        return inner;
    }

    pub fn paint(self: *Address, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.card);
        p.border(b, radius, 1, t.rule);
        const q = p.clipped(b.inset(1));
        var it = self.buttons(p.ui);
        while (it.next()) |x| {
            const held = std.meta.eql(self.pressed, x.hit);
            q.rounded(x.r, radius - 2, if (held) zr.color.over(zr.color.rgba(0x000000, 60), t.card2) else t.card2);
            var safe_buf: [names.max_shown]u8 = undefined;
            var cut: [names.max_shown + 3]u8 = undefined;
            const text = fit(p.ui, names.safe(&safe_buf, x.name), @floatFromInt(@max(0, x.r.w - 2 * pad)), &cut);
            q.text(@floatFromInt(x.r.x + pad), p.ui.baseline(.ui, t.font_size, x.r), text, .ui, t.font_size, if (x.last) t.ink else t.ink2);
        }
    }
};

/// The absolute path that `typed` means in the folder `here`: "~" is `home`, and what `names.safe`
/// spelled out is taken back. ".", ".." and more than one "/" are resolved by the names alone.
/// Null: it is too long, or empty.
pub fn resolve(buf: *[max]u8, typed: []const u8, here: []const u8, home: []const u8) ?[]const u8 {
    var plain_buf: [max]u8 = undefined;
    var text = names.unsafe(&plain_buf, typed) orelse return null;
    // A blank before a whole path came along with it; any other is of a name.
    const from = std.mem.trimStart(u8, text, " ");
    if (from.len == 0) return null;
    if (from[0] == '/' or from[0] == '~') text = from;
    var out: Path = .{ .buf = buf };
    var rest = text;
    if (text[0] == '~' and (text.len == 1 or text[1] == '/')) {
        if (!out.add(home)) return null;
        rest = text[1..];
    } else if (text[0] != '/') if (!out.add(here)) return null;
    if (!out.add(rest)) return null;
    if (out.len == 0) {
        buf[0] = '/';
        out.len = 1;
    }
    return buf[0..out.len];
}

const Path = struct {
    buf: *[max]u8,
    len: usize = 0,

    fn add(p: *Path, path: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |c| {
            if (std.mem.eql(u8, c, ".")) continue;
            if (std.mem.eql(u8, c, "..")) {
                p.len = std.mem.lastIndexOfScalar(u8, p.buf[0..p.len], '/') orelse 0;
                continue;
            }
            // One byte stays for the end.
            if (p.len + 1 + c.len >= max) return false;
            p.buf[p.len] = '/';
            @memcpy(p.buf[p.len + 1 ..][0..c.len], c);
            p.len += 1 + c.len;
        }
        return true;
    }
};
