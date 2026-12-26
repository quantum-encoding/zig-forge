//! `zig build fuzz`, then `zig-out/bin/zfsck-fuzz FIRST COUNT`: hostile cases from seed FIRST on,
//! over every fixture. With `boot` as a third argument: random damage, repaired by boot.run
//! while the power fails up to three times; a fourth one is a directory for the damaged images.

const std = @import("std");
const hostile = @import("hostile.zig");
const power_model = @import("power.zig");
const zfsck = @import("zfsck");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const count = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1000;
    if (args.len > 3 and std.mem.eql(u8, args[3], "boot")) return boots(init.gpa, init.io, first, count, if (args.len > 4) args[4] else null);
    var failures: u64 = 0;
    var stats: hostile.Stats = .{};
    inline for (hostile.names ++ hostile.journal_names) |name| {
        const clean = try hostile.image(init.gpa, name);
        defer init.gpa.free(clean);
        for (first..first + count) |seed| hostile.case(init.gpa, &stats, name, clean, seed) catch {
            failures += 1;
        };
    }
    std.debug.print("seeds {d}..{d} x {d} images: {d} failures; {d} repaired ({d} problems), {d} undamaged, {d} refused, {d} without room to repair\n", .{
        first, first + count, hostile.names.len + hostile.journal_names.len, failures, stats.repaired, stats.problems, stats.clean, stats.refused, stats.no_room,
    });
    return @intFromBool(failures != 0);
}

const Tally = struct { sound: u64 = 0, no_room: u64 = 0, refused: u64 = 0, cuts: u64 = 0, restored: u64 = 0 };

fn boots(gpa: std.mem.Allocator, io: std.Io, first: u64, count: u64, save: ?[]const u8) !u8 {
    var failures: u64 = 0;
    var t: Tally = .{};
    inline for (hostile.names ++ hostile.journal_names) |name| {
        const clean = try hostile.image(gpa, name);
        defer gpa.free(clean);
        if (save) |dir| for (first..first + count) |seed| {
            // The damaged image, to look at with other tools.
            const bytes = try gpa.dupe(u8, clean);
            defer gpa.free(bytes);
            var prng: std.Random.DefaultPrng = .init(seed);
            hostile.damage(prng.random(), bytes);
            @memset(bytes[0..512], 0);
            const path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}.img", .{ dir, name, seed });
            defer gpa.free(path);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        };
        for (first..first + count) |seed| bootCase(gpa, &t, clean, seed) catch |e| {
            failures += 1;
            std.debug.print("{s} seed {d}: {s}\n", .{ name, seed, @errorName(e) });
        };
    }
    std.debug.print("boot, seeds {d}..{d}: {d} failures; {any}\n", .{ first, first + count, failures, t });
    return @intFromBool(failures != 0);
}

fn listing(gpa: std.mem.Allocator, d: zfsck.Device) ![]u8 {
    var fs: zfsck.Fs = try .open(gpa, d, .{});
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true }, &out.writer);
    return out.toOwnedSlice();
}

fn bootCase(gpa: std.mem.Allocator, t: *Tally, clean: []const u8, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    hostile.damage(r, bytes);
    @memset(bytes[0..512], 0);
    const start = try gpa.dupe(u8, bytes);
    defer gpa.free(start);

    // What a repair with nothing going wrong leaves, or null if there is none.
    var mem: zfsck.device.Mem = .{ .bytes = start, .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const want: ?[]u8 = if (zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .until_clean = true, .replay = true, .free_past_end = true }, &log)) |res|
        (if (res.clean) try listing(gpa, overlay.device()) else null)
    else |_|
        null;
    defer if (want) |w| gpa.free(w);

    const opt: zfsck.boot.Options = .{ .now = 1_800_000_000, .everything = true, .always = true };
    var cuts = r.uintLessThan(u32, 4);
    var total: u64 = 100;
    const result = while (true) {
        var power: power_model.Power = .{ .random = r, .left = if (cuts == 0) std.math.maxInt(u64) else r.uintLessThan(u64, total) };
        var disk: power_model.Disk = try .init(&power, bytes);
        defer disk.deinit();
        power.disks = .{ &disk, &disk };
        var l: zfsck.problem.Log = .{ .gpa = gpa };
        defer l.deinit();
        const done = zfsck.boot.run(gpa, disk.device(), opt, &l);
        const failed = power.left == 0;
        @memcpy(bytes, disk.durable);
        if (!failed) break done;
        t.cuts += 1;
        cuts -= 1;
        total = r.uintLessThan(u64, 1000) + 1;
    };
    const report = result catch {
        if (want != null) return error.RefusedButRepairable;
        t.refused += 1;
        return if (std.mem.eql(u8, start, bytes)) {} else error.RefusedAndChanged;
    };
    if (report.restored) t.restored += 1;
    if (!report.outcome.sound()) {
        if (report.outcome == .no_room) t.no_room += 1 else if (want != null) return error.RefusedButRepairable else t.refused += 1;
        // The first sector may have the mark of a repair that was taken back.
        return if (std.mem.eql(u8, start[512..], bytes[512..])) {} else error.RefusedAndChanged;
    }
    t.sound += 1;
    var after: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    const have = try listing(gpa, after.device());
    defer gpa.free(have);
    if (want == null) return error.AnotherOutcome;
    // A file that claimed the first block has a copy of the superblock, whose times and mark differ.
    const has_super = for (log.items.items) |p| {
        if (p.kind == .block_shared and p.block == 0) break true;
    } else false;
    if (!has_super) if (std.mem.findDiff(u8, want.?, have)) |at| {
        const line = if (std.mem.lastIndexOfScalar(u8, have[0..at], '\n')) |x| x + 1 else 0;
        std.debug.print("- {s}\n+ {s}\n", .{ want.?[line..@min(want.?.len, line + 300)], have[line..@min(have.len, line + 300)] });
        return error.AnotherOutcome;
    };
    if ((try zfsck.boot.run(gpa, after.device(), opt, &log)).outcome != .clean) return error.NotClean;
}
