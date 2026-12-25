//! Root of the freestanding compile check: calls the whole core from an exported function.

const std = @import("std");
const mdns = @import("root.zig");

export fn mdns_check(memory: [*]u8, size: usize, bytes: [*]const u8, len: usize, now: i64, seed: u64, out: *[1452]u8) i64 {
    return run(memory[0..size], bytes[0..len], now, seed, out) catch -1;
}

fn run(memory: []u8, bytes: []const u8, now: i64, seed: u64, out: []u8) !i64 {
    var fba: std.heap.FixedBufferAllocator = .init(memory);
    var prng: std.Random.DefaultPrng = .init(seed);
    var e = try mdns.Engine.init(fba.allocator(), prng.random(), .{ .payload = out.len });
    defer e.deinit();
    try e.setHost(now, "host", &.{.{ .address = .{ .ip4 = .{ 192, 0, 2, 1 } }, .prefix = 24 }});
    e.setElsewhere(&.{.{ .ip6 = @splat(1) }});
    const t = try mdns.ServiceType.parse("_http._tcp");
    var data: [64]u8 = undefined;
    const owner = try e.offer(now, .{ .instance = "x", .type = t, .port = 80, .txt = try mdns.txt.build(&data, &.{"a=b"}) });
    try e.updateTxt(now, owner, "\x00");
    const q = try e.ask(now, try mdns.name.parse("_http._tcp.local"), .PTR);
    e.receive(now, .{ .source = .{ .ip4 = .{ 192, 0, 2, 2 } }, .source_port = 5353, .multicast = true, .hops = 255, .bytes = bytes });
    while (e.poll(now, out)) |_| {}
    while (e.nextEvent(now)) |event| switch (event) {
        .added => |r| {
            var w: std.Io.Writer = .fixed(out);
            try mdns.name.print(&w, r.name);
            if (mdns.message.Srv.parse(r.rdata)) |s| if (s.port == 0) e.reconfirm(now, r.name, r.type);
            _ = mdns.txt.get(r.rdata, "a");
        },
        else => {},
    };
    var it = e.answers(mdns.name.service_types, .PTR);
    _ = it.next();
    e.stop(q);
    e.restart(now);
    e.withdraw(owner);
    e.withdrawAll();
    return e.nextWake() orelse 0;
}
