//! A made-up machine, for tests and for looking at the pages without one.

const std = @import("std");
const data = @import("zmonitor_data");
const Sample = data.sample.Sample;

pub const Kind = enum { full, uncounted };

/// `second` after `second` on a machine with `cpus` CPUs.
pub fn sample(a: std.mem.Allocator, cpus: usize, second: u64, kind: Kind) !Sample {
    var s: Sample = .{ .arena = .init(a) };
    errdefer s.arena.deinit();
    s.at = second * std.time.ns_per_s;
    s.uptime = second;
    s.memory = .{ .total = 16_000_000_000, .free = 9_000_000_000 - second * 11_000_000 % 3_000_000_000 };
    s.disk = .{ .total = 500_000_000_000, .free = 380_000_000_000 };
    s.cache = 2_100_000_000;
    const programs = [_]struct { []const u8, u32, []const u8, u64, u64 }{
        .{ "build", 412, "tester", 94, 910 }, .{ "zcomp", 88, "tester", 21, 140 },      .{ "bell\x07\x1b[31m", 90, "tester", 3, 12 },
        .{ "init", 1, "root", 0, 2 },         .{ "zigix-monitor", 77, "tester", 1, 5 }, .{ "\u{6f22}\u{5b57} names", 500, "nobody", 2, 40 },
    };
    for (programs) |p| try s.add(.{ .pid = p[1], .started = 1, .name = p[0], .uid = 1, .owner = p[2], .ticks = if (kind == .full) p[3] * second else 0, .resident = p[4] * 1_000_000, .virtual = p[4] * 4_000_000 });
    for (0..40) |i| {
        var n: [16]u8 = undefined;
        try s.add(.{ .pid = @intCast(1000 + i), .started = 2, .name = try std.fmt.bufPrint(&n, "worker{d}", .{i}), .uid = 2, .owner = "root", .resident = 1_000_000 + i });
    }
    if (kind == .uncounted) return s;

    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    try w.print("cpu {d} 0 0 {d}\n", .{ sum(cpus, second), cpus * 100 * second -| sum(cpus, second) });
    for (0..cpus) |i| try w.print("cpu{d} {d} 0 0 {d}\n", .{ i, ticks(i, second), 100 * second - ticks(i, second) });
    try s.addStat(text.written());
    text.clearRetainingCapacity();
    try w.print("at_ns {d}\nqueue 3\n", .{second * std.time.ns_per_s});
    for (0..cpus) |i| try w.print("cpu{d}.lock_wait_ns {d}\ncpu{d}.khz 3400000\ncpu{d}.celsius {d}\n", .{ i, ticks(i, second) * 2_500_000, i, i, 48 + (i * 7 + second / 9) % 14 });
    try s.addVitals(text.written());
    try s.addDisks(try std.fmt.bufPrint(try s.arena.allocator().alloc(u8, 512), " 259 0 nvme0n1 {d} 0 {d} 1 {d} 0 {d} 1 0 {d} 1\n 8 0 sda {d} 0 {d} 1 9 0 9 1 0 9 1\n", .{ second * 40, wave(second, 1) * 900, second * 9, wave(second, 3) * 400, second * 310, second, second * 30 }));
    try s.addCards(try std.fmt.bufPrint(try s.arena.allocator().alloc(u8, 256), "  eth0: {d} {d} 0 2 0 0 0 0 {d} {d} 0 0 0 0 0 0\n", .{ wave(second, 2) * 7000, second * 600, wave(second, 5) * 2100, second * 220 }));
    return s;
}

/// A count that grows by 0 to 100 each second, now fast and now slowly.
fn wave(second: u64, seed: u64) u64 {
    var n: u64 = 0;
    for (0..second) |t| n += (t * (3 + seed) + seed * 29) % 40 + if ((t / (7 + seed) + seed) % 3 == 0) @as(u64, 55) else 0;
    return n;
}
fn ticks(cpu: usize, second: u64) u64 {
    return wave(second, cpu);
}
fn sum(cpus: usize, second: u64) u64 {
    var n: u64 = 0;
    for (0..cpus) |i| n += ticks(i, second);
    return n;
}
