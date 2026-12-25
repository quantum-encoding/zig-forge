//! Fuzzing: damaged copies of real streams go through the demuxers and the decoder. An error is a
//! fine answer; a crash, a leak or a hang is not. Build in a safe mode so that every overflow,
//! bounds and unreachable check is live.
//!
//! usage: fuzz SECONDS SEED DIR...     (DIRs hold .ivf/.mkv/.mp4/.obu files)
//!
//! Every case is a pure function of (seed, case number); a crash is reproduced with
//!        fuzz --case SEED N DIR...

const std = @import("std");
const zv = @import("zig_video");

/// Small enough that hostile sizes cannot slow a run down, large enough for every seed stream.
const max_samples = 1 << 20;

pub const Stats = struct { ok: u64 = 0, refused: u64 = 0, pictures: u64 = 0 };

/// Decodes everything it can, going on after errors as a player would.
pub fn decodeAll(gpa: std.mem.Allocator, data: []const u8, stats: *Stats) !void {
    var d = zv.container.Demuxer.init(data) catch {
        stats.refused += 1;
        return;
    };
    var dec = zv.Decoder.init(gpa, .{ .max_frame_samples = max_samples });
    defer dec.deinit();
    var units: usize = 0;
    while (units < 64) : (units += 1) {
        const p = (d.next() catch {
            stats.refused += 1;
            return;
        }) orelse break;
        const res = switch (p.format) {
            .low_overhead => dec.decode(p.data),
            .annex_b => dec.decodeAnnexB(p.data),
        };
        if (res) |_| stats.ok += 1 else |err| switch (err) {
            error.OutOfMemory => return err,
            else => stats.refused += 1,
        }
        while (try dec.next()) |pic| {
            stats.pictures += 1;
            std.mem.doNotOptimizeAway(pic.planes[0].row(pic.height - 1));
        }
    }
}

/// Damages `buf` in place and returns the part to use.
pub fn mutate(rand: std.Random, buf: []u8, donor: []const u8) []u8 {
    var out = buf;
    const n = @as(usize, 1) << rand.uintAtMost(u3, 5);
    // Headers sit near the front; aim there half of the time.
    const reach = if (rand.boolean()) @min(out.len, 200) else out.len;
    for (0..n) |_| {
        const at = rand.uintLessThan(usize, reach);
        switch (rand.uintLessThan(u8, 8)) {
            0, 1, 2 => out[at] ^= @as(u8, 1) << rand.int(u3),
            3, 4 => out[at] = rand.int(u8),
            5 => out[at] = if (rand.boolean()) 0xff else 0,
            6 => {
                // Splice in a run from another stream.
                const len = @min(@min(out.len - at, donor.len), 1 + rand.uintLessThan(usize, 64));
                const from = rand.uintAtMost(usize, donor.len - len);
                @memcpy(out[at..][0..len], donor[from..][0..len]);
            },
            else => {
                const len = @min(out.len - at, 1 + rand.uintLessThan(usize, 256));
                rand.bytes(out[at..][0..len]);
            },
        }
    }
    if (rand.uintLessThan(u8, 8) == 0) out = out[0 .. 1 + rand.uintLessThan(usize, out.len)];
    return out;
}

/// Runs case number `n` of `seed`.
pub fn runCase(gpa: std.mem.Allocator, seeds: []const []const u8, seed: u64, n: u64, stats: *Stats) !void {
    var prng = std.Random.DefaultPrng.init(seed ^ (n *% 0x9e3779b97f4a7c15));
    const rand = prng.random();
    const src = seeds[rand.uintLessThan(usize, seeds.len)];
    const donor = seeds[rand.uintLessThan(usize, seeds.len)];
    const copy = try gpa.dupe(u8, src);
    defer gpa.free(copy);
    try decodeAll(gpa, mutate(rand, copy, donor), stats);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.debug.print("usage: fuzz SECONDS SEED DIR... | fuzz --case SEED N DIR...\n", .{});
        std.process.exit(2);
    }
    const single = std.mem.eql(u8, args[1], "--case");
    const dirs = args[if (single) 4 else 3..];
    var seeds: std.ArrayList([]const u8) = .empty;
    for (dirs) |path| {
        var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
        defer dir.close(init.io);
        var it = dir.iterate();
        while (try it.next(init.io)) |e| {
            const ext = std.fs.path.extension(e.name);
            for ([_][]const u8{ ".ivf", ".mkv", ".webm", ".mp4", ".obu" }) |want| {
                if (!std.mem.eql(u8, ext, want)) continue;
                const data = try dir.readFileAlloc(init.io, e.name, arena, .limited(1 << 24));
                if (data.len <= 100_000) try seeds.append(arena, data);
            }
        }
    }
    // Directory order is not stable, and the case numbering depends on it.
    std.mem.sort([]const u8, seeds.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var stats: Stats = .{};
    if (single) {
        const seed = try std.fmt.parseInt(u64, args[2], 10);
        return runCase(init.gpa, seeds.items, seed, try std.fmt.parseInt(u64, args[3], 10), &stats);
    }
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    const start = std.Io.Clock.awake.now(init.io);
    var n: u64 = 0;
    // The case number goes to a file first, so that a crash names itself.
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "fuzz-{d}.case", .{seed});
    const log = try std.Io.Dir.cwd().createFile(init.io, name, .{});
    defer log.close(init.io);
    while (start.untilNow(init.io, .awake).toSeconds() < seconds) : (n += 1) {
        var line: [32]u8 = undefined;
        try log.writePositionalAll(init.io, try std.fmt.bufPrint(&line, "{d:0>20}\n", .{n}), 0);
        try runCase(init.gpa, seeds.items, seed, n, &stats);
    }
    std.debug.print("seed {d}: {d} cases from {d} streams, {d} units decoded, {d} refused, {d} pictures, no crash\n", .{ seed, n, seeds.items.len, stats.ok, stats.refused, stats.pictures });
}
