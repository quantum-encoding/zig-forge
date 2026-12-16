//! Root for the freestanding compile check (`zig build freestanding`): a window with every
//! widget is built, driven and painted from an exported function, so the toolkit's code (and the
//! zraster, zfont and zig_toml code it uses) is generated for x86_64-freestanding and
//! aarch64-freestanding.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const w = zui.widgets;

const Args = struct {
    alloc: std.mem.Allocator,
    surface: zr.Surface,
    theme_text: []const u8,
    event: zui.Event,
    x: i32,
    y: i32,
};

export fn zui_freestanding_check(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    const theme = zui.Theme.parse(a.alloc, a.theme_text, null) catch return;
    var label = w.Label{ .text = "label" };
    var button = w.Button{ .label = "button" };
    var field = w.TextField{ .password = true };
    var list = w.List{ .items = &.{ "a", "b" } };
    var col_label = w.Label{ .text = "row" };
    const col_kids = [_]zui.Widget{col_label.widget()};
    var column = w.Box{ .kids = &col_kids };
    var scroller = w.ScrollView{ .child = column.widget() };
    const kids = [_]zui.Widget{ label.widget(), button.widget(), field.widget(), list.widget(), scroller.widget() };
    var root = w.Box{ .kids = &kids, .constraints = &.{ .{ .fixed = 20 }, .{ .percent = 10 }, .{ .flex = 1 } } };
    var ui: zui.Ui = undefined;
    ui.init(a.alloc, theme, root.widget()) catch return;
    defer ui.deinit();
    ui.resize(@intCast(@max(1, a.x)), @intCast(@max(1, a.y)));
    ui.dispatch(a.event);
    var menu = w.Menu{ .items = &.{.{ .label = "m" }} };
    menu.open(&ui, a.x, a.y);
    var dialog = w.Dialog{ .title = "t", .message = "m", .buttons = &.{"ok"} };
    dialog.open(&ui);
    ui.dispatch(a.event);
    _ = ui.paint(a.surface);
    ui.paintAll(a.surface);
    field.setText("x");
    label.setText("y");
}
