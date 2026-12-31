//! Applications as React and Svelte build them today (testdata/frameworks), loaded, clicked and
//! typed in through the commands.

const std = @import("std");
const testing = std.testing;
const run = @import("../agent/tests.zig").run;
const Scratch = @import("../agent/tests.zig").Scratch;
const core = @import("zbrowse_core");
const Engine = core.script_engine.Engine;

const folder = "testdata/frameworks/";

/// Do `steps` in an application, then look for `words` in its tree. A word after `!` must be absent.
fn act(comptime app: []const u8, comptime steps: []const [:0]const u8, words: []const []const u8) !void {
    const line = comptime blk: {
        var l: [3 + 2 * steps.len][:0]const u8 = undefined;
        l[0..3].* = .{ "tree", folder ++ app ++ "/dist", "--scripts" };
        for (steps, 0..) |s, i| l[3 + 2 * i ..][0..2].* = .{ "--do", s };
        break :blk l;
    };
    Engine.patience = 4;
    defer Engine.patience = 1;
    const r = try run(&line);
    defer r.deinit();
    for (words) |w| {
        const absent = w[0] == '!';
        if (r.has(if (absent) w[1..] else w) != absent) continue;
        std.debug.print("{s}: {s} {s}\nin:\n{s}\n", .{ app, if (absent) "there is" else "missing", w, r.text });
        return error.TestUnexpectedResult;
    }
    if (r.has("console error") or r.has("console warn") or r.has("not done")) {
        std.debug.print("{s} complained:\n{s}\n", .{ app, r.text });
        return error.TestUnexpectedResult;
    }
}

const spa = [_][]const u8{ "react", "svelte" };

test "state, effects, timers and measuring in built applications" {
    inline for (spa) |app| {
        try act(app, &.{}, &.{ "Counter", "Ticks: 3", "«Measured»", "!already" });
        try act(app, &.{ "click #more", "click #twice" }, &.{ "«3»", "That is 3 already." });
        try act(app, &.{ "click #twice", "click #twice", "click #less", "click #less" }, &.{ "«2»", "!already" });
    }
}

test "routes, stores and keyed lists in built applications" {
    inline for (spa) |app| {
        try act(app, &.{"click a[href='/tasks']"}, &.{ "Write the report", "Call the printer", "Book the room", "2 left", "!Counter</h1>" });
        try act(app, &.{ "click a[href='/tasks']", "click li[data-id='2'] span", "click #reverse", "click li[data-id='3'] input", "click li[data-id='1'] .remove" }, &.{ "Call the printer (1)", "1 left", "!Write the report" });
        try act(app, &.{ "click a[href='/tasks']", "click #broken" }, &.{"Could not load: HTTP 404"});
        try act(app, &.{ "click a[href='/about']", "click #theme" }, &.{ "Loaded on demand", "Light" });
        try act(app, &.{ "click a[href='/about']", "back" }, &.{ "Ticks", "!Loaded on demand" });
    }
}

test "forms with controlled inputs in built applications" {
    inline for (spa) |app| {
        try act(app, &.{ "click a[href='/form']", "click input[name='title']", "type ab" }, &.{ "At least three letters", "AB / work / small / calm", "2/40" });
        try act(app, &.{ "click a[href='/form']", "click input[name='title']", "type water plants", "click input[value='large']", "click input[name='urgent']", "click select", "pick 1" }, &.{"WATER PLANTS / home / large / urgent"});
        // The list is loaded on the first visit, and what was in it before is gone then.
        try act(app, &.{ "click a[href='/tasks']", "click a[href='/form']", "click input[name='title']", "type paint", "press Enter" }, &.{ "PAINT (work, small)", "«Tasks»" });
    }
}

test "pages rendered on a server and taken over by the client" {
    try act("react-ssr", &.{}, &.{ "Hydrated", "Bob & Co", "!From the server" });
    try act("react-ssr", &.{ "click input", "type e", "click li:first-child button" }, &.{ "Picked: eve", "Clear", "!Ada" });
    try act("sveltekit", &.{}, &.{ "Hydrated", "Hello world", "!From the server" });
    try act("sveltekit", &.{ "click #count", "click #count", "click input", "type !" }, &.{ "Clicked 2", "Hello world!" });
    try act("sveltekit", &.{ "click a[href='/notes']", "click #second" }, &.{ "Loaded as data by the client.", "All notes" });
}

/// The picture `zbrowse shot` makes of an application after `steps`, and one pixel of it.
const Picture = struct {
    image: core.image.Image,

    fn of(a: std.mem.Allocator, comptime app: []const u8, comptime steps: []const [:0]const u8) !Picture {
        const file = try (try Scratch.init(a)).at("app-" ++ app ++ ".png");
        const line = comptime blk: {
            var l: [3 + 2 * steps.len][:0]const u8 = undefined;
            l[0..3].* = .{ "shot", folder ++ app ++ "/dist", "--scripts" };
            for (steps, 0..) |s, i| l[3 + 2 * i ..][0..2].* = .{ "--do", s };
            break :blk l;
        };
        Engine.patience = 4;
        defer Engine.patience = 1;
        const r = try run(&(line ++ .{ "--out", file }));
        defer r.deinit();
        if (r.exit != .ok or !r.has("1280x800 px") or r.has("console error") or r.has("not done")) {
            std.debug.print("{s}:\n{s}\n", .{ app, r.text });
            return error.TestUnexpectedResult;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, a, .limited(16 << 20));
        return .{ .image = try core.decode.decode(a, bytes) };
    }

    fn at(p: *const Picture, x: usize, y: usize) u32 {
        const s = &p.image.surface;
        return s.pixels[y * s.stride + x];
    }
};

test "pictures of built applications: the colours of their sheets, and the same page from React and Svelte" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The two have the same markup and sheet, but nothing of their scripts in common.
    inline for (.{
        &[_][:0]const u8{},
        &[_][:0]const u8{ "click #more", "click #theme" },
        &[_][:0]const u8{ "click a[href='/tasks']", "click #reverse", "click li[data-id='3'] input" },
        &[_][:0]const u8{ "click a[href='/form']", "click input[name='title']", "type water plants", "click input[value='large']" },
    }, 0..) |steps, i| {
        const x = try Picture.of(a, "react", steps);
        const y = try Picture.of(a, "svelte", steps);
        try testing.expectEqualSlices(u32, x.image.surface.pixels, y.image.surface.pixels);
        // `:root` and `.app.dark`.
        try testing.expectEqual(@as(u32, 0xfff8fafc), x.at(5, 5));
        try testing.expectEqual(@as(u32, if (i == 1) 0xff1f2937 else 0xfff8fafc), x.at(640, 10));
    }
    // `.about` comes in a sheet of its own, loaded with the page's script.
    inline for (spa) |app| {
        const x = try Picture.of(a, app, &.{"click a[href='/about']"});
        try testing.expectEqual(@as(u32, 0xffdcfce7), x.at(960, 180));
    }
    inline for (.{ "react-ssr", "sveltekit" }) |app| {
        const x = try Picture.of(a, app, &.{});
        var inked: usize = 0;
        for (x.image.surface.pixels) |p| inked += @intFromBool(p != x.at(1270, 790));
        try testing.expect(inked > 500);
    }
}
