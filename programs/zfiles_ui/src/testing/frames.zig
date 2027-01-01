//! Golden frames of the window: a folder, the menu, the questions, a text, and the trash.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");
const Disk = @import("window.zig").Disk;
const sym = zui.event.sym;

const width = 720;
const height = 480;
const trash = "/home/alice/.local/share/Trash/files";
const alice = [_][]const u8{
    "/home|d",                                   "/home/alice|d",                     "/home/alice/Documents|d",
    "/home/alice/Pictures|d",                    "/home/alice/Projects|d",            "/home/alice/budget 2026.csv|f|18432",
    "/home/alice/caf\u{e9} men\u{fc}.txt|f|912", "/home/alice/holiday.jpg|f|3481600", "/home/alice/notes.txt|f|1204",
    "/home/alice/\x1b[31mred.txt|f|17",          "/home/alice/music|L",               "/home/alice/a rather long name for a file, longer than there is any room for in this window, as it happens.pdf|f|73400320",
    "/home/alice/Documents/notes.txt|f|80",      "/home/alice/report.pdf|f|245760",   "/home/alice/backup.tar|f|4831838208",
    trash ++ "|d",                               trash ++ "/old letter.txt|f|2210",   trash ++ "/drafts|d",
};

const far = "/home/alice/Projects/zigix-os/userspace/a folder with a long name/another one/tests";
const deep = [_][]const u8{ far ++ "|d", far ++ "/goldens|d", far ++ "/frames.zig|f|4120" };

/// What the test on a real system puts into a folder, to compare the window there with this.
const real = [_][]const u8{
    "/files-test|d",              "/files-test/inner|d",     "/files-test/\x1b[31mred.txt|f|4",
    "/files-test/big|f|33554432", "/files-test/one.txt|f|4", "/files-test/out|L",
    "/files-test/two.txt|f|6",
};

const What = enum { real, folder, menu, menu_folder, conflict, reading, trash, erase, naming, working, deep, folded, typing };

fn scene(comptime scale: u16, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return sceneIn(null, scale, what);
}

/// `theme`: chosen when all of it is there already.
fn sceneIn(comptime theme: ?[]const u8, comptime scale: u16, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var d: Disk = undefined;
            if (what == .real) try d.initIn(a, "/files-test", trash, &real) else if (what == .deep or what == .folded) try d.initIn(a, far, trash, &deep) else try d.initIn(a, "/home/alice", trash, &alice);
            defer d.deinit();
            d.win.ui.scale = scale;
            d.win.ui.theme.scale = scale;
            d.win.ui.resize(width, height);
            if (what != .real and what != .deep and what != .folded) {
                d.click(6, .{}, zui.event.button_left);
                d.click(8, .{ .shift = true }, zui.event.button_left);
            }
            switch (what) {
                .folder, .real, .deep => {},
                .folded => {
                    var it = d.win.address.buttons(&d.win.ui);
                    const b = it.next().?.r;
                    for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
                },
                .typing => d.ctrl('l'),
                .menu => d.click(7, .{}, zui.event.button_right),
                .menu_folder => d.click(1, .{}, zui.event.button_right),
                .conflict => {
                    d.typed("n");
                    d.ctrl('c');
                    d.press(sym.home);
                    d.press(sym.@"return");
                    d.ctrl('v');
                },
                .reading => {
                    d.text = "Things to do\n============\n\n1.\tWrite to M\u{e4}rta\n2.\tWater the plants\n\nThis line has a colour in it: \x1b[31mred\x1b[0m.\r\n";
                    d.typed("n");
                    d.press(sym.@"return");
                },
                .trash => try d.choose("Trash"),
                .erase => {
                    try d.choose("Trash");
                    d.press(sym.end);
                    d.press(sym.delete);
                },
                .naming => {
                    d.typed("n");
                    d.press(0xffbf);
                },
                .working => {
                    d.press(sym.delete);
                    d.win.begun(1);
                },
            }
            if (theme) |t| d.win.ui.setTheme(try zui.Theme.of(a, zui.theme.named(t).?));
            d.win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: a folder, its menu, the questions, a text and the trash" {
    const w = width;
    const h = height;
    const scenes = [_]harness.Scene{
        .{ .name = "folder@1x", .width = w, .height = h, .render = scene(1, .folder) },
        .{ .name = "folder@2x", .width = 2 * w, .height = 2 * h, .render = scene(2, .folder) },
        .{ .name = "real@1x", .width = w, .height = h, .render = scene(1, .real) },
        .{ .name = "menu@1x", .width = w, .height = h, .render = scene(1, .menu) },
        .{ .name = "menu-folder@1x", .width = w, .height = h, .render = scene(1, .menu_folder) },
        .{ .name = "conflict@1x", .width = w, .height = h, .render = scene(1, .conflict) },
        .{ .name = "reading@1x", .width = w, .height = h, .render = scene(1, .reading) },
        .{ .name = "trash@1x", .width = w, .height = h, .render = scene(1, .trash) },
        .{ .name = "erase@1x", .width = w, .height = h, .render = scene(1, .erase) },
        .{ .name = "naming@1x", .width = w, .height = h, .render = scene(1, .naming) },
        .{ .name = "deep@1x", .width = w, .height = h, .render = scene(1, .deep) },
        .{ .name = "folded@1x", .width = w, .height = h, .render = scene(1, .folded) },
        .{ .name = "typing@1x", .width = w, .height = h, .render = scene(1, .typing) },
        .{ .name = "menu-light@1x", .width = w, .height = h, .render = sceneIn("light", 1, .menu) },
        .{ .name = "erase-light@1x", .width = w, .height = h, .render = sceneIn("light", 1, .erase) },
        .{ .name = "working@1x", .width = w, .height = h, .render = scene(1, .working) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
