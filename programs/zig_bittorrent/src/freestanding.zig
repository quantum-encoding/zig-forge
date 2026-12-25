//! Calls every part of the core, so that `zig build freestanding` generates its code.

const std = @import("std");
const bt = @import("zig_bittorrent");

export fn zbt_check(memory: [*]u8, memory_len: usize, input: [*]const u8, input_len: usize) c_int {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    return run(fixed.allocator(), input[0..input_len]) catch -1;
}

fn run(a: std.mem.Allocator, input: []const u8) !c_int {
    var m = try bt.metainfo.parse(a, input);
    _ = try bt.metainfo.parseInfo(a, m.info);
    _ = m.check(0, input[0..m.pieceLength(0)]);
    if (m.v2 != null) try m.setLayer(&m.files[0].root.?, input);
    _ = m.layersComplete();
    _ = bt.merkle.proves(@splat(0), 0, input, &bt.merkle.zero);
    var w: std.Io.Writer = .fixed(try a.alloc(u8, 4096));
    try bt.magnet.write(&w, &m);
    _ = try bt.magnet.parse(a, w.buffered());
    var inputs = [_]bt.create.Input{.{ .path = "a", .length = input.len }};
    var c = try bt.create.Creator.init(a, &inputs, .{ .name = "a", .format = .hybrid });
    try c.write(input);
    try c.endFile();
    try c.finish(&w);
    try exchange(a, m, input);
    return @intCast(m.piece_count);
}

fn exchange(a: std.mem.Allocator, m: bt.Metainfo, input: []const u8) !void {
    var prng: std.Random.DefaultPrng = .init(input.len);
    var s: bt.swarm.Swarm = try .init(a, .{ .metainfo = m }, .{ .peer_id = @splat(0) }, prng.random());
    defer s.deinit();
    var have: std.DynamicBitSetUnmanaged = try .initEmpty(a, m.piece_count);
    var none: u8 = 0;
    try s.start(.{ .ctx = &none, .readFn = read, .writeFn = write }, &have, 0);
    const id = try s.add(false, bt.address.parse("10.0.0.1:1"), 0);
    try s.receive(id, input, 1);
    try s.sent(id, s.output(id).len, 2);
    try s.tick(3);
    while (s.nextEvent()) |_| {}
    try s.remove(id, 4);

    var mux: bt.utp.Mux = .{ .gpa = a, .random = prng.random(), .max_sockets = 4 };
    defer mux.deinit();
    const u = try mux.connect(bt.address.parse("10.0.0.1:1").?, 0);
    _ = try mux.receive(u.to, input, 1);
    _ = try u.send(a, input);
    _ = try mux.flush(.{ .ctx = &none, .sendFn = drop }, 2);
    _ = mux.accepted();
    mux.release(u, 3);
    mux.sweep();

    const sink: bt.utp.Sink = .{ .ctx = &none, .sendFn = drop };
    var d: bt.dht.Dht = .init(a, null, .{}, prng.random(), 0);
    defer d.deinit();
    try d.addStart(u.to);
    try d.receive(u.to, input, sink, 1);
    const item: bt.dht.Item = .{ .value = "1:x" };
    _ = d.putItem(&item) catch 0;
    _ = d.findPeers(@splat(0), 1) catch 0;
    try d.tick(sink, 2);
    while (d.nextEvent()) |_| {}
}

fn drop(_: *anyopaque, _: bt.address.Address, _: []const u8) bool {
    return true;
}

fn read(_: *anyopaque, _: u32, _: u32, out: []u8) error{StorageFailed}!void {
    @memset(out, 0);
}
fn write(_: *anyopaque, _: u32, _: []const u8) error{StorageFailed}!void {}

pub const panic = std.debug.no_panic;
