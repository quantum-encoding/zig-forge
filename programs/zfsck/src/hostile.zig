//! One hostile case: an image with random damage goes through the reader and a full repair
//! in memory. Shared by the test suite (a few seeds) and `zig build fuzz` (many).

const std = @import("std");
const zfsck = @import("zfsck");
const Allocator = std.mem.Allocator;

pub const names = [_][]const u8{ "ext2", "ext3", "ext4", "ext4_plain" };
/// These have a log to replay first.
pub const journal_names = [_][]const u8{ "journal_plain", "journal_v1", "journal_v2", "journal_v3" };

/// How the cases ended, to show that a run exercised something.
pub const Stats = struct { clean: u64 = 0, repaired: u64 = 0, refused: u64 = 0, no_room: u64 = 0, problems: u64 = 0 };

pub fn image(gpa: Allocator, comptime name: []const u8) ![]u8 {
    return inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
}

pub fn inflate(gpa: Allocator, gz: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(gz);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var z: std.compress.flate.Decompress = .init(&in, .gzip, window);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    _ = try z.reader.streamRemaining(&out.writer);
    return out.toOwnedSlice();
}

/// Damage `bytes` in a few places that hold something.
pub fn damage(r: std.Random, bytes: []u8) void {
    for (0..r.uintLessThan(usize, 4) + 1) |_| {
        var at: usize = 0;
        for (0..200) |_| {
            at = r.uintLessThan(usize, bytes.len / 4) * 4;
            if (!std.mem.allEqual(u8, bytes[at..][0..4], 0)) break;
        }
        const v: u32 = switch (r.uintLessThan(u8, 5)) {
            0 => r.int(u32),
            1 => r.uintLessThan(u32, 4096),
            2 => 0xffffffff,
            3 => std.mem.readInt(u32, bytes[at..][0..4], .little) ^ @as(u32, 1) << r.int(u5),
            else => std.mem.readInt(u32, bytes[r.uintLessThan(usize, bytes.len / 4) * 4 ..][0..4], .little),
        };
        std.mem.writeInt(u32, bytes[at..][0..4], v, .little);
    }
}

pub fn case(gpa: Allocator, stats: *Stats, name: []const u8, clean: []const u8, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    damage(prng.random(), bytes);
    const before = std.hash.Wyhash.hash(0, bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    // Whatever the reader does with it, it must return.
    if (zfsck.Fs.open(gpa, mem.device(), .{ .ignore_super_csum = true })) |ok| {
        var fs = ok;
        defer fs.deinit();
        var buf: [256]u8 = undefined;
        var sink: std.Io.Writer.Discarding = .init(&buf);
        zfsck.list.tree(gpa, &fs, .{ .digest = true, .xattrs = true }, &sink.writer) catch {};
    } else |_| {}
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .until_clean = true, .want_lost_found = true, .replay = true }, &log) catch |e| switch (e) {
        error.OutOfMemory, error.Restart, error.NotConverging => {
            std.debug.print("{s} seed {d}: {s}\n", .{ name, seed, @errorName(e) });
            return e;
        },
        else => { // refused: also an answer
            stats.refused += 1;
            return;
        },
    };
    if (!res.clean and log.has(.block_shared_unresolved)) {
        // A full filesystem with shared blocks is left alone, and that is said.
        stats.no_room += 1;
        return;
    }
    if (!res.clean) {
        std.debug.print("{s} seed {d}: not clean after {d} runs; last: ", .{ name, seed, res.runs });
        const items = log.items.items;
        for (items[items.len - @min(3, items.len) ..]) |p| std.debug.print("{f}; ", .{p});
        std.debug.print("\n", .{});
        return error.NotClean;
    }
    if (before != std.hash.Wyhash.hash(0, bytes)) return error.ImageModified;
    stats.problems += log.damage;
    if (log.damage == 0) stats.clean += 1 else stats.repaired += 1;
}

