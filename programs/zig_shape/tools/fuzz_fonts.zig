//! Shape random text with damaged copies of real fonts until the time is up.
//!
//!     zig build fuzz-fonts -- <seconds> <seed> <font.ttf>...
//!
//! Damage goes into the tables shaping reads: bytes, words set to the values that break things,
//! table offsets and lengths, truncation, tables of one font spliced into another. Built with
//! safety checks, so an overflow, a bad index or a leak stops the run and prints the seed of
//! the case. A run that takes longer than a second is reported too.
const std = @import("std");
const hostile = @import("hostile");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: fuzz-fonts <seconds> <seed> <font.ttf>...\n", .{});
        std.process.exit(2);
    }
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var seed = try std.fmt.parseInt(u64, args[2], 10);
    var fonts: std.ArrayList([]const u8) = .empty;
    for (args[3..]) |p| try fonts.append(init.arena.allocator(), try std.Io.Dir.cwd().readFileAlloc(io, p, init.arena.allocator(), .limited(32 << 20)));
    const start = std.Io.Clock.awake.now(io);
    var cases: usize = 0;
    var slowest: i64 = 0;
    while (true) {
        const before = std.Io.Clock.awake.now(io);
        if (start.durationTo(before).toSeconds() >= seconds) break;
        hostile.case(init.gpa, seed, fonts.items) catch |e| {
            std.debug.print("seed {d}: {t}\n", .{ seed, e });
            return e;
        };
        const ms = before.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        if (ms > slowest) {
            slowest = ms;
            std.debug.print("seed {d}: {d} ms\n", .{ seed, ms });
        }
        seed +%= 1;
        cases += 1;
    }
    std.debug.print("{d} cases, slowest {d} ms\n", .{ cases, slowest });
}
