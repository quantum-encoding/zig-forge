//! Compile check: the whole decoding path without an operating system.

const std = @import("std");
const zv = @import("root.zig");

pub const panic = std.debug.no_panic;

var heap: [1 << 16]u8 = undefined;

export fn zig_video_probe(data: [*]const u8, len: usize) usize {
    var fba = std.heap.FixedBufferAllocator.init(&heap);
    var demux = zv.container.Demuxer.init(data[0..len]) catch return 0;
    var dec = zv.Decoder.init(fba.allocator(), .{});
    defer dec.deinit();
    var n: usize = 0;
    while (demux.next() catch null) |p| {
        switch (p.format) {
            .low_overhead => dec.decode(p.data) catch continue,
            .annex_b => dec.decodeAnnexB(p.data) catch continue,
        }
        while (dec.next() catch null) |pic| n += pic.width;
    }
    return n;
}
