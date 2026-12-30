//! What tools/wpt.zig opens each of its pages with: `zbrowse tree --scripts`, but for one rule. A page
//! may ask another port of this computer, which is where the tests have their second origin. No
//! switch of the browser does that, and this program is only ever built for the tests.
//!
//!     wpt-page <address>

const std = @import("std");
const core = @import("zbrowse_core");
const Session = @import("agent/session.zig").Session;
const command = @import("script/command.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    // What the page waits for, and other programs beside it, do not bring its tests nearer their end.
    command.clock = .cpu_process;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    const fonts = try core.text.Fonts.init(gpa);
    defer fonts.deinit();
    const s = try Session.open(gpa, init.io, fonts, args[1]);
    defer s.deinit();
    const options: core.page.Options = .{ .width = 1280, .height = 800 };
    s.scripts = options;
    s.rules.fetch_other_local_ports = true;
    const l = try s.load(s.address);
    defer s.close(l.page);
    // The slow tests give up after 40 seconds of the page's time.
    if (s.live) |live| {
        live.ahead_ms = 45_000;
        // Some need five seconds of a fast processor, and more than twenty of a slow one. What a test
        // does comes after its first file, and that has not come yet.
        live.engine.task_ms *= 10;
        if (live.engine.total_limit) |*t| t.* *= 10;
    }
    try s.layout(l.page, options);

    var buffer: [64 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    var j: std.json.Stringify = .{ .writer = &out.interface };
    try j.beginObject();
    try command.reportJson(&j, init.arena.allocator(), s.live);
    try j.endObject();
    try out.interface.flush();
}
