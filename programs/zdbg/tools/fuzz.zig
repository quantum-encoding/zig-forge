//! Damages files and reads them, until the time is up: fuzz SECONDS SEED FILE...
//!
//! Every file and allocation lies against an unreadable page. A crash prints the seed of its
//! round, which `fuzz 0 SEED FILE...` repeats. A round over the time limit is reported too.

const std = @import("std");
const exercise = @import("exercise");
const guard = @import("guard");

fn now() i64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(i64, t.sec) * 1000 + @divTrunc(t.nsec, 1_000_000);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var seed = try std.fmt.parseInt(u64, args[2], 10);
    var files: std.ArrayList([]const u8) = .empty;
    for (args[3..]) |a| try files.append(arena, try std.Io.Dir.cwd().readFileAlloc(init.io, a, arena, .unlimited));
    const start = now();
    var rounds: u64 = 0;
    var slowest: i64 = 0;
    var said = start;
    while (true) {
        const began = now();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        current = seed;
        const whole = files.items[random.uintLessThan(usize, files.items.len)];
        const file = try guard.Place.end.allocator().dupe(u8, whole);
        defer guard.Place.end.allocator().free(file);
        const hurt = exercise.damage(file, random);
        // The end of what is left lies against the page, also when it was cut.
        std.mem.copyBackwards(u8, file[file.len - hurt.len ..], hurt);
        try exercise.all(std.heap.c_allocator, file[file.len - hurt.len ..], null, random);
        rounds += 1;
        const took = now() - began;
        if (took > slowest) {
            slowest = took;
            if (took > 1000) std.debug.print("seed {d}: {d} ms\n", .{ seed, took });
        }
        seed +%= 1;
        if (now() - said > 10_000) {
            said = now();
            std.debug.print("{d} rounds, slowest {d} ms\n", .{ rounds, slowest });
        }
        if (now() - start >= seconds * 1000) break;
    }
    std.debug.print("{d} rounds, slowest {d} ms, next seed {d}\n", .{ rounds, slowest, seed });
    return 0;
}

var current: u64 = 0;

pub const panic = std.debug.FullPanic(struct {
    fn f(message: []const u8, at: ?usize) noreturn {
        std.debug.print("seed {d}\n", .{current});
        std.debug.defaultPanic(message, at);
    }
}.f);
