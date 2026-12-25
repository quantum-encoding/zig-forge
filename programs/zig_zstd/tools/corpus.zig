//! Decodes files and compares them with the originals, in three ways each:
//!   corpus DIR_OF_ZST DIR_OF_ORIGINALS   (z000001.zst and z000001, as decodecorpus writes)

const std = @import("std");
const zstd = @import("zstd");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var a = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    var b = try std.Io.Dir.cwd().openDir(io, args[2], .{});
    var it = a.iterate();
    var good: usize = 0;
    var bad: usize = 0;
    var bytes: u64 = 0;
    var d: zstd.Decoder = try .init(gpa, .{ .window_max = 1 << 31 });
    defer d.deinit();
    while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".zst")) continue;
        const data = try a.readFileAlloc(io, e.name, gpa, .unlimited);
        defer gpa.free(data);
        const want = try b.readFileAlloc(io, e.name[0 .. e.name.len - 4], gpa, .unlimited);
        defer gpa.free(want);
        if (check(gpa, &d, data, want)) {
            good += 1;
            bytes += want.len;
        } else |err| {
            bad += 1;
            std.debug.print("{s}: {t}\n", .{ e.name, err });
        }
    }
    std.debug.print("good: {d} ({d} bytes), bad: {d}\n", .{ good, bytes, bad });
    if (bad != 0 or good == 0) std.process.exit(1);
}

fn check(gpa: std.mem.Allocator, d: *zstd.Decoder, data: []const u8, want: []const u8) !void {
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    if (try d.decodeAll(data, out) != want.len) return error.Length;
    if (!std.mem.eql(u8, out, want)) return error.Different;
    var prng: std.Random.DefaultPrng = .init(data.len);
    inline for (.{ 200_000, 3000 }) |most| {
        d.reset();
        var from: usize = 0;
        var at: usize = 0;
        while (true) {
            const n = @min(data.len - from, prng.random().uintAtMost(usize, most));
            const s = try d.decode(data[from..][0..n], out[at..][0..@min(want.len - at, prng.random().uintAtMost(usize, most))]);
            if (!std.mem.eql(u8, out[at..][0..s.out], want[at..][0..s.out])) return error.Different;
            from += s.in;
            at += s.out;
            if (from == data.len and at == want.len and d.idle()) break;
        }
        try d.finish();
    }
}
