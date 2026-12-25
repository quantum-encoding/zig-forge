//! Shared by the log tests.
const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const entry = zlog.entry;
const format = zlog.format;
const SimDisk = sim.SimDisk;
const testing = std.testing;

pub const boot: [16]u8 = @splat(0xb0);
pub const small: zlog.log.Options = .{ .segment_max = 2 * format.block_len, .total_max = 5 * format.block_len, .segments_max = 4 };

/// Entry `n`: its number, and a message whose length and bytes follow from it.
pub fn makeEntry(buf: *[entry.max_len]u8, n: u64, len: usize) []const u8 {
    var b = entry.Builder.init(buf, .{ .realtime = @intCast(n), .monotonic = n, .boot = boot, .severity = .info, .facility = .daemon, .source = .internal });
    var o = b.open(.message, "").?;
    var i: usize = 0;
    var word: [8]u8 = undefined;
    while (i < len) : (i += 8) {
        std.mem.writeInt(u64, &word, n *% 0x9e3779b97f4a7c15 +% i, .little);
        _ = o.push(word[0..@min(8, len - i)]);
    }
    o.close();
    return b.finish();
}

pub const Seen = struct {
    first: u64 = 0,
    last: u64 = 0,
    count: u64 = 0,
    gaps: u64 = 0,
    /// The first entry missing after `first`.
    hole: u64 = std.math.maxInt(u64),
};

/// Read everything; each entry must be exactly the one appended under its number.
pub fn readBack(disk: *SimDisk, lens: []const usize) !Seen {
    var ids: [256]u64 = undefined;
    var buf: [format.block_len]u8 = undefined;
    var want: [entry.max_len]u8 = undefined;
    var s: Seen = .{};
    for (try disk.storage().list(&ids)) |id| {
        var r = try zlog.SegmentReader.open(disk.storage(), id, &buf);
        while (true) switch (try r.next()) {
            .entry => |e| {
                const v = try entry.View.decode(e.payload);
                // The entry's own number, which a renumbered survivor keeps.
                const n = v.head.monotonic;
                try testing.expect(n >= 1 and n <= lens.len);
                try testing.expectEqualSlices(u8, makeEntry(&want, n, lens[n - 1]), e.payload);
                if (s.count == 0) s.first = n else {
                    try testing.expect(n > s.last);
                    if (n != s.last + 1) {
                        s.gaps += 1;
                        s.hole = @min(s.hole, s.last + 1);
                    }
                }
                s.last = n;
                s.count += 1;
            },
            .damage => {},
            .end => break,
        };
    }
    return s;
}

pub const Counts = struct { damage: u64 = 0, missing: u64 = 0, other: u64 = 0 };
pub fn count(c: *Counts, p: zlog.verify.Problem) void {
    switch (p.kind) {
        .damage, .bad_header => c.damage += 1,
        .missing => c.missing += 1,
        else => c.other += 1,
    }
}
pub fn verify(disk: *SimDisk, c: *Counts, expect: ?zlog.verify.Head) !zlog.verify.Report {
    var ids: [256]u64 = undefined;
    var buf: [format.block_len]u8 = undefined;
    return zlog.verify.verify(disk.storage(), try disk.storage().list(&ids), &buf, expect, c, count);
}
