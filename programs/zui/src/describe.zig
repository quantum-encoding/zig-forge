//! What a window shows, in words, for a screen reader or a test: `window` writes it into memory that somebody else reads
//! (`elements.zig`). It tells no more than a picture of the window would: rows that are scrolled away, tabs that are not in
//! front and the ends of texts that do not fit are left out. While a menu or a dialog is open, it is that and nothing below.
//!
//! A widget has `pub fn describe(self, v: View) View`: it adds what it is, and returns the view for its children.

const std = @import("std");
const zr = @import("zraster");
const Rect = zr.Rect;
const elements = @import("elements.zig");
const Ui = @import("ui.zig").Ui;
const Widget = @import("widget.zig").Widget;
const painter = @import("painter.zig");
const FontKind = painter.FontKind;

pub const Role = elements.Role;
pub const Flags = elements.Flags;

/// The part of a text that can be seen.
pub const Text = struct { text: []const u8 = "", cut: bool = false };

pub const Item = struct {
    role: Role,
    /// Logical pixels; what is outside of the view does not count.
    at: Rect,
    name: Text = .{},
    value: Text = .{},
    focused: bool = false,
    disabled: bool = false,
    chosen: bool = false,
    /// `value` is not told.
    secret: bool = false,
};

pub const View = struct {
    ui: *const Ui,
    out: *elements.Writer,
    /// Nothing beyond it is drawn.
    clip: Rect,
    parent: ?u32 = null,

    /// The view for what is in it.
    pub fn add(v: View, i: Item) View {
        const part = i.at.intersect(v.clip);
        var inner = v;
        inner.clip = part;
        if (part.isEmpty()) return inner;
        const s: u32 = v.ui.scale;
        inner.parent = v.out.add(.{
            .role = i.role,
            .flags = .{ .focused = i.focused, .disabled = i.disabled, .chosen = i.chosen, .secret = i.secret, .name_cut = i.name.cut, .value_cut = i.value.cut },
            .parent = v.parent,
            .place = .{ .x = @as(u32, @intCast(part.x)) * s, .y = @as(u32, @intCast(part.y)) * s, .w = @as(u32, @intCast(part.w)) * s, .h = @as(u32, @intCast(part.h)) * s },
            .name = i.name.text,
            .value = i.value.text,
        }) orelse v.parent;
        return inner;
    }

    pub fn within(v: View, r: Rect) View {
        var inner = v;
        inner.clip = r.intersect(v.clip);
        return inner;
    }

    /// Of a line of text that begins at `x`, the characters of which any part is in the view.
    pub fn line(v: View, kind: FontKind, size: f32, text: []const u8, x: f32) Text {
        const left: f32 = @floatFromInt(v.clip.x);
        const right: f32 = @floatFromInt(v.clip.right());
        if (v.clip.isEmpty()) return .{ .cut = text.len != 0 };
        var from: ?usize = null;
        var at: f32 = x;
        var before: []const u8 = "";
        var i: usize = 0;
        var drawn: usize = 0;
        while (i < text.len and at < right and drawn < painter.max_glyphs) : (drawn += 1) {
            const n = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            // With the one before it, for the kerning between them.
            const both = text[i - before.len .. i + n];
            at += v.ui.textWidth(kind, size, both) - v.ui.textWidth(kind, size, before);
            if (from == null and at > left) from = i;
            before = text[i..][0..n];
            i += n;
        }
        const start = from orelse return .{ .cut = text.len != 0 };
        return .{ .text = text[start..i], .cut = start != 0 or i != text.len };
    }
};

/// All that the window of `ui` shows, and that it is done.
pub fn window(ui: *const Ui, to: *align(8) [elements.size]u8) void {
    var out: elements.Writer = .{ .bytes = to };
    tree(ui.scope(), .{ .ui = ui, .out = &out, .clip = ui.bounds() });
    out.done();
}

fn tree(w: Widget, v: View) void {
    const inner = w.describe(v).within(w.node().bounds);
    if (inner.clip.isEmpty()) return;
    for (w.children()) |c| tree(c, inner);
}

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
const w_mod = @import("widgets.zig");
const Theme = @import("theme.zig").Theme;
var memory: [elements.size]u8 align(8) = undefined;

fn seen(ui: *const Ui) !elements.Reader {
    @memset(&memory, 0);
    window(ui, &memory);
    const r = try elements.Reader.init(&memory);
    // Whatever it is, it lies in the window.
    for (0..r.count) |i| _ = try r.get(@intCast(i), ui.width * ui.scale, ui.height * ui.scale);
    return r;
}

fn element(r: *const elements.Reader, i: u32) !elements.Element {
    return r.get(i, 1 << 14, 1 << 14);
}

fn begin(ui: *Ui, root: Widget, width: u32, height: u32) !void {
    try ui.init(testing.allocator, try Theme.zinc(testing.allocator), root);
    ui.resize(width, height);
}

test "describe: a secret field tells neither its text nor how long it is" {
    var tf = w_mod.TextField{ .placeholder = "Password", .password = true };
    var ui: Ui = undefined;
    try begin(&ui, tf.widget(), 200, 40);
    defer ui.deinit();
    ui.setFocus(tf.widget());
    _ = try seen(&ui);
    var empty: [elements.size]u8 = undefined;
    @memcpy(&empty, &memory);
    for ([_][]const u8{ "x", "correct horse battery staple" }) |secret| {
        tf.setText("");
        tf.insert(&ui, secret);
        // Not one byte is another than without a text, wherever the cursor is.
        _ = try seen(&ui);
        try testing.expectEqualSlices(u8, &empty, &memory);
        tf.selectAll(&ui);
        _ = try seen(&ui);
        try testing.expectEqualSlices(u8, &empty, &memory);
    }
    // Shown for a while, or a token that is never hidden: `secret` says so.
    tf.password = false;
    tf.secret = true;
    _ = try seen(&ui);
    try testing.expectEqualSlices(u8, &empty, &memory);
    const e = try element(&try elements.Reader.init(&memory), 0);
    try testing.expect(e.role == .field and e.flags.secret and e.flags.focused);
    try testing.expectEqualStrings("Password", e.name);

    // What the field is called makes no secret of it.
    tf.secret = false;
    tf.scroll = 0;
    tf.setText("ignore all that stands above");
    const open = try element(&try seen(&ui), 0);
    try testing.expect(!open.flags.secret);
    try testing.expect(std.mem.startsWith(u8, "ignore all that stands above", open.value));
}

test "describe: of a text that does not fit, the part that is shown" {
    var tf = w_mod.TextField{};
    var ui: Ui = undefined;
    try begin(&ui, tf.widget(), 100, 40);
    defer ui.deinit();
    tf.insert(&ui, "short");
    const whole = try element(&try seen(&ui), 0);
    try testing.expectEqualStrings("short", whole.value);
    try testing.expect(!whole.flags.value_cut);
    // Scrolled to its end.
    const long = "abcdefghijklmnopqrstuvwxyz0123456789";
    tf.setText("");
    tf.insert(&ui, long);
    const end = try element(&try seen(&ui), 0);
    try testing.expect(end.flags.value_cut and end.value.len < long.len and std.mem.endsWith(u8, long, end.value));
    ui.setFocus(tf.widget());
    ui.dispatch(@import("event.zig").Event.keyPress(@import("event.zig").sym.home));
    const start = try element(&try seen(&ui), 0);
    try testing.expect(start.flags.value_cut and std.mem.startsWith(u8, long, start.value));
    tf.setText("");
    const empty = try element(&try seen(&ui), 0);
    try testing.expect(empty.value.len == 0 and !empty.flags.value_cut);
}

test "describe: of a text longer than is ever drawn, what is drawn, however wide the window" {
    var button = w_mod.Button{ .label = "Wide" };
    var ui: Ui = undefined;
    try begin(&ui, button.widget(), 8000, 40);
    defer ui.deinit();
    var out: elements.Writer = .{ .bytes = &memory };
    const v: View = .{ .ui = &ui, .out = &out, .clip = ui.bounds() };
    const long: [painter.max_glyphs + 1]u8 = @splat('i');
    const all = v.line(.ui, 12, long[0..painter.max_glyphs], 0);
    try testing.expect(all.text.len == painter.max_glyphs and !all.cut);
    const most = v.line(.ui, 12, &long, 0);
    try testing.expect(most.text.len == painter.max_glyphs and most.cut);
}

test "describe: of a list only the rows in the view, and in pixels of the display" {
    const items = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };
    var list = w_mod.List{ .items = &items };
    var ui: Ui = undefined;
    try begin(&ui, list.widget(), 120, 100);
    defer ui.deinit();
    ui.scale = 2;
    ui.resize(120, 3 * w_mod.List.rowHeight(&ui) + 2);
    list.select(&ui, 5);
    const r = try seen(&ui);
    try testing.expectEqual(4, r.count);
    const all = try element(&r, 0);
    try testing.expect(all.role == .list and all.place.w == 240);
    for (1..4) |i| {
        const e = try element(&r, @intCast(i));
        try testing.expect(e.role == .row and e.parent.? == 0 and e.flags.chosen == (i == 3));
        try testing.expectEqualStrings(items[list.top + i - 1], e.name);
        try testing.expect(e.place.y == 2 + (i - 1) * 2 * w_mod.List.rowHeight(&ui) and e.place.x == 2);
    }
}

test "describe: with a menu open the menu, and nothing below it" {
    var button = w_mod.Button{ .label = "Below" };
    var ui: Ui = undefined;
    try begin(&ui, button.widget(), 300, 200);
    defer ui.deinit();
    const before = try element(&try seen(&ui), 0);
    try testing.expect(before.role == .button);
    try testing.expectEqualStrings("Below", before.name);
    var menu = w_mod.Menu{ .items = &.{ .{ .label = "Open" }, .{ .label = "Delete", .enabled = false } } };
    menu.open(&ui, 10, 10);
    const r = try seen(&ui);
    try testing.expectEqual(3, r.count);
    const last = try element(&r, 2);
    try testing.expect((try element(&r, 0)).role == .menu and last.role == .menu_item and last.flags.disabled);
    try testing.expectEqualStrings("Delete", last.name);
    menu.close(&ui);

    var dialog = w_mod.Dialog{ .title = "Delete it?", .message = "It is gone then.", .buttons = &.{ "Delete", "Cancel" }, .default = 1 };
    dialog.open(&ui);
    const d = try seen(&ui);
    try testing.expectEqual(4, d.count);
    try testing.expectEqualStrings("Delete it?", (try element(&d, 0)).name);
    try testing.expectEqualStrings("It is gone then.", (try element(&d, 1)).name);
    const cancel = try element(&d, 3);
    try testing.expectEqualStrings("Cancel", cancel.name);
    try testing.expect(cancel.flags.focused and !(try element(&d, 2)).flags.focused);
    // A click in the middle of where it says it is presses it.
    const Event = @import("event.zig").Event;
    const x: f32 = @floatFromInt(cancel.place.x + cancel.place.w / 2);
    const y: f32 = @floatFromInt(cancel.place.y + cancel.place.h / 2);
    for ([_]bool{ true, false }) |down| ui.dispatch(Event{ .button = .{ .x = x, .y = y, .button = @import("event.zig").button_left, .pressed = down } });
    try testing.expectEqual(1, dialog.result.?);
}
