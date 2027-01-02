//! Golden frames of the window.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");
const Desk = @import("desk.zig").Desk;
const home = @import("desk.zig").home;
const sym = zui.event.sym;

const width = 720;
const height = 520;

const text =
    "Things to do\n============\n\n1.\tWrite to M\u{e4}rta, caf\u{e9} at 10:30\n2.\tWater the plants \u{2014} all of them\n\n" ++
    "This paragraph is longer than the window is wide, so it goes on in the next row, and in the one after that, with its words kept whole as far as they fit.\n\n" ++
    "A colour: \x1b[31mred\x1b[0m. Turned round: \u{202e}abc\u{202c}. Put together: e\u{301} a\u{308}. Wide: \u{6f22}\u{5b57}.\n" ++
    "\n{\n    \"name\": \"value\",\n    \"list\": [1, 2, 3]\n}\n";

const What = enum { text, selected, name, long, sideways, menu, actions, find, replace, place, close, theirs, restore, read_only, new, small, refused };

fn scene(comptime scale: u16, comptime theme: []const u8, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var d: Desk = undefined;
            try d.init(a);
            defer d.deinit();
            d.win.ui.scale = scale;
            d.win.ui.theme.scale = scale;
            d.win.ui.resize(width, height);
            const path = home ++ "/Documents/things to do.txt";
            try d.put(path, text);
            try d.put(home ++ "/Documents", "");
            if (what == .long or what == .sideways) {
                var out: std.ArrayList(u8) = .empty;
                for (1..1200) |i| try out.print(d.arena.allocator(), "{d} bottles on the wall, {d} bottles on the wall; if one of them should happen to fall, there are {d} bottles on the wall\n", .{ i, i, i -| 1 });
                try d.rewrite(path, out.items);
            }
            if (what == .read_only) d.fs.fail_at = d.fs.ops;
            if (what != .new and what != .name) d.win.open(if (what == .refused) home else path);
            switch (what) {
                .text, .new, .read_only, .refused => {},
                .selected => {
                    for (0..3) |_| d.press(sym.down);
                    for (0..5) |_| d.shift(sym.down);
                    d.key(sym.right, .{ .shift = true, .ctrl = true }, "");
                },
                .long => {
                    d.win.area.numbers = true;
                    d.win.area.relaid();
                    d.win.area.goTo(600);
                    d.typed("typed here ");
                },
                .sideways => {
                    try d.choose("Don't wrap");
                    d.press(sym.end);
                },
                .menu => {
                    const at = d.cell(3, 4);
                    d.click(at[0], at[1]);
                    d.ms += 100;
                    d.click(at[0], at[1]);
                    d.mouse(at[0], at[1], zui.event.button_right, true, .{});
                },
                .actions => d.on(&d.win.actions.node),
                .find => {
                    d.ctrl('f');
                    d.typed("plant");
                },
                .replace => {
                    d.ctrl('r');
                    d.typed("plant");
                    d.win.with.setText("flower");
                },
                .place => {
                    d.ctrl('n');
                    d.ctrlShift('S');
                },
                .name => {
                    d.typed("A letter\n");
                    d.ctrl('s');
                    d.typed("letter");
                },
                .close => {
                    d.typed("x");
                    d.close();
                },
                .theirs => {
                    d.typed("x");
                    try d.rewrite(path, "theirs\n");
                    d.ctrl('s');
                },
                .restore => {
                    d.typed("x");
                    d.wait(6000);
                    try d.die(a);
                    d.win.ui.scale = scale;
                    d.win.ui.theme.scale = scale;
                    d.win.ui.resize(width, height);
                    d.win.open(path);
                },
                .small => for (0..3) |_| try d.choose("Larger"),
            }
            d.win.ui.setTheme(try zui.Theme.of(a, zui.theme.named(theme).?));
            d.win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: a text, its menus, and the questions" {
    const S = harness.Scene;
    const w = width;
    const h = height;
    const scenes = [_]S{
        .{ .name = "text@1x", .width = w, .height = h, .render = scene(1, "dark", .text) },
        .{ .name = "text@2x", .width = 2 * w, .height = 2 * h, .render = scene(2, "dark", .text) },
        .{ .name = "selected-light@1x", .width = w, .height = h, .render = scene(1, "light", .selected) },
        .{ .name = "long@1x", .width = w, .height = h, .render = scene(1, "dark", .long) },
        .{ .name = "sideways-light@1x", .width = w, .height = h, .render = scene(1, "light", .sideways) },
        .{ .name = "menu@1x", .width = w, .height = h, .render = scene(1, "dark", .menu) },
        .{ .name = "actions-light@1x", .width = w, .height = h, .render = scene(1, "light", .actions) },
        .{ .name = "find@1x", .width = w, .height = h, .render = scene(1, "dark", .find) },
        .{ .name = "replace-light@1x", .width = w, .height = h, .render = scene(1, "light", .replace) },
        .{ .name = "place@1x", .width = w, .height = h, .render = scene(1, "dark", .place) },
        .{ .name = "name@1x", .width = w, .height = h, .render = scene(1, "dark", .name) },
        .{ .name = "close@1x", .width = w, .height = h, .render = scene(1, "dark", .close) },
        .{ .name = "theirs-light@1x", .width = w, .height = h, .render = scene(1, "light", .theirs) },
        .{ .name = "restore@1x", .width = w, .height = h, .render = scene(1, "dark", .restore) },
        .{ .name = "read-only@1x", .width = w, .height = h, .render = scene(1, "dark", .read_only) },
        .{ .name = "refused@1x", .width = w, .height = h, .render = scene(1, "dark", .refused) },
        .{ .name = "new@1x", .width = w, .height = h, .render = scene(1, "dark", .new) },
        .{ .name = "larger@1x", .width = w, .height = h, .render = scene(1, "dark", .small) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
