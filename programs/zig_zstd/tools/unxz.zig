//! Decode .xz files in pieces of some sizes and compare the results: `unxz FILE...`
//! prints one line for each, "ok SIZE CRC32 NAME" or the error. With `-o DIR` the first
//! result is written there.

const std = @import("std");
const zstd = @import("zstd");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var dir: ?std.Io.Dir = null;
    var i: usize = 1;
    if (args.len > 2 and std.mem.eql(u8, args[1], "-o")) {
        dir = try std.Io.Dir.cwd().openDir(init.io, args[2], .{});
        i = 3;
    }
    var bad: u8 = 0;
    for (args[i..]) |name| {
        const in = try std.Io.Dir.cwd().readFileAlloc(init.io, name, gpa, .limited(1 << 32));
        defer gpa.free(in);
        const base = std.fs.path.basename(name);
        const whole = decode(gpa, in, 1 << 20, 1 << 20);
        defer if (whole) |b| gpa.free(b) else |_| {};
        for ([_][2]usize{ .{ 1, 7 }, .{ 100, 1 }, .{ 4099, 65537 } }) |p| {
            if (in.len > 1 << 20 and p[0] < 1000) continue;
            const again = decode(gpa, in, p[0], p[1]);
            defer if (again) |b| gpa.free(b) else |_| {};
            const same = if (whole) |a| if (again) |b| std.mem.eql(u8, a, b) else |_| false else |a| if (again) |_| false else |b| a == b;
            if (!same) {
                std.debug.print("DIFFERENT in pieces of {d} and {d}: {s}\n", .{ p[0], p[1], base });
                bad = 1;
            }
        }
        if (whole) |b| {
            std.debug.print("ok {d} {x:0>8} {s}\n", .{ b.len, std.hash.Crc32.hash(b), base });
            if (dir) |d| try d.writeFile(init.io, .{ .sub_path = base, .data = b });
        } else |e| std.debug.print("{s} {s}\n", .{ @errorName(e), base });
    }
    return bad;
}

fn decode(gpa: std.mem.Allocator, in: []const u8, in_piece: usize, out_piece: usize) ![]u8 {
    var d: zstd.Xz = try .init(gpa, .{});
    defer d.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var at: usize = 0;
    while (true) {
        try out.ensureUnusedCapacity(gpa, out_piece);
        const s = try d.decode(in[at..][0..@min(in_piece, in.len - at)], out.unusedCapacitySlice()[0..out_piece]);
        at += s.in;
        out.items.len += s.out;
        if (s.in == 0 and s.out == 0 and !s.frame_end and at == in.len) break;
    }
    try d.finish();
    return out.toOwnedSlice(gpa);
}
