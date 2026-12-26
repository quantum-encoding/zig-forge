//! What a FAT12, FAT16 or FAT32 filesystem looks like on the disk: the boot sector, directory
//! entries, short names and times. After Microsoft's "FAT32 File System Specification" 1.03.

const std = @import("std");
const names = @import("names.zig");
const Device = @import("device.zig").Device;
const Error = @import("device.zig").Error;
const rd = @import("bytes.zig").rd;
const ceilDiv = @import("bytes.zig").ceilDiv;
const wr = @import("bytes.zig").wr;

pub const Kind = enum { fat12, fat16, fat32 };

/// The specification's limit for a directory: 65536 entries.
pub const max_dir_slots = 65536;
pub const slot_size = 32;

pub const Attr = struct {
    pub const read_only = 0x01;
    pub const hidden = 0x02;
    pub const system = 0x04;
    pub const volume = 0x08;
    pub const directory = 0x10;
    pub const archive = 0x20;
    pub const long_name = 0x0f;
    /// What a caller may set.
    pub const settable = read_only | hidden | system | archive;
};

pub const Geometry = struct {
    kind: Kind,
    sector_size: u32,
    cluster_size: u32,
    /// Everything that is not a cluster number is in bytes.
    fat_start: u64,
    fat_len: u64,
    fats: u8,
    /// The only copy in use, if FAT32 says that they are not kept the same.
    active: ?u8,
    /// FAT12 and FAT16.
    root_start: u64,
    root_slots: u32,
    /// FAT32.
    root_cluster: u32,
    data_start: u64,
    clusters: u32,
    size: u64,
    media: u8,
    id: u32,
    label: [11]u8,
    /// Sector numbers; 0 for none.
    info_sector: u16,
    backup_sector: u16,
    /// Where the byte is whose lowest bit says "not cleanly unmounted".
    state_at: ?u16,

    /// Entries that the FAT has, the two reserved ones included.
    pub fn entries(g: *const Geometry) u32 {
        return g.clusters + 2;
    }

    pub fn valid(g: *const Geometry, n: u32) bool {
        return n >= 2 and n < g.entries();
    }

    pub fn clusterAt(g: *const Geometry, n: u32) u64 {
        return g.data_start + @as(u64, n - 2) * g.cluster_size;
    }

    pub fn eoc(g: *const Geometry) u32 {
        return switch (g.kind) {
            .fat12 => 0xfff,
            .fat16 => 0xffff,
            .fat32 => 0x0fff_ffff,
        };
    }

    /// The entry of a bad cluster. Everything above it ends a chain.
    pub fn bad(g: *const Geometry) u32 {
        return g.eoc() - 8;
    }

    /// The bit of the FAT's second entry that is set while the volume is clean.
    pub fn cleanBit(g: *const Geometry) ?u32 {
        return switch (g.kind) {
            .fat12 => null,
            .fat16 => 0x8000,
            .fat32 => 0x0800_0000,
        };
    }

    pub fn read(dev: Device) (Error || error{NotFat})!Geometry {
        var b: [512]u8 = undefined;
        if (dev.size < b.len) return error.NotFat;
        try dev.read(0, &b);
        return parse(&b, dev.size);
    }

    pub fn parse(b: *const [512]u8, dev_size: u64) error{NotFat}!Geometry {
        const sector: u32 = rd(u16, b, 11);
        const per_cluster: u32 = b[13];
        const reserved: u32 = rd(u16, b, 14);
        const fats = b[16];
        const root_slots: u32 = rd(u16, b, 17);
        const media = b[21];
        if (@popCount(sector) != 1 or sector < 512 or sector > 4096) return error.NotFat;
        if (@popCount(per_cluster) != 1 or reserved == 0 or fats == 0) return error.NotFat;
        if (media != 0xf0 and media < 0xf8) return error.NotFat;
        if (root_slots * slot_size % sector != 0) return error.NotFat;
        const total: u64 = if (rd(u16, b, 19) != 0) rd(u16, b, 19) else rd(u32, b, 32);
        const short_fat: u64 = rd(u16, b, 22);
        // Not by the number of clusters: small FAT32 volumes exist, and this is what
        // tells Linux and Windows how to read the rest of the sector.
        const is32 = short_fat == 0;
        const fat_sectors: u64 = if (is32) rd(u32, b, 36) else short_fat;
        const root_sectors = root_slots * slot_size / sector;
        const data = reserved + fats * fat_sectors + root_sectors;
        if (fat_sectors == 0 or total <= data or total * sector > dev_size) return error.NotFat;
        if (is32 and (root_slots != 0 or rd(u16, b, 42) != 0)) return error.NotFat;
        const ext: usize = if (is32) 64 else 36;
        const fat_len = fat_sectors * sector;
        const room = (total - data) / per_cluster;
        const kind: Kind = if (is32) .fat32 else if (room < 4085) .fat12 else .fat16;
        const slots = switch (kind) {
            .fat12 => fat_len * 2 / 3,
            .fat16 => fat_len / 2,
            .fat32 => fat_len / 4,
        };
        const highest: u64 = switch (kind) {
            .fat12 => 4084,
            .fat16 => 65524,
            .fat32 => 0x0fff_fff5,
        };
        if (slots < 3) return error.NotFat;
        const signed = b[ext + 2] == 0x28 or b[ext + 2] == 0x29;
        var g: Geometry = .{
            .kind = kind,
            .sector_size = sector,
            .cluster_size = per_cluster * sector,
            .fat_start = reserved * sector,
            .fat_len = fat_len,
            .fats = fats,
            .active = null,
            .root_start = (reserved + fats * fat_sectors) * sector,
            .root_slots = root_slots,
            .root_cluster = 0,
            .data_start = data * sector,
            .clusters = @intCast(@min(room, slots - 2, highest)),
            .size = total * sector,
            .media = media,
            .id = if (signed) rd(u32, b, ext + 3) else 0,
            .label = if (b[ext + 2] == 0x29) b[ext + 7 ..][0..11].* else "NO NAME    ".*,
            .info_sector = 0,
            .backup_sector = 0,
            .state_at = if (signed) @intCast(ext + 1) else null,
        };
        if (g.clusters == 0) return error.NotFat;
        if (is32) {
            g.root_cluster = rd(u32, b, 44);
            if (!g.valid(g.root_cluster)) return error.NotFat;
            const flags = rd(u16, b, 40);
            if (flags & 0x80 != 0) {
                if (flags & 0xf >= fats) return error.NotFat;
                g.active = @intCast(flags & 0xf);
            }
            const info = rd(u16, b, 48);
            const backup = rd(u16, b, 50);
            if (info != 0 and info < reserved) g.info_sector = info;
            if (backup != 0 and backup < reserved) g.backup_sector = backup;
        } else if (root_slots == 0) return error.NotFat;
        return g;
    }
};

/// Seconds since 1970, with no idea of a time zone: FAT keeps local time, and this library
/// takes it for UTC.
pub const Time = struct {
    date: u16 = 0,
    time: u16 = 0,
    /// Hundredths of a second, up to 199.
    fine: u8 = 0,

    pub const first = 315532800; // 1980-01-01
    pub const last = 4354819199; // 2107-12-31 23:59:59

    pub fn fromUnix(seconds: i64) Time {
        const s: u64 = @intCast(std.math.clamp(seconds, first, last));
        const e: std.time.epoch.EpochSeconds = .{ .secs = s };
        const yd = e.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        const d = e.getDaySeconds();
        return .{
            .date = (yd.year - 1980) << 9 | @as(u16, md.month.numeric()) << 5 | (@as(u16, md.day_index) + 1),
            .time = @as(u16, d.getHoursIntoDay()) << 11 | @as(u16, d.getMinutesIntoHour()) << 5 | d.getSecondsIntoMinute() / 2,
            .fine = @as(u8, @intCast(s % 2)) * 100,
        };
    }

    /// Null for a date that does not exist, zero among them, which means "none".
    pub fn toUnix(t: Time) ?i64 {
        const day: i64 = t.date & 31;
        const month: u32 = t.date >> 5 & 15;
        const year: u32 = 1980 + @as(u32, t.date >> 9);
        const hour: i64 = t.time >> 11;
        const minute: i64 = t.time >> 5 & 63;
        const second: i64 = @as(i64, t.time & 31) * 2 + t.fine / 100;
        if (day == 0 or month == 0 or month > 12 or hour > 23 or minute > 59 or t.time & 31 > 29 or t.fine > 199) return null;
        const leap = std.time.epoch.isLeapYear(@intCast(year));
        const lengths = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        if (day > lengths[month - 1]) return null;
        var days: i64 = day - 1;
        for (lengths[0 .. month - 1]) |n| days += n;
        const y: i64 = year - 1;
        days += (y - 1969) * 365 + (@divFloor(y, 4) - 492) - (@divFloor(y, 100) - 19) + (@divFloor(y, 400) - 4);
        return days * 86400 + hour * 3600 + minute * 60 + second;
    }
};

pub const Slot = [slot_size]u8;

pub fn isLong(s: *const Slot) bool {
    return s[11] & 0x3f == Attr.long_name;
}

pub fn startOf(g: *const Geometry, s: *const Slot) u32 {
    // Elsewhere the upper half is OS/2's.
    const high: u32 = if (g.kind == .fat32) rd(u16, s, 20) else 0;
    return high << 16 | rd(u16, s, 26);
}

pub fn setStart(s: *Slot, n: u32) void {
    wr(u16, s, 20, @intCast(n >> 16));
    wr(u16, s, 26, @truncate(n));
}

pub fn shortSum(short: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (short) |c| sum = std.math.rotr(u8, sum, 1) +% c;
    return sum;
}

const long_at = [13]u8{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };

/// How a short name is shown: the case bits that Windows NT keeps in byte 12 count.
pub fn showShort(s: *const Slot) names.Units {
    var u: names.Units = .{};
    var raw = s[0..11].*;
    if (raw[0] == 0x05) raw[0] = 0xe5;
    inline for (.{ .{ 0, 8, 0x08 }, .{ 8, 11, 0x10 } }) |part| {
        const text = std.mem.trimEnd(u8, raw[part[0]..part[1]], " ");
        if (part[0] == 8 and text.len != 0) {
            u.buf[u.len] = '.';
            u.len += 1;
        }
        for (text) |c| {
            u.buf[u.len] = names.fromOem(if (s[12] & part[2] != 0) std.ascii.toLower(c) else c);
            u.len += 1;
        }
    }
    return u;
}

/// An entry with its long name, found in the slots of a directory.
pub const Found = struct {
    /// The first slot that belongs to it, and the one with everything but the long name.
    first: u32,
    slot: u32,
    units: names.Units,
};

/// The next entry at or after `from`, the label and the dot entries left out. `slots` ends
/// where the directory does.
pub fn next(slots: []const Slot, from: u32, subdir: bool) ?Found {
    var i = from;
    var start = from;
    while (i < slots.len) : (i += 1) {
        const s = &slots[i];
        if (s[0] == 0) return null;
        if (s[0] == 0xe5) {
            start = i + 1;
            continue;
        }
        if (isLong(s)) continue;
        if (s[11] & Attr.volume != 0 or (subdir and i < 2 and isDot(s))) {
            start = i + 1;
            continue;
        }
        var x: Found = .{ .first = i, .slot = i, .units = undefined };
        if (longName(slots[start..i], s)) |l| {
            x.units = l.units;
            x.first = i - l.slots;
        } else {
            x.units = showShort(s);
            if (nameless(&x.units)) {
                start = i + 1;
                continue;
            }
        }
        return x;
    }
    return null;
}

/// A short name that is empty, "." or "..", which no path can mean.
fn nameless(units: *const names.Units) bool {
    var buf: [names.max_bytes]u8 = undefined;
    return !names.safe(names.toUtf8(&buf, units.slice()));
}

/// An entry at or after `from` that `next` leaves out because it has no name to call it by. What
/// it refers to is in use all the same.
pub fn unnamed(slots: []const Slot, from: u32, subdir: bool) ?u32 {
    for (slots[from..], from..) |*s, i| {
        if (s[0] == 0) return null;
        if (s[0] == 0xe5 or isLong(s) or s[11] & Attr.volume != 0 or (subdir and i < 2 and isDot(s))) continue;
        if (!nameless(&showShort(s))) continue;
        // It may have a long name.
        var first: usize = i;
        while (first > 0 and isLong(&slots[first - 1])) first -= 1;
        if (longName(slots[first..i], s) == null) return @intCast(i);
    }
    return null;
}

pub fn isDot(s: *const Slot) bool {
    return std.mem.eql(u8, s[0..11], ".          ") or std.mem.eql(u8, s[0..11], "..         ");
}

const Long = struct { units: names.Units, slots: u32 };

/// The long name in the slots that end right before `short`, if they are whole, belong to it
/// and make a name that can be used.
fn longName(before: []const Slot, short: *const Slot) ?Long {
    const sum = shortSum(short[0..11]);
    var l: Long = .{ .units = .{}, .slots = 0 };
    var ended = false;
    while (true) {
        if (l.slots == before.len or l.slots == 20) return null;
        l.slots += 1;
        const s = &before[before.len - l.slots];
        if (s[0] & 0x3f != l.slots or s[0] & 0x80 != 0 or s[12] != 0 or s[13] != sum or rd(u16, s, 26) != 0) return null;
        for (long_at) |at| {
            const c = rd(u16, s, at);
            if (ended) {
                if (c != 0xffff) return null;
            } else if (c == 0) {
                ended = true;
            } else {
                if (l.units.len == names.max_units) return null;
                l.units.buf[l.units.len] = c;
                l.units.len += 1;
            }
        }
        if (s[0] & 0x40 != 0) break;
        if (ended) return null;
    }
    // A slot that adds nothing is not written by anyone.
    if (l.units.len <= (l.slots - 1) * 13) return null;
    var buf: [names.max_bytes]u8 = undefined;
    if (!names.safe(names.toUtf8(&buf, l.units.slice()))) return null;
    return l;
}

/// The slots of a long name, last part first, as they lie on the disk. Returns how many.
pub fn putLong(out: *[20]Slot, units: []const u16, short: *const [11]u8) u32 {
    const n: u32 = @intCast(ceilDiv(usize, units.len, 13));
    const sum = shortSum(short);
    for (0..n) |k| {
        const s = &out[n - 1 - k];
        s.* = @splat(0);
        s[0] = @intCast(k + 1 | @as(usize, if (k + 1 == n) 0x40 else 0));
        s[11] = Attr.long_name;
        s[13] = sum;
        for (long_at, 0..) |at, j| {
            const i = k * 13 + j;
            wr(u16, s, at, if (i < units.len) units[i] else if (i == units.len) 0 else 0xffff);
        }
    }
    return n;
}

pub const Short = struct {
    raw: [11]u8 = @splat(' '),
    /// The case bits of byte 12.
    case: u8 = 0,
    /// It says all there is to say, so that no long name is needed.
    exact: bool = false,
    /// Characters were left out or replaced, so that it needs a number.
    lossy: bool = false,
};

fn shortChar(c: u16) ?u8 {
    if (c > 0x7e or c <= 0x20) return null;
    const b: u8 = @intCast(c);
    if (std.ascii.isAlphanumeric(b)) return std.ascii.toUpper(b);
    return if (std.mem.indexOfScalar(u8, "$%'-_@~`!(){}^#&", b) != null) b else null;
}

/// The short name for a name that `names.Units.new` took.
pub fn makeShort(units: []const u16) Short {
    var s: Short = .{};
    // The last dot separates, unless there is nothing before it.
    const lead = for (units, 0..) |c, i| {
        if (c != '.' and c != ' ') break i;
    } else units.len;
    const dot: usize = if (std.mem.lastIndexOfScalar(u16, units, '.')) |d| (if (d > lead) d else units.len) else units.len;
    s.lossy = lead != 0;
    var cases: [2]u2 = .{ 0, 0 };
    const limits = [2]usize{ 8, 3 };
    for ([2][]const u16{ units[lead..dot], units[@min(dot + 1, units.len)..] }, 0..) |part, k| {
        var n: usize = 0;
        for (part) |c| {
            if (c == '.' or c == ' ') {
                s.lossy = true;
                continue;
            }
            if (n == limits[k]) {
                s.lossy = true;
                break;
            }
            const b = shortChar(c) orelse b: {
                s.lossy = true;
                break :b '_';
            };
            if (c >= 'a' and c <= 'z') cases[k] |= 1;
            if (c >= 'A' and c <= 'Z') cases[k] |= 2;
            s.raw[k * 8 + n] = b;
            n += 1;
        }
    }
    if (s.raw[0] == ' ') {
        s.raw[0] = '_';
        s.lossy = true;
    }
    if (cases[0] == 1) s.case |= 0x08;
    if (cases[1] == 1) s.case |= 0x10;
    s.exact = !s.lossy and cases[0] != 3 and cases[1] != 3;
    if (!s.exact) s.case = 0;
    return s;
}

/// The same short name with "~n" at its end; from the fifth on with a number made of the
/// long name in it, as Windows does, so that thousands of alike names do not mean thousands
/// of tries.
pub fn numbered(short: *const [11]u8, units: []const u16, n: u32) [11]u8 {
    var out = short.*;
    var tail: [8]u8 = undefined;
    var keep: usize = 8;
    const t = if (n <= 4)
        std.fmt.bufPrint(&tail, "~{d}", .{n}) catch unreachable // zig-lens-ignore: CATCH-UNREACHABLE two characters
    else t: {
        const hash = std.hash.Fnv1a_32.hash(std.mem.sliceAsBytes(units)) +% (n - 5) / 9 *% 0x9e37;
        keep = 2;
        break :t std.fmt.bufPrint(&tail, "{X:0>4}~{d}", .{ @as(u16, @truncate(hash ^ hash >> 16)), (n - 5) % 9 + 1 }) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE six characters
    };
    const base = std.mem.trimEnd(u8, short[0..@min(keep, 8 - t.len)], " ").len;
    @memset(out[base..8], ' ');
    @memcpy(out[base..][0..t.len], t);
    return out;
}

test "time: both ways, and against dates of the C library" {
    // date -u -d ... +%s
    for ([_]struct { i64, u16, u16 }{
        .{ 315532800, 0x0021, 0 },
        .{ 951782400, (20 << 9) | (2 << 5) | 29, 0 },
        .{ 1700000000, (43 << 9) | (11 << 5) | 14, (22 << 11) | (13 << 5) | 10 },
        .{ 4354819198, (127 << 9) | (12 << 5) | 31, (23 << 11) | (59 << 5) | 29 },
    }) |c| {
        const t: Time = .fromUnix(c[0]);
        try std.testing.expectEqual(c[1], t.date);
        try std.testing.expectEqual(c[2], t.time);
        try std.testing.expectEqual(@as(?i64, c[0]), t.toUnix());
    }
    try std.testing.expectEqual(@as(?i64, null), (Time{}).toUnix());
    try std.testing.expectEqual(@as(?i64, null), (Time{ .date = 45 << 9 | 2 << 5 | 29 }).toUnix());
    var s: i64 = Time.first;
    while (s <= Time.last) : (s += 86400 * 3 + 7201) try std.testing.expectEqual(@as(?i64, s), Time.fromUnix(s).toUnix());
}

test "short names" {
    const cases = [_]struct { []const u8, *const [11]u8, u8, bool, bool }{
        .{ "README.TXT", "README  TXT", 0, true, false },
        .{ "readme.txt", "README  TXT", 0x18, true, false },
        .{ "Readme.txt", "README  TXT", 0, false, false },
        .{ "KERNEL.img", "KERNEL  IMG", 0x10, true, false },
        .{ "a.tar.gz", "ATAR    GZ ", 0, false, true },
        .{ ".profile", "PROFILE    ", 0, false, true },
        .{ "The quick brown.fox", "THEQUICKFOX", 0, false, true },
        .{ "a+b=c", "A_B_C      ", 0, false, true },
        .{ "é", "_          ", 0, false, true },
    };
    for (cases) |c| {
        const u: names.Units = try .new(c[0]);
        const s = makeShort(u.slice());
        try std.testing.expectEqualStrings(c[1], &s.raw);
        try std.testing.expectEqual(c[2], s.case);
        try std.testing.expectEqual(c[3], s.exact);
        try std.testing.expectEqual(c[4], s.lossy);
    }
    // The specification's example.
    const u: names.Units = try .new("The quick brown.fox");
    const s = makeShort(u.slice());
    try std.testing.expectEqualStrings("THEQUI~1FOX", &numbered(&s.raw, u.slice(), 1));
}
