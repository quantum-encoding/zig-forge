//! What an exFAT filesystem looks like on the disk: boot region, directory entry sets,
//! checksums and times. After Microsoft's exFAT specification, revision 1.00, whose section
//! numbers are given here.

const std = @import("std");
const names = @import("names.zig");
const Device = @import("device.zig").Device;
const DeviceError = @import("device.zig").Error;
const rd = @import("bytes.zig").rd;
const ceilDiv = @import("bytes.zig").ceilDiv;
const wr = @import("bytes.zig").wr;

pub const slot_size = 32;
pub const Slot = [slot_size]u8;
/// Section 7.4: 256 MiB.
pub const max_dir_bytes = 256 << 20;

pub const Attr = struct {
    pub const read_only = 0x01;
    pub const hidden = 0x02;
    pub const system = 0x04;
    pub const directory = 0x10;
    pub const archive = 0x20;
    pub const settable = read_only | hidden | system | archive;
};

pub const Type = struct {
    pub const end = 0x00;
    /// An entry that is not in use and does not end the directory.
    pub const unused = 0x05;
    pub const in_use = 0x80;
    pub const bitmap = 0x81;
    pub const upcase = 0x82;
    pub const label = 0x83;
    pub const file = 0x85;
    pub const guid = 0xa0;
    pub const stream = 0xc0;
    pub const name = 0xc1;
};

/// Bits of a stream extension's second byte.
pub const can_allocate = 1;
pub const contiguous = 2;

pub const eoc = 0xffff_ffff;
pub const bad = 0xffff_fff7;

pub const Geometry = struct {
    sector_size: u32,
    cluster_size: u32,
    fat_start: u64,
    fat_len: u64,
    fats: u8,
    /// Which FAT and which bitmap are in use.
    active: u8,
    heap_start: u64,
    clusters: u32,
    root_cluster: u32,
    size: u64,
    id: u32,
    /// Section 3.1.13: not cleanly unmounted.
    dirty: bool,

    pub fn entries(g: *const Geometry) u32 {
        return g.clusters + 2;
    }
    pub fn valid(g: *const Geometry, n: u32) bool {
        return n >= 2 and n < g.entries();
    }
    pub fn clusterAt(g: *const Geometry, n: u32) u64 {
        return g.heap_start + @as(u64, n - 2) * g.cluster_size;
    }

    pub fn read(dev: Device) (DeviceError || error{NotExfat})!Geometry {
        var b: [512]u8 = undefined;
        if (dev.size < 24 * 512) return error.NotExfat;
        try dev.read(0, &b);
        const g = parse(&b, dev.size) orelse return error.NotExfat;
        // Section 3.4: nothing in there may be relied on if the checksum is wrong.
        var sum: u32 = 0;
        var sector: [4096]u8 = undefined;
        const s = sector[0..g.sector_size];
        for (0..11) |i| {
            try dev.read(i * s.len, s);
            sum = bootSum(sum, s, i == 0);
        }
        try dev.read(11 * s.len, s);
        for (0..s.len / 4) |i| if (rd(u32, s, i * 4) != sum) return error.NotExfat;
        return g;
    }

    pub fn parse(b: *const [512]u8, dev_size: u64) ?Geometry {
        if (!std.mem.eql(u8, b[3..11], "EXFAT   ") or b[510] != 0x55 or b[511] != 0xaa) return null;
        if (!std.mem.allEqual(u8, b[11..64], 0)) return null;
        const shift = b[108];
        if (shift < 9 or shift > 12 or b[109] > 25 - shift or b[105] != 1) return null;
        const sector = @as(u32, 1) << @intCast(shift);
        const cluster = sector << @intCast(b[109]);
        const total = rd(u64, b, 72);
        const fat = @as(u64, rd(u32, b, 80));
        const fat_len = @as(u64, rd(u32, b, 84));
        const heap = @as(u64, rd(u32, b, 88));
        const count = rd(u32, b, 92);
        const fats = b[110];
        const flags = rd(u16, b, 106);
        if (total > dev_size / sector or fats < 1 or fats > 2 or fat < 24) return null;
        if (count == 0 or count > 0xffff_fff5) return null;
        if (fat + fat_len * fats > heap or heap > total) return null;
        if (fat_len * sector / 4 < @as(u64, count) + 2) return null;
        if (count > (total - heap) / (cluster / sector)) return null;
        const g: Geometry = .{
            .sector_size = sector,
            .cluster_size = cluster,
            .fat_start = fat * sector,
            .fat_len = fat_len * sector,
            .fats = fats,
            .active = if (fats == 2) @intCast(flags & 1) else 0,
            .heap_start = heap * sector,
            .clusters = count,
            .root_cluster = rd(u32, b, 96),
            .size = total * sector,
            .id = rd(u32, b, 100),
            .dirty = flags & 2 != 0,
        };
        return if (g.valid(g.root_cluster)) g else null;
    }
};

/// Section 3.4, figure 1. The first sector has fields that change without it.
pub fn bootSum(start: u32, sector: []const u8, first: bool) u32 {
    var sum = start;
    for (sector, 0..) |c, i| {
        if (first and (i == 106 or i == 107 or i == 112)) continue;
        sum = std.math.rotr(u32, sum, 1) +% c;
    }
    return sum;
}

/// Section 7.2.2, figure 3.
pub fn tableSum(start: u32, bytes: []const u8) u32 {
    var sum = start;
    for (bytes) |c| sum = std.math.rotr(u32, sum, 1) +% c;
    return sum;
}

fn step(sum: u16, c: u8) u16 {
    return std.math.rotr(u16, sum, 1) +% c;
}

/// Section 6.3.3, figure 2: over a whole set.
pub fn setSum(set: []const Slot) u16 {
    var sum: u16 = 0;
    for (set, 0..) |*s, k| for (s, 0..) |c, i| {
        if (k == 0 and (i == 2 or i == 3)) continue;
        sum = step(sum, c);
    };
    return sum;
}

pub fn seal(set: []Slot) void {
    wr(u16, &set[0], 2, setSum(set));
}

/// Give a set another second entry and one checksum that is right with the old and with the new
/// one, by choosing reserved bytes of the new one. The first entry can so be written by itself,
/// and the second after it.
///
/// False if there are no such bytes, which is so for about two changes in nine. A byte counts in
/// the checksum by its place, with a weight that is a power of two modulo 65535, so what is in the
/// first entry cancels out, and the reserved bytes reach 6375 of every 8192 differences.
pub fn sealBoth(set: []Slot, second: *const Slot) bool {
    seal(set);
    set[1] = second.*;
    return sealBehind(set);
}

/// Choose reserved bytes of the second entry so that the checksum becomes what the first says.
fn sealBehind(set: []Slot) bool {
    const s = &set[1];
    var before: u16 = 0;
    for (set[0], 0..) |c, i| if (i != 2 and i != 3) {
        before = step(before, c);
    };
    for (s[0..6]) |c| before = step(before, c);
    // Backwards from the end, to what the checksum has to be after byte 19.
    var after = rd(u16, &set[0], 2);
    var k = set.len;
    while (k > 1) {
        k -= 1;
        var i: usize = slot_size;
        while (i > @as(usize, if (k == 1) 20 else 0)) {
            i -= 1;
            after = std.math.rotl(u16, after -% set[k][i], 1);
        }
    }
    // Up to byte 19, byte 6 is turned by 13 bits, 7 by 12 and 16 by 3, and 19 not at all.
    for (0..1 << 19) |guess| {
        s[6] = @truncate(guess >> 8);
        s[7] = @truncate(guess);
        s[16..20].* = .{ @intCast(guess >> 16), 0, 0, 0 };
        var x = before;
        for (s[6..19]) |c| x = step(x, c);
        const last = after -% std.math.rotr(u16, x, 1);
        if (last > 255) continue;
        s[19] = @intCast(last);
        return true;
    }
    return false;
}

/// Section 7.6.3, figure 4, with the volume's own up-case table.
pub fn nameHash(upcase: []const u16, units: []const u16) u16 {
    var sum: u16 = 0;
    for (units) |c| {
        const u = upcase[c];
        sum = step(sum, @truncate(u));
        sum = step(sum, @intCast(u >> 8));
    }
    return sum;
}

pub const Time = struct {
    stamp: u32 = 0,
    /// Hundredths of a second, up to 199.
    fine: u8 = 0,
    zone: u8 = 0,

    const Dos = @import("fat_format.zig").Time;

    pub fn fromUnix(seconds: i64) Time {
        const d: Dos = .fromUnix(seconds);
        return .{ .stamp = @as(u32, d.date) << 16 | d.time, .fine = d.fine, .zone = 0x80 };
    }

    /// Null for a date that does not exist. Without a time zone it is taken for UTC.
    pub fn toUnix(t: Time) ?i64 {
        const d: Dos = .{ .date = @intCast(t.stamp >> 16), .time = @truncate(t.stamp), .fine = t.fine };
        const local = d.toUnix() orelse return null;
        if (t.zone & 0x80 == 0) return local;
        const quarters: i7 = @bitCast(@as(u7, @truncate(t.zone)));
        return local - @as(i64, quarters) * 900;
    }
};

/// A file or directory in the slots of its parent.
pub const Found = struct {
    first: u32,
    /// Slots, all the secondary ones included.
    count: u32,
    /// As the caller sees it: what cannot be in a name is '_'.
    units: names.Units,
    /// The name on the disk was another.
    renamed: bool,
};

pub const Parsed = union(enum) {
    /// The directory ends here, or before.
    end,
    file: Found,
    /// A slot that begins a file, but the rest does not fit.
    broken: u32,
    /// A slot of a set whose first one is gone.
    stray: u32,
    /// Anything else in use.
    other: u32,
};

/// What there is at or after `from`.
pub fn next(slots: []const Slot, from: u32) Parsed {
    var i = from;
    while (i < slots.len) : (i += 1) {
        const t = slots[i][0];
        if (t == Type.end) return .end;
        if (t & Type.in_use == 0) continue;
        if (t & 0x40 != 0) return .{ .stray = i };
        if (t != Type.file) return .{ .other = i };
        return if (parseSet(slots, i)) |x| .{ .file = x } else .{ .broken = i };
    }
    return .end;
}

fn parseSet(slots: []const Slot, i: u32) ?Found {
    const count = @as(u32, slots[i][1]) + 1;
    if (count < 3 or count > slots.len - i) return null;
    const set = slots[i..][0..count];
    const len = set[1][3];
    const parts = ceilDiv(u32, len, 15);
    if (set[1][0] != Type.stream or len == 0 or parts + 2 > count) return null;
    for (set[2..], 0..) |*s, k| {
        if (k < parts) {
            if (s[0] != Type.name) return null;
        } else if (s[0] & 0xe0 != 0xe0) return null; // Only what may be ignored may follow.
    }
    if (rd(u16, &set[0], 2) != setSum(set)) return null;
    var x: Found = .{ .first = i, .count = count, .units = .{ .len = len }, .renamed = false };
    for (x.units.buf[0..len], 0..) |*c, k| {
        c.* = rd(u16, &set[2 + k / 15], 2 + k % 15 * 2);
        if (c.* < 0x20 or c.* == '/' or c.* == 0x7f) {
            c.* = '_';
            x.renamed = true;
        }
    }
    const dots = std.mem.indexOfNone(u16, x.units.slice(), &.{'.'});
    if (dots == null and len <= 2) {
        x.units.buf[0] = '_';
        x.renamed = true;
    }
    return x;
}

/// Slots for a file with this name.
pub fn slotsFor(units: usize) u32 {
    return 2 + @as(u32, @intCast(ceilDiv(usize, units, 15)));
}

/// Unpack an up-case table, section 7.2.5.
pub fn unpackUpcase(out: *[65536]u16, bytes: []const u8) bool {
    var c: usize = 0;
    var i: usize = 0;
    while (i + 2 <= bytes.len) : (i += 2) {
        const v = rd(u16, bytes, i);
        if (c == out.len) return false;
        if (v == 0xffff and i + 4 <= bytes.len and c != 0xffff) {
            i += 2;
            const n = rd(u16, bytes, i);
            if (n > out.len - c) return false;
            for (out[c..][0..n]) |*x| {
                x.* = @intCast(c);
                c += 1;
            }
        } else {
            out[c] = v;
            c += 1;
        }
    }
    // The specification wants all of it, and those that exist are; the rest maps to itself.
    while (c < out.len) : (c += 1) out[c] = @intCast(c);
    // Table 24: these are the same on every volume.
    for (out[0..128], 0..) |x, k| if (x != std.ascii.toUpper(@intCast(k))) return false;
    return true;
}

test "a set's second entry can change behind its first" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var done: u32 = 0;
    for (0..300) |_| {
        var set: [5]Slot = undefined;
        r.bytes(std.mem.sliceAsBytes(&set));
        const n = r.intRangeAtMost(usize, 3, 5);
        var second = set[1];
        r.bytes(second[8..16]);
        r.bytes(second[20..]);
        const old = set[1];
        if (!sealBoth(set[0..n], &second)) continue;
        done += 1;
        try std.testing.expectEqual(setSum(set[0..n]), rd(u16, &set[0], 2));
        // Nothing else has changed.
        try std.testing.expectEqualSlices(u8, second[8..16], set[1][8..16]);
        try std.testing.expectEqualSlices(u8, second[20..], set[1][20..]);
        set[1] = old;
        try std.testing.expectEqual(setSum(set[0..n]), rd(u16, &set[0], 2));
    }
    try std.testing.expect(done > 200);
}

test "times with a time zone" {
    // 2023-11-14 22:13:20 UTC, and the same moment told at +02:00 and at -05:30.
    var t: Time = .fromUnix(1700000001);
    try std.testing.expectEqual(@as(?i64, 1700000001), t.toUnix());
    t = .fromUnix(1700000000 + 7200);
    t.zone = 0x80 | 8;
    try std.testing.expectEqual(@as(?i64, 1700000000), t.toUnix());
    t = .fromUnix(1700000000 - 19800);
    t.zone = 0x80 | (128 - 22);
    try std.testing.expectEqual(@as(?i64, 1700000000), t.toUnix());
}
