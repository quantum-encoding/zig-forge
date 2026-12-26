//! Our client under test: echo-client URL [CASES AGENT] sends back what it gets. With CASES it
//! goes through Autobahn's fuzzingserver, whose URL it then is.

const std = @import("std");
const ws = @import("websocket");

fn echo(gpa: std.mem.Allocator, url: []const u8) !void {
    var c: ws.Client = try .init(gpa);
    defer c.deinit();
    c.max_message_size = 64 << 20;
    try c.connect(url);
    while (try c.receive()) |got| {
        var m = got;
        defer m.deinit();
        if (m.isText()) try c.sendText(m.payload) else if (m.isBinary()) try c.sendBinary(m.payload);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) return echo(init.gpa, args[1]);
    var buf: [200]u8 = undefined;
    for (1..try std.fmt.parseInt(usize, args[2], 10) + 1) |n| {
        echo(init.gpa, try std.fmt.bufPrint(&buf, "{s}/runCase?case={d}&agent={s}", .{ args[1], n, args[3] })) catch {};
    }
    try echo(init.gpa, try std.fmt.bufPrint(&buf, "{s}/updateReports?agent={s}", .{ args[1], args[3] }));
}
