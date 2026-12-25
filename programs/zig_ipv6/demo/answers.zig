//! `Host` as a filter, for tools/linux_diff.py: one frame in hexadecimal per line on standard
//! input, what the host answers on standard output, joined by spaces, "-" for nothing. "!" starts
//! over with a new host. Time stands still, and nothing listens on any port.

const std = @import("std");
const ipv6 = @import("zig_ipv6");

var host: ipv6.Host(.{}) = undefined;
const peer_mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0x99 };

fn start() !void {
    var now: u64 = 0;
    host.init(now, .{ .seed = @splat(1), .addresses = .{ .mac = .{ 2, 0, 0, 0, 0, 1 }, .dad_transmits = 0 } });
    if (!host.addAddress(now, try ipv6.Address.parse("2001:db8::1"), 64)) return error.Address;
    while (now < 20_000) : (now += 100) {
        while (host.poll(now)) |_| {}
        while (host.nextFrame()) |_| {}
    }
    host.neighbors.reachable_ms = std.math.maxInt(u32);
}

pub fn main(init: std.process.Init) !void {
    var in_buf: [1 << 16]u8 = undefined;
    var out_buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const w = &out.interface;
    const now = 20_000;
    try start();
    while (try in.interface.takeDelimiter('\n')) |line| {
        if (std.mem.eql(u8, line, "!")) {
            try start();
            continue;
        }
        var buf: [4096]u8 = undefined;
        const frame = try std.fmt.hexToBytes(&buf, line);
        for ([_][]const u8{ "2001:db8::99", "fe80::99" }) |text| {
            const a = try ipv6.Address.parse(text);
            _ = host.neighbors.learn(now, a, peer_mac);
            host.neighbors.confirm(now, a);
        }
        host.errors.tokens = 10;
        if (host.receive(now, frame)) |event| switch (event) {
            .datagram => |d| host.reject(now, d, .{ .unreachable_ = .port }),
            else => {},
        };
        var n: usize = 0;
        while (true) {
            const event = host.poll(now);
            const f = host.nextFrame() orelse if (event == null) break else continue;
            if (n != 0) try w.writeByte(' ');
            try w.print("{x}", .{f});
            n += 1;
        }
        if (n == 0) try w.writeByte('-');
        try w.writeByte('\n');
        try w.flush();
    }
}
