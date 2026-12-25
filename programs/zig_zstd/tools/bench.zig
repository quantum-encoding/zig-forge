//! Times decoding, the best of a few rounds: bench FILE.zst FILE.xz...

const std = @import("std");
const zstd = @import("zstd");

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var d: zstd.Decoder = try .init(gpa, .{ .window_max = 1 << 31 });
    for (args[1..]) |name| {
        if (std.mem.endsWith(u8, name, ".xz")) {
            try xz(gpa, io, name);
            continue;
        }
        const data = try std.Io.Dir.cwd().readFileAlloc(io, name, gpa, .unlimited);
        const want = try zstd.decompressAlloc(gpa, data, 1 << 32, .{ .window_max = 1 << 31 });
        const out = try gpa.alloc(u8, want.len);
        var whole: i96 = std.math.maxInt(i96);
        var pieces = whole;
        const start = now(io);
        while (now(io) - start < 1500 * std.time.ns_per_ms) {
            const a = now(io);
            _ = try d.decodeAll(data, out);
            whole = @min(whole, now(io) - a);
            const b = now(io);
            d.reset();
            var from: usize = 0;
            var total: usize = 0;
            while (from < data.len or !d.idle()) {
                const s = try d.decode(data[from..@min(data.len, from + 128 * 1024)], out[0..@min(out.len, 128 * 1024)]);
                from += s.in;
                total += s.out;
            }
            if (total != want.len) return error.Different;
            pieces = @min(pieces, now(io) - b);
        }
        std.debug.print("{s}: {d} -> {d}, {d} MB/s whole, {d} MB/s in pieces\n", .{ std.fs.path.basename(name), data.len, want.len, rate(want.len, whole), rate(want.len, pieces) });
        gpa.free(want);
        gpa.free(out);
        gpa.free(data);
    }
}

fn xz(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, name, gpa, .unlimited);
    defer gpa.free(data);
    const out = try gpa.alloc(u8, 1 << 17);
    defer gpa.free(out);
    var d: zstd.Xz = try .init(gpa, .{});
    defer d.deinit();
    var best: i96 = std.math.maxInt(i96);
    var total: usize = 0;
    for (0..3) |_| {
        const a = now(io);
        d.reset();
        total = 0;
        var from: usize = 0;
        while (true) {
            const s = try d.decode(data[from..], out);
            from += s.in;
            total += s.out;
            if (s.in == 0 and s.out == 0 and !s.frame_end) break;
        }
        try d.finish();
        best = @min(best, now(io) - a);
    }
    std.debug.print("{s}: {d} -> {d}, {d} MB/s\n", .{ std.fs.path.basename(name), data.len, total, rate(total, best) });
}

fn rate(n: usize, ns: i96) u64 {
    return @intCast(@divTrunc(@as(i96, @intCast(n)) * 1000, ns));
}
