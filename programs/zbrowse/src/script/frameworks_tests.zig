//! Applications as React and Svelte build them today (testdata/frameworks), loaded, clicked and
//! typed in through the commands.

const std = @import("std");
const testing = std.testing;
const run = @import("../agent/tests.zig").run;
const Engine = @import("zbrowse_core").script_engine.Engine;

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
