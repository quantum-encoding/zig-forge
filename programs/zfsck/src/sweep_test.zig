//! One field changed at a time, as tools/sweep.py recorded it: e2fsck's verdict has to be ours,
//! and what is damaged has to be repaired in memory until nothing is left to find.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const testing = std.testing;
const gpa = testing.allocator;

test "a field with an odd value is judged as e2fsck judges it" {
    const list = try hostile.inflate(gpa, @embedFile("testdata/sweep.gz"));
    defer gpa.free(list);
    var cases: usize = 0;
    var wrong: usize = 0;
    inline for (.{ "ext2", "ext3", "ext4", "ext4_plain", "quota" }) |name| {
        const clean = try hostile.image(gpa, name);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var lines = std.mem.tokenizeScalar(u8, list, '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, '\t');
            if (!std.mem.eql(u8, parts.next().?, name)) continue;
            const what = parts.next().?;
            const want = parts.next().?;
            const patch = parts.next().?;
            var words = std.mem.tokenizeScalar(u8, patch, ' ');
            while (words.next()) |w| {
                const colon = std.mem.indexOfScalar(u8, w, ':').?;
                const at = try std.fmt.parseInt(usize, w[0..colon], 16);
                _ = try std.fmt.hexToBytes(bytes[at..][0..4], w[colon + 1 ..]);
            }
            const have = judge(bytes) catch |e| @errorName(e);
            if (!std.mem.eql(u8, want, have)) {
                wrong += 1;
                std.debug.print("{s}: {s}: {s}, e2fsck: {s}\n", .{ name, what, have, want });
            }
            words.reset();
            while (words.next()) |w| {
                const at = try std.fmt.parseInt(usize, w[0..std.mem.indexOfScalar(u8, w, ':').?], 16);
                @memcpy(bytes[at..][0..4], clean[at..][0..4]);
            }
            cases += 1;
        }
    }
    try testing.expectEqual(0, wrong);
    try testing.expect(cases > 300);
}

fn judge(bytes: []u8) ![]const u8 {
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    {
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        _ = zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000 }, &log) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return "refused",
        };
    }
    const found = log.damage != 0;
    var second: zfsck.problem.Log = .{ .gpa = gpa };
    defer second.deinit();
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    const res = zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .replay = true, .until_clean = true, .want_lost_found = true }, &second) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return "refused",
    };
    return if (!found) "clean" else if (res.clean) "damaged" else "refused";
}
