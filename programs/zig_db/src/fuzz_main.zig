//! `zig-db-fuzz [--seed N] [--seeds K] [--ops M] [--multi 1]`: the crash-recovery fuzzer
//! as a program (`--multi 1`: simulated processes sharing one file, SPEC §12), for soak runs and the mutation tests. Exit 0 = every seed green, 1 = a seed
//! failed (its reproducing seed is printed), 2 = usage.

const std = @import("std");
const fuzz_db = @import("fuzz_db.zig");
const fuzz = @import("fuzz.zig");
const fuzz_multi = @import("fuzz_multi.zig");
const clock = @import("clock.zig");
const mutation = @import("mutation.zig");

var last_print: u64 = 0;
var start_ns: u64 = 0;
var seed_now: u64 = 0;
var done_ops: u64 = 0;

fn progress(_: ?*anyopaque, s: *const fuzz.Stats) void {
    const now = clock.nowNs();
    if (now - last_print < 5 * std.time.ns_per_s) return;
    last_print = now;
    std.debug.print("[{d:>4}s] seed {d}: ops {d} commits {d} crashes {d} flips {d}/{d} detected\n", .{
        (now - start_ns) / std.time.ns_per_s, seed_now, done_ops + s.ops, s.commits, s.crashes, s.flips_detected, s.flips,
    });
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var seed: u64 = 1;
    var seeds: u64 = 20;
    var ops: u64 = 20_000;
    var multi: u64 = 0;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var ai: usize = 1;
    while (ai < argv.len) : (ai += 2) {
        const a = argv[ai];
        if (ai + 1 >= argv.len) return usage();
        const v = argv[ai + 1];
        if (std.mem.eql(u8, a, "--mutation")) {
            if (!mutation.select(v)) return usage();
            continue;
        }
        const n = std.fmt.parseInt(u64, v, 0) catch return usage();
        if (std.mem.eql(u8, a, "--seed")) seed = n else if (std.mem.eql(u8, a, "--seeds")) seeds = n else if (std.mem.eql(u8, a, "--ops")) ops = n else if (std.mem.eql(u8, a, "--multi")) multi = n else return usage();
    }
    start_ns = clock.nowNs();
    last_print = start_ns;
    if (multi != 0) return runMulti(gpa, seed, seeds, ops);
    var total: fuzz.Stats = .{};
    var s = seed;
    while (s < seed + seeds) : (s += 1) {
        seed_now = s;
        var f = try fuzz_db.DbFuzzer.initSim(gpa, .{ .seed = s, .ops = ops });
        defer f.deinit();
        f.progress = progress;
        f.run() catch |e| {
            if (e == error.FuzzFailed) {
                std.debug.print("FUZZ FAIL {s}\nreproduce: zig build fuzz -Dmutation=selectable -- --mutation {t} --seed {d} --seeds 1 --ops {d}\n", .{ f.failureMessage(), mutation.current(), s, ops });
                return 1;
            }
            return e;
        };
        total.add(f.stats);
        done_ops += f.stats.ops;
    }
    const secs = @as(f64, @floatFromInt(clock.nowNs() - start_ns)) / 1e9;
    std.debug.print(
        \\FUZZ PASS seeds {d}..{d} in {d:.1}s
        \\  ops {d}: puts {d} deletes {d} gets {d} scans {d} range scans {d}
        \\  commits {d} aborts {d} reopens {d} reader checks {d} compactions {d}
        \\  power losses {d}: recovered in-flight {d}, recovered last {d}
        \\  bit flips {d}: detected {d}, harmless {d}, fell back {d}
        \\  data loss {d}, undetected corruption {d}
        \\
    , .{
        seed,                     seed + seeds - 1,            secs,
        total.ops,                total.puts,                  total.deletes,
        total.gets,               total.scans,                 total.range_scans,
        total.commits,            total.aborts,                total.reopens,
        total.reader_checks,      total.compactions,           total.crashes,
        total.recovered_inflight, total.recovered_last,        total.flips,
        total.flips_detected,     total.flips_harmless,        total.flips_fell_back,
        total.data_loss,          total.undetected_corruption,
    });
    return 0;
}

fn multiFailed(msg: []const u8) void {
    std.debug.print("FUZZ FAIL {s}\nreproduce: zig build fuzz -Dmutation=selectable -- --mutation {t} --multi 1 --seed ... --ops ...\n", .{ msg, mutation.current() });
}

fn runMulti(gpa: std.mem.Allocator, seed: u64, seeds: u64, ops: u64) !u8 {
    const t = fuzz_multi.runSeeds(gpa, seed, seeds, ops, multiFailed) catch |e| {
        if (e == error.FuzzFailed) return 1;
        return e;
    };
    const secs = @as(f64, @floatFromInt(clock.nowNs() - start_ns)) / 1e9;
    std.debug.print("MULTI PASS seeds {d}..{d} in {d:.1}s\n", .{ seed, seed + seeds - 1, secs });
    inline for (comptime std.meta.fieldNames(fuzz_multi.Stats)) |f| std.debug.print("  {s} {d}\n", .{ f, @field(t, f) });
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: zig-db-fuzz [--seed N] [--seeds K] [--ops M] [--multi 1] [--mutation NAME]\n", .{});
    return 2;
}
