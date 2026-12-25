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
    return @intCast(m.piece_count);
}

pub const panic = std.debug.no_panic;
