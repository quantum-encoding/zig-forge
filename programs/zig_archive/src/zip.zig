//! ZIP, after PKWARE's APPNOTE.TXT 6.3.10: stored, deflated and Zstandard entries, ZIP64,
//! data descriptors.
//!
//! Reading goes by the directory at the end, so it needs an input that can be read anywhere
//! (`Source`). What the directory says of an entry has to agree with what stands before and
//! behind the entry's data, no byte belongs to two entries, and where programs would find
//! different directories in a file, the file is refused.

const std = @import("std");
const zig_inflate = @import("zig_inflate");
const zstd = @import("zig_zstd");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    /// No end record: not a ZIP archive, or not all of one.
    NotZip,
    /// The directory or a local header makes no sense.
    BadHeader,
    /// Programs would disagree on what this is: the directory contradicts what stands with an
    /// entry's data, or there are two directories to choose from.
    Ambiguous,
    /// Entries share bytes with each other or with the directory.
    Overlap,
    /// Something follows the archive.
    TrailingData,
    /// Something is larger than the options allow.
    LimitExceeded,
    /// An archive in several files, or a compression method other than 0, 8 and 93.
    Unsupported,
    Encrypted,
    /// The compressed data makes no sense, or needs too large a window.
    Corrupt,
    /// The data ends too early.
    Truncated,
    /// More or less data than the entry announces.
    WrongSize,
    BadChecksum,
    /// The caller's function failed.
    ReadFailed,
    OutOfMemory,
};

/// The bytes of an archive.
pub const Source = struct {
    ctx: *anyopaque,
    size: u64,
    /// Fill all of `buf` from `at`. Only asked for bytes within `size`.
    readAt: *const fn (ctx: *anyopaque, at: u64, buf: []u8) error{ReadFailed}!void,

    fn get(s: Source, at: u64, buf: []u8) error{ ReadFailed, Truncated }!void {
        if (at > s.size or buf.len > s.size - at) return error.Truncated;
        if (buf.len > 0) try s.readAt(s.ctx, at, buf);
    }

    /// An archive that is all in memory.
    pub fn fixed(bytes: *const []const u8) Source {
        const F = struct {
            fn at(ctx: *anyopaque, from: u64, buf: []u8) error{ReadFailed}!void {
                const b: *const []const u8 = @ptrCast(@alignCast(ctx));
                const start = std.math.cast(usize, from) orelse return error.ReadFailed;
                @memcpy(buf, b.*[start..][0..buf.len]);
            }
        };
        return .{ .ctx = @ptrCast(@constCast(bytes)), .size = bytes.len, .readAt = F.at };
    }
};

const sig_local = 0x04034b50;
const sig_central = 0x02014b50;
const sig_end = 0x06054b50;
const sig_end64 = 0x06064b50;
const sig_locator = 0x07064b50;
const sig_descriptor = 0x08074b50;
const end_len = 22;
const end64_len = 56;
const locator_len = 20;
const local_len = 30;
const central_len = 46;

const flag_encrypted = 1 << 0;
const flag_descriptor = 1 << 3;
const flag_utf8 = 1 << 11;
/// The directory itself is encrypted, and local headers are masked.
const flag_masked = 1 << 13;

const all16 = std.math.maxInt(u16);
const all32 = std.math.maxInt(u32);

const field_zip64 = 1;
const field_ntfs = 0x000a;
const field_time = 0x5455;
const field_old_time = 0x5855;
const field_name = 0x7075;

pub const Method = enum(u16) { stored = 0, deflate = 8, zstd = 93, _ };

fn le(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

pub const Kind = enum {
    file,
    dir,
    symlink,
    /// A device, a pipe, or a name with a slash at the end for what is no directory.
    other,
};

pub const Entry = struct {
    /// As UTF-8 where the archive tells how to read it. It may be absolute, hold ".." or end
    /// in a slash.
    name: []const u8,
    raw_name: []const u8,
    comment: []const u8,
    /// The extra fields in the directory; `field` finds one.
    extra: []const u8,
    method: Method,
    size: u64,
    compressed: u64,
    crc: u32,
    flags: u16,
    /// Date and time as MS-DOS has them, in an unknown time zone. `DosTime` takes it apart.
    dos: u32,
    /// The system that the attributes are for: 0 MS-DOS, 3 Unix, 19 macOS.
    host: u8,
    external: u32,
    /// Where the local header is, from the start of the file.
    offset: u64,
    /// The first byte behind it that belongs to something else.
    limit: u64,

    pub fn encrypted(e: *const Entry) bool {
        return e.flags & flag_encrypted != 0;
    }

    /// The st_mode that the entry was made with, if by a system that has one.
    pub fn mode(e: *const Entry) ?u16 {
        if (e.host != 3 and e.host != 19) return null;
        const m: u16 = @truncate(e.external >> 16);
        return if (m == 0) null else m;
    }

    pub fn kind(e: *const Entry) Kind {
        const slash = e.name.len > 0 and e.name[e.name.len - 1] == '/';
        const t = (e.mode() orelse 0) & 0o170000;
        if (slash) return if (e.size == 0 and (t == 0 or t == 0o040000)) .dir else .other;
        return switch (t) {
            0, 0o100000 => .file,
            0o120000 => .symlink,
            // Some programs leave out the slash.
            0o040000 => if (e.size == 0) .dir else .other,
            else => .other,
        };
    }

    /// Seconds since 1970 UTC, when an extra field has them.
    pub fn mtime(e: *const Entry) ?i64 {
        if (field(e.extra, field_time)) |b| if (b.len >= 5 and b[0] & 1 != 0) return le(i32, b, 1);
        if (field(e.extra, field_old_time)) |b| if (b.len >= 8) return le(i32, b, 4);
        if (field(e.extra, field_ntfs)) |b| if (b.len >= 32 and le(u16, b, 4) == 1 and le(u16, b, 6) >= 8) {
            // In units of 100 ns since 1601.
            return @as(i64, @intCast(le(u64, b, 8) / 10_000_000)) - 11_644_473_600;
        };
        return null;
    }
};

/// The contents of the extra field `id`, the first if there are several. A list that is
/// damaged ends at the damage; some programs fill up with zeros.
pub fn field(extra: []const u8, id: u16) ?[]const u8 {
    var b = extra;
    while (b.len >= 4) {
        const n = le(u16, b, 2);
        if (n > b.len - 4) return null;
        if (le(u16, b, 0) == id) return b[4..][0..n];
        b = b[4 + @as(usize, n) ..];
    }
    return null;
}

/// How often the extra field `id` is there.
fn occurrences(extra: []const u8, id: u16) usize {
    var b = extra;
    var k: usize = 0;
    while (b.len >= 4) {
        const n = le(u16, b, 2);
        if (n > b.len - 4) break;
        k += @intFromBool(le(u16, b, 0) == id);
        b = b[4 + @as(usize, n) ..];
    }
    return k;
}

/// Date and time of MS-DOS, made valid where they are not.
pub const DosTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    pub fn from(d: u32) DosTime {
        return .{
            .year = 1980 + @as(u16, @truncate(d >> 25)),
            .month = std.math.clamp(@as(u8, @truncate(d >> 21 & 15)), 1, 12),
            .day = @max(@as(u8, @truncate(d >> 16 & 31)), 1),
            .hour = @min(@as(u8, @truncate(d >> 11 & 31)), 23),
            .minute = @min(@as(u8, @truncate(d >> 5 & 63)), 59),
            .second = @min(@as(u8, @truncate(d & 31)) * 2, 58),
        };
    }

    /// Seconds since 1970 as if the time were UTC.
    pub fn seconds(t: DosTime) i64 {
        const days = daysTo(t.year, t.month) + t.day - 1;
        return ((days * 24 + t.hour) * 60 + t.minute) * 60 + t.second;
    }

    /// What is outside 1980 to 2107 becomes the nearest end.
    fn pack(sec: i64) u32 {
        const first = 315_532_800;
        const last = 4_354_819_198;
        const s: u64 = @intCast(std.math.clamp(sec, first, last));
        const day = std.time.epoch.EpochSeconds{ .secs = s };
        const y = day.getEpochDay().calculateYearDay();
        const m = y.calculateMonthDay();
        const c = day.getDaySeconds();
        return @as(u32, y.year - 1980) << 25 | @as(u32, m.month.numeric()) << 21 | @as(u32, m.day_index + 1) << 16 |
            @as(u32, c.getHoursIntoDay()) << 11 | @as(u32, c.getMinutesIntoHour()) << 5 | c.getSecondsIntoMinute() / 2;
    }

    /// Days from 1970 to the first of a month.
    fn daysTo(year: u16, month: u8) i64 {
        const before = [12]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
        const y: i64 = year;
        const leaps = @divFloor(y - 1, 4) - @divFloor(y - 1, 100) + @divFloor(y - 1, 400) - 477;
        const leap = month > 2 and (@mod(y, 4) == 0 and @mod(y, 100) != 0 or @mod(y, 400) == 0);
        return (y - 1970) * 365 + leaps + before[month - 1] + @intFromBool(leap);
    }
};

// ── Reading ─────────────────────────────────────────────────────────────────

pub const Options = struct {
    /// Largest directory, in bytes. It is held in memory, with about five times as much for
    /// the entries.
    max_directory: u32 = 64 << 20,
    max_entries: u32 = 1 << 20,
    /// Largest window of a Zstandard entry, which is memory while it is read.
    max_window: u32 = 1 << 27,
    /// Take an archive with something behind it. Programs may then find another end than this.
    allow_trailing: bool = false,
};

pub const Reader = struct {
    src: Source,
    options: Options,
    arena: std.heap.ArenaAllocator,
    /// In the directory's order.
    entries: []const Entry = &.{},
    comment: []const u8 = "",
    /// Bytes before the archive, such as a program that unpacks it.
    before: u64 = 0,
    /// Where the directory begins.
    directory: u64 = 0,

    /// Read the directory and check it. Close with `deinit`.
    pub fn init(gpa: Allocator, src: Source, options: Options) Error!Reader {
        var z: Reader = .{ .src = src, .options = options, .arena = .init(gpa) };
        errdefer z.arena.deinit();
        try z.open();
        return z;
    }

    pub fn deinit(z: *Reader) void {
        z.arena.deinit();
        z.* = undefined;
    }

    /// The entry with this name. Two of them are an error, as programs differ in which they
    /// take.
    pub fn find(z: *const Reader, name: []const u8) error{Ambiguous}!?*const Entry {
        var found: ?*const Entry = null;
        for (z.entries) |*e| if (std.mem.eql(u8, e.name, name)) {
            if (found != null) return error.Ambiguous;
            found = e;
        };
        return found;
    }

    /// All of an entry's contents, if they are at most `max` bytes.
    pub fn readAlloc(z: *const Reader, gpa: Allocator, e: *const Entry, max: usize) Error![]u8 {
        if (e.size > max) return error.LimitExceeded;
        const c = try Contents.open(gpa, z, e);
        defer c.close();
        // The size is the archive's claim, so memory grows with what is there.
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        while (true) {
            try list.ensureUnusedCapacity(gpa, 1);
            const n = try c.read(list.unusedCapacitySlice());
            if (n == 0) return list.toOwnedSlice(gpa);
            list.items.len += n;
        }
    }

    /// How many bytes between the start of the archive and its directory belong to no entry.
    /// The directory does not tell of them, but a program that reads from the front may find
    /// entries there. This reads every local header.
    pub fn unlisted(z: *const Reader) Error!u64 {
        var used: u64 = 0;
        for (z.entries) |*e| {
            const p = try z.locate(e);
            used += p.end - e.offset;
        }
        return z.directory - z.before - used;
    }

    fn open(z: *Reader) Error!void {
        const a = z.arena.allocator();
        const src = z.src;
        const end = try findEnd(a, src, z.options.allow_trailing);
        const e = end.record;
        var count: u64 = le(u16, e, 10);
        var size: u64 = le(u32, e, 12);
        var offset: u64 = le(u32, e, 16);
        var dir_end = end.at;
        const big = try findEnd64(src, end.at);
        if (big) |x| {
            // A field that is not all ones has to say the same in both records.
            if (count != all16 and count != x.count or size != all32 and size != x.size or
                offset != all32 and offset != x.offset) return error.Ambiguous;
            count = x.count;
            size = x.size;
            offset = x.offset;
            dir_end = x.at;
        } else if (le(u16, e, 4) != 0 or le(u16, e, 6) != 0 or le(u16, e, 8) != count) return error.Unsupported;

        if (size > dir_end or offset > dir_end - size) return error.BadHeader;
        if (size > z.options.max_directory) return error.LimitExceeded;
        // Bytes put in front move everything, and the directory still ends at its end record.
        const dir_at = dir_end - size;
        z.before = dir_at - offset;
        z.directory = dir_at;
        if (z.before > 0) {
            // Some programs go by the offset all the same.
            var s: [4]u8 = undefined;
            try src.get(offset, &s);
            if (le(u32, &s, 0) == sig_central) return error.Ambiguous;
        }

        const dir = try a.alloc(u8, @intCast(size));
        try src.get(dir_at, dir);
        var n: usize = 0;
        var at: usize = 0;
        while (at < dir.len) : (n += 1) at += try centralLen(dir[at..]);
        // Programs without ZIP64 count modulo 65536.
        if (if (big != null) n != count else n % 65536 != count) return error.BadHeader;
        if (n > z.options.max_entries) return error.LimitExceeded;

        const entries = try a.alloc(Entry, n);
        at = 0;
        for (entries) |*x| {
            const len = try centralLen(dir[at..]);
            x.* = try parseCentral(a, dir[at..][0..len], z.before, dir_at);
            at += len;
        }
        try separate(a, entries, z.before, dir_at);
        z.entries = entries;
        z.comment = end.comment;
    }

    const Place = struct { start: u64, end: u64 };

    /// Where the data of an entry is, and where what belongs to the entry ends, once all that
    /// stands there agrees with the directory.
    fn locate(z: *const Reader, e: *const Entry) Error!Place {
        var h: [local_len]u8 = undefined;
        z.src.get(e.offset, &h) catch |x| return if (x == error.Truncated) error.BadHeader else x;
        if (le(u32, &h, 0) != sig_local) return error.BadHeader;
        const flags = le(u16, &h, 6);
        const n = le(u16, &h, 26);
        const extra_len = le(u16, &h, 28);
        if (n != e.raw_name.len or le(u16, &h, 8) != @intFromEnum(e.method) or
            (flags ^ e.flags) & (flag_encrypted | flag_utf8 | flag_masked) != 0) return error.Ambiguous;
        const start = e.offset + local_len + n + extra_len;
        if (start > e.limit or e.compressed > e.limit - start) return error.Overlap;

        // The name in pieces, so that no memory is needed.
        var buf: [256]u8 = undefined;
        var at: usize = 0;
        while (at < n) {
            const b = buf[0..@min(buf.len, n - at)];
            try z.src.get(e.offset + local_len + at, b);
            if (!std.mem.eql(u8, b, e.raw_name[at..][0..b.len])) return error.Ambiguous;
            at += b.len;
        }

        const later = flags & flag_descriptor != 0;
        const crc = le(u32, &h, 14);
        var sizes = [2]u64{ le(u32, &h, 22), le(u32, &h, 18) };
        const extra_at = e.offset + local_len + n;
        const big = try z.localField(extra_at, start, field_zip64);
        if (sizes[0] == all32 or sizes[1] == all32) if (big) |f| {
            var p = f.at;
            for (&sizes) |*s| if (s.* == all32) {
                var b: [8]u8 = undefined;
                if (f.at + f.len - p < 8) return error.BadHeader;
                try z.src.get(p, &b);
                s.* = le(u64, &b, 0);
                p += 8;
            };
        };
        // With a descriptor these may be zero.
        const given = [3]u64{ sizes[0], sizes[1], crc };
        for (given, [3]u64{ e.size, e.compressed, e.crc }) |x, want| if (x != want and !(later and x == 0)) return error.Ambiguous;
        // Info-ZIP takes the name from here.
        if (try z.localField(extra_at, start, field_name)) |f| {
            const c = field(e.extra, field_name) orelse return error.Ambiguous;
            if (f.len != c.len) return error.Ambiguous;
            at = 0;
            while (at < f.len) {
                const b = buf[0..@min(buf.len, f.len - at)];
                try z.src.get(f.at + at, b);
                if (!std.mem.eql(u8, b, c[at..][0..b.len])) return error.Ambiguous;
                at += b.len;
            }
        }

        const end = start + e.compressed;
        return .{ .start = start, .end = if (later) end + try z.descriptor(e, end, big != null) else end };
    }

    const Found = struct { at: u64, len: u16 };

    /// The extra field `id` of a local header. Twice the same is refused, for some.
    fn localField(z: *const Reader, from: u64, to: u64, id: u16) Error!?Found {
        var at = from;
        var found: ?Found = null;
        while (to - at >= 4) {
            var b: [4]u8 = undefined;
            try z.src.get(at, &b);
            const n = le(u16, &b, 2);
            if (n > to - at - 4) break;
            if (le(u16, &b, 0) == id) {
                if (found != null) return error.Ambiguous;
                found = .{ .at = at + 4, .len = n };
            }
            at += 4 + @as(u64, n);
        }
        return found;
    }

    /// The length of the descriptor at `at`, whose numbers have to be those of the directory.
    /// Its signature is optional, and programs differ in when its sizes have 8 bytes.
    fn descriptor(z: *const Reader, e: *const Entry, at: u64, big: bool) Error!u64 {
        var b: [24]u8 = undefined;
        const n: usize = @intCast(@min(b.len, e.limit - at));
        try z.src.get(at, b[0..n]);
        for ([2]bool{ big, !big }) |wide| for ([2]usize{ 4, 0 }) |sig| {
            const size: usize = if (wide) 8 else 4;
            const len = sig + 4 + 2 * size;
            if (n < len or sig > 0 and le(u32, &b, 0) != sig_descriptor or le(u32, &b, sig) != e.crc) continue;
            const compressed = if (wide) le(u64, &b, sig + 4) else le(u32, &b, sig + 4);
            const plain = if (wide) le(u64, &b, sig + 4 + size) else le(u32, &b, sig + 4 + size);
            if (compressed == e.compressed and plain == e.size) return len;
        };
        return error.Ambiguous;
    }
};

/// The length of a header in the directory with all that belongs to it.
fn centralLen(b: []const u8) Error!usize {
    if (b.len < central_len or le(u32, b, 0) != sig_central) return error.BadHeader;
    const n = central_len + @as(usize, le(u16, b, 28)) + le(u16, b, 30) + le(u16, b, 32);
    return if (n > b.len) error.BadHeader else n;
}

fn parseCentral(a: Allocator, b: []const u8, before: u64, dir_at: u64) Error!Entry {
    const n: usize = le(u16, b, 28);
    const x: usize = le(u16, b, 30);
    var e: Entry = .{
        .name = "",
        .raw_name = b[central_len..][0..n],
        .extra = b[central_len + n ..][0..x],
        .comment = b[central_len + n + x ..],
        .host = b[5],
        .flags = le(u16, b, 8),
        .method = @enumFromInt(le(u16, b, 10)),
        .dos = @as(u32, le(u16, b, 14)) << 16 | le(u16, b, 12),
        .crc = le(u32, b, 16),
        .compressed = le(u32, b, 20),
        .size = le(u32, b, 24),
        .external = le(u32, b, 38),
        .offset = le(u32, b, 42),
        .limit = dir_at,
    };
    if (e.flags & flag_masked != 0) return error.Encrypted;
    if (occurrences(e.extra, field_zip64) > 1 or occurrences(e.extra, field_name) > 1) return error.Ambiguous;
    var disk: u32 = le(u16, b, 34);
    // Without the field, all ones are a number like others.
    if (field(e.extra, field_zip64)) |f| {
        var g = f;
        inline for (.{ "size", "compressed", "offset" }) |k| if (@field(e, k) == all32) {
            if (g.len < 8) return error.BadHeader;
            @field(e, k) = le(u64, g, 0);
            g = g[8..];
        };
        if (disk == all16) {
            if (g.len < 4) return error.BadHeader;
            disk = le(u32, g, 0);
        }
    }
    if (disk != 0) return error.Unsupported;
    e.offset = std.math.add(u64, e.offset, before) catch return error.BadHeader;
    e.name = try readableName(a, &e);
    // Some programs would cut the name there.
    if (e.name.len == 0 or std.mem.indexOfScalar(u8, e.raw_name, 0) != null or std.mem.indexOfScalar(u8, e.name, 0) != null) return error.BadHeader;
    if (secondName(&e)) |other| if (!sameName(&e, other)) return error.Ambiguous;
    return e;
}

const End = struct { at: u64, record: *const [end_len]u8, comment: []const u8 };

/// The end record, whose comment has to reach to the end of the file. The comment can hold
/// anything, even something that looks like another end record; then programs disagree.
fn findEnd(a: Allocator, src: Source, allow_trailing: bool) Error!End {
    if (src.size < end_len) return error.NotZip;
    const n: usize = @intCast(@min(src.size, end_len + all16));
    const tail = try a.alloc(u8, n);
    const from = src.size - n;
    try src.get(from, tail);
    var last: ?usize = null;
    var i = n - end_len + 1;
    while (i > 0) {
        i -= 1;
        if (tail[i] != 'P' or le(u32, tail, i) != sig_end) continue;
        if (last == null) last = i else if (i + end_len + le(u16, tail, i + 20) == n) return error.Ambiguous;
    }
    const at = last orelse return error.NotZip;
    const rest = tail[at + end_len ..];
    const len = le(u16, tail, at + 20);
    if (len > rest.len) return error.NotZip;
    if (len < rest.len and !allow_trailing) return error.TrailingData;
    return .{ .at = from + at, .record = tail[at..][0..end_len], .comment = rest[0..len] };
}

/// The end record of ZIP64, if its locator stands before the end record.
fn findEnd64(src: Source, end_at: u64) Error!?struct { at: u64, count: u64, size: u64, offset: u64 } {
    if (end_at < locator_len + end64_len) return null;
    const locator_at = end_at - locator_len;
    var l: [locator_len]u8 = undefined;
    try src.get(locator_at, &l);
    if (le(u32, &l, 0) != sig_locator) return null;
    if (le(u32, &l, 4) != 0 or le(u32, &l, 16) > 1) return error.Unsupported;
    var b: [end64_len]u8 = undefined;
    // What was put in front moved it, so the place where it usually is counts as well.
    const usual = locator_at - end64_len;
    var at = le(u64, &l, 8);
    for (0..2) |_| {
        if (at <= usual) {
            try src.get(at, &b);
            if (le(u32, &b, 0) == sig_end64) break;
        }
        at = usual;
    } else return error.BadHeader;
    const len = std.math.add(u64, le(u64, &b, 4), 12) catch return error.BadHeader;
    if (len < end64_len or len != locator_at - at) return error.BadHeader;
    if (le(u32, &b, 16) != 0 or le(u32, &b, 20) != 0 or le(u64, &b, 24) != le(u64, &b, 32)) return error.Unsupported;
    return .{ .at = at, .count = le(u64, &b, 32), .size = le(u64, &b, 40), .offset = le(u64, &b, 48) };
}

/// Give every entry its limit, and refuse those that cannot fit below it.
fn separate(a: Allocator, entries: []Entry, before: u64, dir_at: u64) Error!void {
    const order = try a.alloc(u32, entries.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Less = struct {
        fn f(es: []const Entry, x: u32, y: u32) bool {
            return es[x].offset < es[y].offset;
        }
    };
    std.mem.sortUnstable(u32, order, @as([]const Entry, entries), Less.f);
    var limit = dir_at;
    var i = order.len;
    while (i > 0) {
        i -= 1;
        const e = &entries[order[i]];
        const least = local_len + e.raw_name.len;
        if (e.offset > limit or least > limit - e.offset or e.compressed > limit - e.offset - least) return error.Overlap;
        e.limit = limit;
        limit = e.offset;
    }
    std.debug.assert(limit >= before);
}

/// Info-ZIP's name in UTF-8, if it is for this entry.
fn secondName(e: *const Entry) ?[]const u8 {
    const f = field(e.extra, field_name) orelse return null;
    if (f.len <= 5 or f[0] != 1 or le(u32, f, 1) != std.hash.Crc32.hash(e.raw_name)) return null;
    return if (std.unicode.utf8ValidateSlice(f[5..])) f[5..] else null;
}

/// Whether `other` can be what the entry's own bytes say in some code page. Programs that do
/// not know the field would otherwise see a file of another name.
fn sameName(e: *const Entry, other: []const u8) bool {
    if (e.flags & flag_utf8 != 0 or isAscii(e.raw_name)) return std.mem.eql(u8, other, e.raw_name);
    // No code page has ASCII from 0x80 on, or a slash as the second half of a character.
    if (isAscii(other)) return false;
    return std.mem.count(u8, other, "/") == std.mem.count(u8, e.raw_name, "/") or
        std.mem.indexOfScalar(u8, e.raw_name, '\\') != null;
}

fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// The field with a name in UTF-8, else the flag for UTF-8, else what the system that made
/// the entry used: bytes as they are on Unix, code page 437 on others.
fn readableName(a: Allocator, e: *const Entry) Allocator.Error![]const u8 {
    if (e.flags & flag_utf8 != 0) return e.raw_name;
    if (secondName(e)) |other| return other;
    if (e.host == 3 or e.host == 19) return e.raw_name;
    const has = struct {
        fn f(s: []const u8, c: u8) bool {
            return std.mem.indexOfScalar(u8, s, c) != null;
        }
    }.f;
    // Some programs for Windows write its separator, which the format does not allow.
    const slashes = has(e.raw_name, '\\') and !has(e.raw_name, '/');
    for (e.raw_name) |c| {
        if (c >= 0x80 or slashes) break;
    } else return e.raw_name;
    var r: std.ArrayList(u8) = try .initCapacity(a, e.raw_name.len * 3);
    for (e.raw_name) |c| {
        if (c == '\\' and slashes) {
            try r.append(a, '/');
        } else if (c < 0x80) {
            try r.append(a, c);
        } else {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp437[c - 0x80], &b) catch 0;
            try r.appendSlice(a, b[0..n]);
        }
    }
    return r.items;
}

/// The upper half of code page 437, from unicode.org's CP437.TXT.
const cp437 = [128]u16{
    0x00c7, 0x00fc, 0x00e9, 0x00e2, 0x00e4, 0x00e0, 0x00e5, 0x00e7, 0x00ea, 0x00eb, 0x00e8, 0x00ef, 0x00ee, 0x00ec, 0x00c4, 0x00c5,
    0x00c9, 0x00e6, 0x00c6, 0x00f4, 0x00f6, 0x00f2, 0x00fb, 0x00f9, 0x00ff, 0x00d6, 0x00dc, 0x00a2, 0x00a3, 0x00a5, 0x20a7, 0x0192,
    0x00e1, 0x00ed, 0x00f3, 0x00fa, 0x00f1, 0x00d1, 0x00aa, 0x00ba, 0x00bf, 0x2310, 0x00ac, 0x00bd, 0x00bc, 0x00a1, 0x00ab, 0x00bb,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255d, 0x255c, 0x255b, 0x2510,
    0x2514, 0x2534, 0x252c, 0x251c, 0x2500, 0x253c, 0x255e, 0x255f, 0x255a, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256c, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256b, 0x256a, 0x2518, 0x250c, 0x2588, 0x2584, 0x258c, 0x2590, 0x2580,
    0x03b1, 0x00df, 0x0393, 0x03c0, 0x03a3, 0x03c3, 0x00b5, 0x03c4, 0x03a6, 0x0398, 0x03a9, 0x03b4, 0x221e, 0x03c6, 0x03b5, 0x2229,
    0x2261, 0x00b1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00f7, 0x2248, 0x00b0, 0x2219, 0x00b7, 0x221a, 0x207f, 0x00b2, 0x25a0, 0x00a0,
};

/// A stretch of a source as a stream.
const Part = struct {
    src: Source,
    at: u64,
    left: u64,
    err: error{ ReadFailed, Truncated } = error.ReadFailed,
    reader: Io.Reader,

    fn init(src: Source, at: u64, len: u64, buf: []u8) Part {
        return .{ .src = src, .at = at, .left = len, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buf, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const p: *Part = @alignCast(@fieldParentPtr("reader", r));
        if (p.left == 0) return error.EndOfStream;
        const room = limit.slice(try w.writableSliceGreedy(1));
        const b = room[0..@intCast(@min(room.len, p.left))];
        p.src.get(p.at, b) catch |e| {
            p.err = e;
            return error.ReadFailed;
        };
        p.at += b.len;
        p.left -= b.len;
        w.advance(b.len);
        return b.len;
    }
};

/// The contents of one entry, as they are read.
pub const Contents = struct {
    gpa: Allocator,
    part: Part,
    method: union(enum) { stored, deflate: zig_inflate.Inflate, zstd: zstd.Decoder },
    want: u32,
    crc: std.hash.Crc32 = .init(),
    left: u64,
    failure: ?Error = null,
    in: [16384]u8,
    window: [zig_inflate.Inflate.buffer_len]u8,

    /// `z` has to stay as long as this. To be ended with `close`.
    pub fn open(gpa: Allocator, z: *const Reader, e: *const Entry) Error!*Contents {
        if (e.encrypted()) return error.Encrypted;
        switch (e.method) {
            // At best 258 bytes from 2 bits.
            .deflate => if (e.size > e.compressed *| 1032) return error.WrongSize,
            .stored, .zstd => {},
            _ => return error.Unsupported,
        }
        const place = try z.locate(e);
        const c = try gpa.create(Contents);
        errdefer gpa.destroy(c);
        c.gpa = gpa;
        c.part = .init(z.src, place.start, e.compressed, &c.in);
        c.want = e.crc;
        c.crc = .init();
        c.left = e.size;
        c.failure = null;
        c.method = .stored;
        errdefer c.release();
        switch (e.method) {
            .deflate => c.method = .{ .deflate = .init(&c.part.reader, .raw, .reject, &c.window) },
            .zstd => {
                const d: zstd.Decoder = try .init(gpa, .{
                    .window_max = z.options.max_window,
                    // Or a few bytes could ask for the largest window. One more, to tell what is too long.
                    .content_max = e.size +| 1,
                });
                c.method = .{ .zstd = d };
            },
            else => {},
        }
        if (c.left == 0) try c.finish();
        return c;
    }

    pub fn close(c: *Contents) void {
        c.release();
        c.gpa.destroy(c);
    }

    fn release(c: *Contents) void {
        if (c.method == .zstd) c.method.zstd.deinit();
    }

    /// The next bytes, 0 at the end or if `buf` is empty. The last of them are only given
    /// once size and CRC-32 were found right.
    pub fn read(c: *Contents, buf: []u8) Error!usize {
        if (c.failure) |e| return e;
        if (buf.len == 0 or c.left == 0) return 0;
        return c.advance(buf) catch |e| {
            c.failure = e;
            return e;
        };
    }

    fn advance(c: *Contents, buf: []u8) Error!usize {
        const n = try c.decode(buf[0..@intCast(@min(buf.len, c.left))]);
        if (n == 0) return error.WrongSize;
        c.crc.update(buf[0..n]);
        c.left -= n;
        if (c.left == 0) try c.finish();
        return n;
    }

    /// Behind the last byte there has to be the end of the compressed data, and nothing else.
    fn finish(c: *Contents) Error!void {
        var more: [1]u8 = undefined;
        if (try c.decode(&more) != 0) return error.WrongSize;
        if (c.crc.final() != c.want) return error.BadChecksum;
    }

    /// Some bytes, or 0 at the end.
    fn decode(c: *Contents, buf: []u8) Error!usize {
        switch (c.method) {
            .stored => return c.part.reader.readSliceShort(buf) catch return c.part.err,
            .deflate => |*d| return d.reader.readSliceShort(buf) catch return switch (d.err orelse error.ReadFailed) {
                error.ReadFailed => c.part.err,
                error.Truncated => error.Truncated,
                error.TrailingData => error.WrongSize,
                else => error.Corrupt,
            },
            .zstd => |*d| while (true) {
                const in = c.part.reader.peekGreedy(1) catch |e| switch (e) {
                    error.EndOfStream => c.part.reader.buffered(),
                    error.ReadFailed => return c.part.err,
                };
                const s = d.decode(in, buf) catch |e| return refusal(e);
                c.part.reader.toss(s.in);
                if (s.out > 0) return s.out;
                if (s.in == 0 and !s.frame_end) {
                    d.finish() catch |e| return refusal(e);
                    return 0;
                }
            },
        }
    }

    fn refusal(e: zstd.Decoder.Error) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Truncated => error.Truncated,
            error.WindowTooLarge => error.LimitExceeded,
            else => error.Corrupt,
        };
    }
};

// ── Writing ─────────────────────────────────────────────────────────────────

pub const WriteError = error{
    /// An entry that no archive can hold: no name or one of more than 65535 bytes, one with a
    /// NUL, or a slash at the end of what is no directory.
    BadEntry,
    /// Other than `size` announced.
    WrongSize,
    /// The caller's writer failed.
    WriteFailed,
    OutOfMemory,
};

pub const New = struct {
    name: []const u8,
    kind: enum { file, dir, symlink } = .file,
    /// Permissions, or null for the usual ones.
    mode: ?u12 = null,
    /// Seconds since 1970 UTC. Before 1970 and from 2038 on only MS-DOS's date tells it, which
    /// goes from 1980 to 2107 in steps of two seconds.
    mtime: ?i64 = null,
    method: enum { stored, deflate, zstd } = .deflate,
    /// 1 to 9 for deflate, 1 to 22 for Zstandard.
    level: u5 = 6,
    comment: []const u8 = "",
};

pub const Writer = struct {
    gpa: Allocator,
    out: *Io.Writer,
    /// Bytes written so far.
    at: u64 = 0,
    count: u64 = 0,
    directory: Io.Writer.Allocating,
    open: ?Open = null,
    packer: ?*Packer = null,

    /// The entry that is being written.
    const Open = struct {
        fixed: Fixed,
        name_at: usize,
        name_len: usize,
        comment_at: usize,
        comment_len: usize,
        offset: u64,
        start: u64,
        crc: std.hash.Crc32 = .init(),
        size: u64 = 0,
        want: ?u64,
        zip64: bool,
    };

    /// What stays the same in both headers.
    const Fixed = struct {
        flags: u16,
        method: Method,
        dos: u32,
        external: u32,
        mtime: ?i32,
    };

    pub fn init(gpa: Allocator, out: *Io.Writer) Writer {
        return .{ .gpa = gpa, .out = out, .directory = .init(gpa) };
    }

    pub fn deinit(w: *Writer) void {
        if (w.packer) |p| {
            p.release();
            w.gpa.destroy(p);
        }
        w.directory.deinit();
        w.* = undefined;
    }

    /// An entry whose contents are all there. They are stored as they are if compressing them
    /// does not make them smaller, and sizes stand before the data, which readers from a pipe
    /// need. For a symbolic link the contents are what it leads to.
    pub fn add(w: *Writer, e: New, contents: []const u8) WriteError!void {
        if (w.open != null) return error.WrongSize;
        var f = try fixed(e, false);
        if (e.kind == .dir and contents.len > 0 or e.kind == .symlink and contents.len == 0) return error.BadEntry;
        var small: Io.Writer.Allocating = .init(w.gpa);
        defer small.deinit();
        var data = contents;
        f.method = .stored;
        // libarchive reads links only if stored or deflated, and they are short.
        if (methodOf(e) != .stored and e.kind == .file and contents.len > 0) {
            const p = try w.getPacker(&small.writer, e, contents.len);
            p.write(contents) catch return error.OutOfMemory;
            p.finish() catch return error.OutOfMemory;
            if (small.written().len < contents.len) {
                data = small.written();
                f.method = methodOf(e);
            }
        }
        const r: Record = .{ .fixed = f, .name = e.name, .comment = e.comment, .crc = std.hash.Crc32.hash(contents), .size = contents.len, .compressed = data.len, .offset = w.at };
        try w.central(r);
        try w.local(r, r.size >= all32 or r.compressed >= all32);
        try w.raw(data);
        w.count += 1;
    }

    /// Begin an entry whose contents follow through `write`, up to `end`. Sizes are written
    /// behind the data. Give `size` if it is known: without it, or from 4 GiB on, the header
    /// is one of ZIP64.
    pub fn begin(w: *Writer, e: New, size: ?u64) WriteError!void {
        if (w.open != null) return error.WrongSize;
        if (e.kind != .file) return error.BadEntry;
        const f = try fixed(e, true);
        const d = &w.directory;
        const name_at = d.written().len;
        // Kept here until the directory's header is written in its place.
        d.writer.writeAll(e.name) catch return error.OutOfMemory;
        d.writer.writeAll(e.comment) catch return error.OutOfMemory;
        errdefer d.shrinkRetainingCapacity(name_at);
        // Data that cannot be compressed grows, by less than this.
        const zip64 = if (size) |s| s >= all32 - (all32 >> 6) else true;
        const offset = w.at;
        const counter = &(try w.getPacker(w.out, e, size)).counter;
        try w.local(.{ .fixed = f, .name = e.name, .comment = "", .crc = 0, .size = 0, .compressed = 0, .offset = offset }, zip64);
        counter.count = 0;
        w.open = .{ .fixed = f, .name_at = name_at, .name_len = e.name.len, .comment_at = name_at + e.name.len, .comment_len = e.comment.len, .offset = offset, .start = w.at, .want = size, .zip64 = zip64 };
    }

    pub fn write(w: *Writer, bytes: []const u8) WriteError!void {
        const o = if (w.open) |*o| o else return error.WrongSize;
        if (o.want) |n| if (bytes.len > n - o.size) return error.WrongSize;
        try w.packer.?.write(bytes);
        o.crc.update(bytes);
        o.size += bytes.len;
    }

    pub fn end(w: *Writer) WriteError!void {
        const o = w.open orelse return error.WrongSize;
        if (o.want) |n| if (n != o.size) return error.WrongSize;
        const p = w.packer.?;
        try p.finish();
        const compressed = p.counter.count;
        w.at += compressed;
        const d = &w.directory;
        const texts = try w.gpa.dupe(u8, d.written()[o.name_at..]);
        defer w.gpa.free(texts);
        const r: Record = .{ .fixed = o.fixed, .name = texts[0..o.name_len], .comment = texts[o.name_len..], .crc = o.crc.final(), .size = o.size, .compressed = compressed, .offset = o.offset };
        d.shrinkRetainingCapacity(o.name_at);
        try w.central(r);
        var b: [24]u8 = undefined;
        var x: Io.Writer = .fixed(&b);
        try put(&x, u32, sig_descriptor);
        try put(&x, u32, r.crc);
        for ([2]u64{ r.compressed, r.size }) |n| {
            if (o.zip64) try put(&x, u64, n) else try put(&x, u32, std.math.cast(u32, n) orelse return error.WrongSize);
        }
        try w.raw(x.buffered());
        w.count += 1;
        w.open = null;
    }

    /// The directory, which ends the archive. The caller's writer is not flushed.
    pub fn finish(w: *Writer, comment: []const u8) WriteError!void {
        if (w.open != null) return error.WrongSize;
        if (comment.len > all16) return error.BadEntry;
        const offset = w.at;
        try w.raw(w.directory.written());
        const size = w.at - offset;
        var b: [end64_len + locator_len + end_len]u8 = undefined;
        var x: Io.Writer = .fixed(&b);
        if (w.count >= all16 or size >= all32 or offset >= all32) {
            try put(&x, u32, sig_end64);
            try put(&x, u64, end64_len - 12);
            try put(&x, u16, 3 << 8 | 45);
            try put(&x, u16, 45);
            try put(&x, u64, 0);
            try put(&x, u64, w.count);
            try put(&x, u64, w.count);
            try put(&x, u64, size);
            try put(&x, u64, offset);
            try put(&x, u32, sig_locator);
            try put(&x, u32, 0);
            try put(&x, u64, offset + size);
            try put(&x, u32, 1);
        }
        const count: u16 = std.math.cast(u16, w.count) orelse all16;
        try put(&x, u32, sig_end);
        try put(&x, u32, 0);
        try put(&x, u16, count);
        try put(&x, u16, count);
        try put(&x, u32, low(size));
        try put(&x, u32, low(offset));
        try put(&x, u16, @intCast(comment.len));
        // To a reader that searches for the end record, this would be another one.
        if (comment.len > 0) {
            var seam: [end_len + 3]u8 = @splat(0);
            const last = x.buffered()[x.end - end_len ..];
            @memcpy(seam[0..end_len], last);
            const n = @min(3, comment.len);
            @memcpy(seam[end_len..][0..n], comment[0..n]);
            const sig = "PK\x05\x06";
            if (std.mem.indexOfPos(u8, &seam, 1, sig) != null or std.mem.indexOf(u8, comment, sig) != null) return error.BadEntry;
        }
        try w.raw(x.buffered());
        try w.raw(comment);
    }

    fn methodOf(e: New) Method {
        return switch (e.method) {
            .stored => .stored,
            .deflate => .deflate,
            .zstd => .zstd,
        };
    }

    fn fixed(e: New, later: bool) WriteError!Fixed {
        const n = e.name;
        if (n.len == 0 or n.len > all16 or e.comment.len > all16 or std.mem.indexOfScalar(u8, n, 0) != null) return error.BadEntry;
        if ((n[n.len - 1] == '/') != (e.kind == .dir)) return error.BadEntry;
        var flags: u16 = if (later) flag_descriptor else 0;
        // Without the flag, others may take the bytes for code page 437.
        for ([2][]const u8{ n, e.comment }) |s| for (s) |c| if (c >= 0x80) {
            if (std.unicode.utf8ValidateSlice(n) and std.unicode.utf8ValidateSlice(e.comment)) flags |= flag_utf8;
            break;
        };
        const mode: u32 = switch (e.kind) {
            .file => 0o100000 | @as(u32, e.mode orelse 0o644),
            .dir => 0o040000 | @as(u32, e.mode orelse 0o755),
            .symlink => 0o120000 | @as(u32, e.mode orelse 0o777),
        };
        return .{
            .flags = flags,
            .method = methodOf(e),
            .dos = DosTime.pack(e.mtime orelse 0),
            // MS-DOS has a mark for directories.
            .external = mode << 16 | @as(u32, if (e.kind == .dir) 0x10 else 0),
            // The field has 32 bits, and programs differ in whether the first is a sign.
            .mtime = if (e.mtime) |t| if (t >= 0) std.math.cast(i32, t) else null else null,
        };
    }

    const Record = struct { fixed: Fixed, name: []const u8, comment: []const u8, crc: u32, size: u64, compressed: u64, offset: u64 };

    fn version(r: Record, zip64: bool) u16 {
        if (r.fixed.method == .zstd) return 63;
        if (zip64) return 45;
        return if (r.fixed.method == .stored) 10 else 20;
    }

    fn local(w: *Writer, r: Record, zip64: bool) WriteError!void {
        var b: [local_len]u8 = undefined;
        var x: Io.Writer = .fixed(&b);
        try put(&x, u32, sig_local);
        try put(&x, u16, version(r, zip64));
        try put(&x, u16, r.fixed.flags);
        try put(&x, u16, @intFromEnum(r.fixed.method));
        try put(&x, u32, r.fixed.dos);
        try put(&x, u32, r.crc);
        try put(&x, u32, if (zip64) all32 else low(r.compressed));
        try put(&x, u32, if (zip64) all32 else low(r.size));
        try put(&x, u16, @intCast(r.name.len));
        const time_len: u16 = if (r.fixed.mtime != null) 9 else 0;
        try put(&x, u16, time_len + @as(u16, if (zip64) 20 else 0));
        try w.raw(x.buffered());
        try w.raw(r.name);
        x = .fixed(&b);
        if (zip64) {
            try put(&x, u16, field_zip64);
            try put(&x, u16, 16);
            try put(&x, u64, r.size);
            try put(&x, u64, r.compressed);
        }
        if (r.fixed.mtime) |t| try putTime(&x, t);
        try w.raw(x.buffered());
    }

    fn central(w: *Writer, r: Record) WriteError!void {
        const before = w.directory.written().len;
        errdefer w.directory.shrinkRetainingCapacity(before);
        w.putCentral(r) catch return error.OutOfMemory;
    }

    fn putCentral(w: *Writer, r: Record) Io.Writer.Error!void {
        const x = &w.directory.writer;
        var big: [3]u64 = undefined;
        var k: usize = 0;
        for ([_]u64{ r.size, r.compressed, r.offset }) |v| if (v >= all32) {
            big[k] = v;
            k += 1;
        };
        const v = version(r, k > 0);
        try put(x, u32, sig_central);
        try put(x, u16, 3 << 8 | v);
        try put(x, u16, v);
        try put(x, u16, r.fixed.flags);
        try put(x, u16, @intFromEnum(r.fixed.method));
        try put(x, u32, r.fixed.dos);
        try put(x, u32, r.crc);
        try put(x, u32, low(r.compressed));
        try put(x, u32, low(r.size));
        try put(x, u16, @intCast(r.name.len));
        const time_len: usize = if (r.fixed.mtime != null) 9 else 0;
        try put(x, u16, @intCast(time_len + if (k > 0) 4 + 8 * k else 0));
        try put(x, u16, @intCast(r.comment.len));
        try put(x, u16, 0);
        try put(x, u16, 0);
        try put(x, u32, r.fixed.external);
        try put(x, u32, low(r.offset));
        try x.writeAll(r.name);
        if (k > 0) {
            try put(x, u16, field_zip64);
            try put(x, u16, @intCast(8 * k));
            for (big[0..k]) |n| try put(x, u64, n);
        }
        if (r.fixed.mtime) |t| try putTime(x, t);
        try x.writeAll(r.comment);
    }

    fn raw(w: *Writer, bytes: []const u8) WriteError!void {
        try w.out.writeAll(bytes);
        w.at += bytes.len;
    }

    fn getPacker(w: *Writer, out: *Io.Writer, e: New, size: ?u64) WriteError!*Packer {
        if (w.packer == null) {
            const p = try w.gpa.create(Packer);
            p.method = .stored;
            w.packer = p;
        }
        const p = w.packer.?;
        try p.start(w.gpa, out, e, size);
        return p;
    }
};

fn put(w: *Io.Writer, comptime T: type, v: T) Io.Writer.Error!void {
    try w.writeInt(T, v, .little);
}

fn putTime(w: *Io.Writer, t: i32) Io.Writer.Error!void {
    try put(w, u16, field_time);
    try put(w, u16, 5);
    try w.writeByte(1);
    try put(w, i32, t);
}

/// All ones where the number stands in a field of ZIP64.
fn low(v: u64) u32 {
    return std.math.cast(u32, v) orelse all32;
}

/// Counts what goes through it.
const Counter = struct {
    out: *Io.Writer,
    count: u64,
    buf: [4096]u8,
    writer: Io.Writer,

    fn start(c: *Counter, out: *Io.Writer) void {
        c.out = out;
        c.count = 0;
        c.writer = .{ .buffer = &c.buf, .vtable = &.{ .drain = drain } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const c: *Counter = @alignCast(@fieldParentPtr("writer", w));
        try c.out.writeAll(w.buffered());
        c.count += w.end;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try c.out.writeAll(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try c.out.writeAll(last);
        n += last.len * splat;
        c.count += n;
        return n;
    }
};

/// Compresses one entry after the other.
const Packer = struct {
    counter: Counter,
    method: union(enum) { stored, deflate: flate.Compress, zstd: zstd.Encoder },
    window: [2 * flate.max_window_len]u8,

    fn release(p: *Packer) void {
        if (p.method == .zstd) p.method.zstd.deinit();
        p.method = .stored;
    }

    fn start(p: *Packer, gpa: Allocator, out: *Io.Writer, e: New, size: ?u64) WriteError!void {
        p.release();
        p.counter.start(out);
        switch (e.method) {
            .stored => {},
            .deflate => {
                const L = flate.Compress.Options;
                const levels = [9]L{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
                p.method = .{ .deflate = undefined };
                p.method.deflate = try .init(&p.counter.writer, &p.window, .raw, levels[std.math.clamp(e.level, 1, 9) - 1]);
            },
            .zstd => {
                const c = zstd.Encoder.init(gpa, .{ .level = std.math.clamp(e.level, 1, 22), .content_size = size, .checksum = false }) catch return error.OutOfMemory;
                p.method = .{ .zstd = c };
            },
        }
    }

    fn write(p: *Packer, bytes: []const u8) WriteError!void {
        switch (p.method) {
            .stored => try p.counter.writer.writeAll(bytes),
            .deflate => |*d| try d.writer.writeAll(bytes),
            .zstd => try p.encode(bytes, .run),
        }
    }

    fn finish(p: *Packer) WriteError!void {
        switch (p.method) {
            .stored => {},
            .deflate => |*d| try d.finish(),
            .zstd => try p.encode("", .end),
        }
        try p.counter.writer.flush();
    }

    fn encode(p: *Packer, bytes: []const u8, mode: zstd.Encoder.Mode) WriteError!void {
        var from: usize = 0;
        while (true) {
            const s = p.method.zstd.encode(bytes[from..], &p.window, mode) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.SizeMismatch => error.WrongSize,
                error.WindowInvalid => error.BadEntry,
            };
            from += s.in;
            try p.counter.writer.writeAll(p.window[0..s.out]);
            if (s.done) return;
        }
    }
};

test DosTime {
    const t = std.testing;
    // From `date -u -d @N`.
    for ([_]struct { i64, [6]u16 }{
        .{ 315532800, .{ 1980, 1, 1, 0, 0, 0 } },
        .{ 1614834366, .{ 2021, 3, 4, 5, 6, 6 } },
        .{ 951782400, .{ 2000, 2, 29, 0, 0, 0 } },
        .{ 951868800, .{ 2000, 3, 1, 0, 0, 0 } },
        .{ 4354819198, .{ 2107, 12, 31, 23, 59, 58 } },
    }) |x| {
        const d = DosTime.from(DosTime.pack(x[0]));
        try t.expectEqual(x[1], [6]u16{ d.year, d.month, d.day, d.hour, d.minute, d.second });
        try t.expectEqual(x[0], d.seconds());
    }
    try t.expectEqual(DosTime.pack(315532800), DosTime.pack(-5));
    try t.expectEqual(DosTime.pack(4354819198), DosTime.pack(1 << 40));
    const d = DosTime.from(all32);
    try t.expectEqual([6]u16{ 2107, 12, 31, 23, 59, 58 }, [6]u16{ d.year, d.month, d.day, d.hour, d.minute, d.second });
    _ = DosTime.from(0).seconds();
}
