//! `fs-fuzz fat|exfat|squashfs|iso FIRST COUNT`: hostile cases from seed FIRST on.

const std = @import("std");
const inner = @import("inner");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const first = try std.fmt.parseInt(u64, args[2], 10);
    const count = try std.fmt.parseInt(u64, args[3], 10);
    if (std.mem.eql(u8, args[1], "squashfs")) return images(inner.squashfs_hostile, inner.squashfs_images, init, first, count);
    if (std.mem.eql(u8, args[1], "iso")) return images(inner.iso_hostile, inner.iso_images, init, first, count);
    return if (std.mem.eql(u8, args[1], "exfat")) run(inner.exfat, init.gpa, first, count) else run(inner.fat, init.gpa, first, count);
}

fn images(comptime H: type, list: []const H.Image, init: std.process.Init, first: u64, count: u64) !u8 {
    var failures: u64 = 0;
    for (first..first + count) |seed| {
        const start = std.Io.Clock.awake.now(init.io).toMilliseconds();
        H.one(init.gpa, list, seed) catch |e| {
            std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
            failures += 1;
        };
        // A small image must not keep its reader busy.
        const took = std.Io.Clock.awake.now(init.io).toMilliseconds() - start;
        if (took > 1000) std.debug.print("seed {d} took {d} ms\n", .{ seed, took });
    }
    std.debug.print("{d} failures\n", .{failures});
    return @intFromBool(failures != 0);
}

fn run(comptime Fs: type, gpa: std.mem.Allocator, first: u64, count: u64) !u8 {
    const H = inner.hostile.Hostile(Fs);
    var failures: u64 = 0;
    var stats: H.Stats = .{};
    for (0..H.kinds.len) |k| {
        const clean = try H.image(gpa, k);
        defer gpa.free(clean);
        for (first..first + count) |seed| H.case(gpa, clean, seed, &stats) catch |e| {
            std.debug.print("{s}\n", .{@errorName(e)});
            failures += 1;
        };
    }
    std.debug.print("{d} failures; {any}\n", .{ failures, stats });
    return @intFromBool(failures != 0);
}
