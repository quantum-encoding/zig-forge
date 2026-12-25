//! Decode one file without looking at its checksums, in a build whose error trace shows
//! the check that refused it: for pick_damaged.py.

const std = @import("std");
const zstd = @import("zstd");

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const in = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], gpa, .unlimited);
    const out = try gpa.alloc(u8, 1 << 24);
    if (std.mem.startsWith(u8, in, "\xfd7zXZ\x00")) {
        var d: zstd.Xz = try .init(gpa, .{ .checksum = .ignore });
        var at: usize = 0;
        while (true) {
            const s = try d.decode(in[at..], out);
            at += s.in;
            if (s.in == 0 and s.out == 0 and !s.frame_end) break;
        }
        return d.finish();
    }
    var d: zstd.Decoder = try .init(gpa, .{ .checksum = .ignore, .window_max = 1 << 23 });
    if (args.len > 2) {
        _ = try d.decodeAll(in, out);
        return;
    }
    var at: usize = 0;
    while (true) {
        const s = try d.decode(in[at..], out);
        at += s.in;
        if (s.in == 0 and s.out == 0 and !s.frame_end) break;
    }
    try d.finish();
}
