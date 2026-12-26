//! What ISO 9660 (ECMA-119), Joliet and El Torito put on the disk.

const std = @import("std");
const rd = @import("bytes.zig").rd;

pub const sector = 2048;
/// The first volume descriptor. What comes before is not the filesystem's.
pub const first_descriptor = 16;
/// Linux looks no further than this many either.
pub const max_descriptors = 84;

pub const Flags = struct {
    pub const hidden = 1;
    pub const directory = 2;
    pub const associated = 4;
    /// The file goes on in the next record.
    pub const more = 0x80;
};

/// A number that is there twice, the second time with its most significant byte first.
pub fn both(comptime T: type, b: []const u8, off: usize) struct { value: T, agree: bool } {
    const v = rd(T, b, off);
    return .{ .value = v, .agree = v == std.mem.readInt(T, b[off + @sizeOf(T) ..][0..@sizeOf(T)], .big) };
}

/// One entry of a directory. Slices point into the sector it was read from.
pub const Record = struct {
    pub const min_len = 33;

    len: u8,
    /// Blocks before the contents.
    xattr: u8,
    extent: u32,
    size: u32,
    date: [7]u8,
    flags: u8,
    unit: u8,
    gap: u8,
    name: []const u8,
    system: []const u8,
    /// Both forms of every number say the same.
    agree: bool,

    /// `b` begins with the record and has all that is left of its sector. Null if it makes no sense.
    pub fn parse(b: []const u8) ?Record {
        const len = b[0];
        if (len <= min_len or len > b.len) return null;
        const name_len = b[32];
        if (name_len == 0 or name_len > len - min_len) return null;
        const extent = both(u32, b, 2);
        const size = both(u32, b, 10);
        const volume = both(u16, b, 28);
        // A name of even length has a byte behind it, for what follows to begin at an even place.
        const system = @min(len, min_len + @as(usize, name_len) + @intFromBool(name_len % 2 == 0));
        return .{
            .len = len,
            .xattr = b[1],
            .extent = extent.value,
            .size = size.value,
            .date = b[18..25].*,
            .flags = b[25],
            .unit = b[26],
            .gap = b[27],
            .name = b[min_len..][0..name_len],
            .system = b[system..len],
            .agree = extent.agree and size.agree and volume.agree,
        };
    }

    pub fn isDir(r: *const Record) bool {
        return r.flags & Flags.directory != 0;
    }
    /// The directory itself, or the one above it.
    pub fn isDot(r: *const Record) bool {
        return r.name.len == 1 and r.name[0] < 2;
    }
    pub fn start(r: *const Record) u64 {
        return @as(u64, r.extent) + r.xattr;
    }
};

pub const Descriptor = struct {
    /// Joliet: names are UCS-2.
    joliet: bool,
    label: [32]u8,
    blocks: u32,
    block_size: u16,
    path_size: u32,
    path_le: u32,
    path_be: u32,
    root: [34]u8,
    created: [17]u8,
    agree: bool,

    pub fn parse(b: *const [sector]u8) Descriptor {
        const blocks = both(u32, b, 80);
        const block_size = both(u16, b, 128);
        const path_size = both(u32, b, 132);
        return .{
            .joliet = b[0] == 2 and b[88] == '%' and b[89] == '/' and (b[90] == '@' or b[90] == 'C' or b[90] == 'E'),
            .label = b[40..72].*,
            .blocks = blocks.value,
            .block_size = block_size.value,
            .path_size = path_size.value,
            .path_le = rd(u32, b, 140),
            .path_be = std.mem.readInt(u32, b[148..152], .big),
            .root = b[156..190].*,
            .created = b[813..830].*,
            .agree = blocks.agree and block_size.agree and path_size.agree,
        };
    }
};

fn seconds(year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8, zone: u8) ?i64 {
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return null;
    // March is the first month, so that a leap day is the last of its year.
    const y = if (month > 2) year else year - 1;
    const m: i64 = @mod(@as(i64, month) + 9, 12);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1 - 719468;
    // In quarters of an hour east of Greenwich; other values mean nothing.
    const z: i8 = @bitCast(zone);
    const east: i64 = if (z >= -52 and z <= 52) z else 0;
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second - east * 900;
}

/// Seconds since 1970, of a record. Null if there is no such time.
pub fn shortDate(b: *const [7]u8) ?i64 {
    return seconds(1900 + @as(i64, b[0]), b[1], b[2], b[3], b[4], b[5], b[6]);
}

/// Of a volume, in digits.
pub fn longDate(b: *const [17]u8) ?i64 {
    var n: [7]u16 = undefined;
    for (&n, [_]usize{ 0, 4, 6, 8, 10, 12, 14 }, [_]usize{ 4, 2, 2, 2, 2, 2, 2 }) |*x, at, len| {
        x.* = 0;
        for (b[at..][0..len]) |c| {
            if (c < '0' or c > '9') return null;
            x.* = x.* * 10 + (c - '0');
        }
    }
    if (n[0] == 0) return null;
    return seconds(n[0], @intCast(n[1]), @intCast(n[2]), @intCast(n[3]), @intCast(n[4]), @intCast(n[5]), b[16]);
}

/// A name without Rock Ridge or Joliet, as Linux shows it: in lower case, without version 1.
pub fn plainName(out: *[255]u8, name: []const u8) []const u8 {
    var n = name;
    if (std.mem.indexOfScalar(u8, n, 0)) |i| n = n[0..i];
    if (std.mem.endsWith(u8, n, ".;1")) {
        n = n[0 .. n.len - 3];
    } else if (std.mem.endsWith(u8, n, ";1")) n = n[0 .. n.len - 2];
    for (out[0..n.len], n) |*o, c| o.* = if (c == ';' or c == '/') '.' else std.ascii.toLower(c);
    return out[0..n.len];
}

/// El Torito: something a machine can start from.
pub const Boot = struct {
    /// 0 is x86, 1 PowerPC, 2 Mac, 0xef EFI.
    platform: u8,
    bootable: bool,
    /// 0 is none, 1 to 3 are floppy disks, 4 is a hard disk.
    media: u8,
    /// Where x86 loads it, in units of 16 bytes; 0 is the usual place.
    segment: u16,
    /// Of 512 bytes.
    sectors: u16,
    /// Of 2048 bytes.
    at: u32,

    pub fn parse(platform: u8, e: *const [32]u8) Boot {
        return .{
            .platform = platform,
            .bootable = e[0] == 0x88,
            .media = e[1] & 0xf,
            .segment = rd(u16, e, 2),
            .sectors = rd(u16, e, 6),
            .at = rd(u32, e, 8),
        };
    }
};

/// The entry that a boot catalog begins with.
pub fn validBoot(e: *const [32]u8) bool {
    var sum: u16 = 0;
    for (0..16) |i| sum +%= rd(u16, e, i * 2);
    return e[0] == 1 and e[30] == 0x55 and e[31] == 0xaa and sum == 0;
}

test "ISO 9660: times" {
    const t = std.testing;
    // `date -d ... +%s` gives these.
    try t.expectEqual(1782907445, shortDate(&.{ 126, 7, 1, 12, 4, 5, 0 }));
    try t.expectEqual(1782907445 - 7200, shortDate(&.{ 126, 7, 1, 12, 4, 5, 8 }));
    try t.expectEqual(1782907445 + 18000, shortDate(&.{ 126, 7, 1, 12, 4, 5, @bitCast(@as(i8, -20)) }));
    try t.expectEqual(1782907445, shortDate(&.{ 126, 7, 1, 12, 4, 5, 100 }));
    try t.expectEqual(951782400, shortDate(&.{ 100, 2, 29, 0, 0, 0, 0 }));
    try t.expectEqual(-2208988800, shortDate(&.{ 0, 1, 1, 0, 0, 0, 0 }));
    try t.expectEqual(null, shortDate(&@splat(0)));
    try t.expectEqual(1782907445, longDate("2026070112040500\x00"));
    try t.expectEqual(null, longDate("0000000000000000\x00"));
    try t.expectEqual(null, longDate("2026 70112040500\x00"));
}

test "ISO 9660: names as Linux shows them" {
    var buf: [255]u8 = undefined;
    for ([_][2][]const u8{ .{ "README.TXT;1", "readme.txt" }, .{ "FILE.;1", "file" }, .{ "FOO;2", "foo.2" }, .{ "DIR", "dir" }, .{ "A/B", "a.b" }, .{ "A\x00B", "a" }, .{ ";1", "" } }) |x|
        try std.testing.expectEqualStrings(x[1], plainName(&buf, x[0]));
}
