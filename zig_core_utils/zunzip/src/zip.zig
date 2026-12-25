//! ZIP archives: reading the directory and the data, and writing both.
//!
//! After PKWARE's APPNOTE.TXT 6.3.10, for stored and deflated entries in one file,
//! with ZIP64. Nothing here allocates except through the caller's allocator, opens a
//! file or asks for the time, so it runs without an operating system.
//!
//! An archive may come from anyone. Every length is checked before it is used, no
//! entry may share bytes with another or with the directory, the local header must
//! agree with the directory, and an entry never gives more bytes than it declared.

const std = @import("std");
const flate = std.compress.flate;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No end record: not a ZIP archive, or not all of one.
    NotZip,
    /// Two records claim to be the end, so readers would disagree on the contents.
    Ambiguous,
    /// Part of an archive that spans several files.
    MultiDisk,
    /// The directory, or a header in it, makes no sense.
    BadDirectory,
    /// The directory is larger than this reader accepts.
    DirectoryTooLarge,
    /// Entries share bytes with one another or with the directory.
    Overlap,
    /// The local header is missing or contradicts the directory.
    BadLocalHeader,
    /// An encrypted entry.
    Encrypted,
    /// A compression method other than stored and deflated.
    Unsupported,
    /// The compressed data makes no sense.
    Corrupt,
    /// The data ends too early.
    Truncated,
    /// More or fewer bytes than declared.
    BadLength,
    /// The CRC-32 differs.
    BadCheck,
    /// The caller's function failed.
    ReadFailed,
    WriteFailed,
    OutOfMemory,
};

/// The bytes of an archive.
pub const Source = struct {
    ctx: *anyopaque,
    size: u64,
    /// Fill all of `buf` from `off`. Only asked for bytes within `size`.
    readAt: *const fn (ctx: *anyopaque, off: u64, buf: []u8) error{ReadFailed}!void,

    fn get(s: Source, off: u64, buf: []u8) error{ ReadFailed, Truncated }!void {
        if (off > s.size or buf.len > s.size - off) return error.Truncated;
        if (buf.len > 0) try s.readAt(s.ctx, off, buf);
    }
};

/// A source that is all in memory.
pub fn memorySource(bytes: *const []const u8) Source {
    const F = struct {
        fn at(ctx: *anyopaque, off: u64, buf: []u8) error{ReadFailed}!void {
            const b: *const []const u8 = @ptrCast(@alignCast(ctx));
            @memcpy(buf, b.*[@intCast(off)..][0..buf.len]);
        }
    };
    return .{ .ctx = @ptrCast(@constCast(bytes)), .size = bytes.len, .readAt = F.at };
}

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

pub const stored = 0;
pub const deflated = 8;

/// Bits of `Entry.flags`.
pub const flag_encrypted: u16 = 1 << 0;
pub const flag_descriptor: u16 = 1 << 3;
pub const flag_utf8: u16 = 1 << 11;

fn le(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

pub const Kind = enum { file, directory, link, special };

pub const Entry = struct {
    /// The name as the archive has it.
    raw_name: []const u8,
    /// The name as UTF-8, where the archive says how to read it.
    name: []const u8,
    extra: []const u8,
    comment: []const u8,
    version: u8,
    /// The system the attributes are for: 0 MS-DOS, 3 Unix, 19 macOS.
    host: u8,
    needed: u16,
    flags: u16,
    method: u16,
    /// MS-DOS date in the high half, time in the low.
    dos: u32,
    crc: u32,
    csize: u64,
    size: u64,
    /// Where the local header is, from the start of the file.
    offset: u64,
    /// The first byte after `offset` that belongs to something else.
    limit: u64,
    internal: u16,
    external: u32,

    pub fn encrypted(e: *const Entry) bool {
        return e.flags & flag_encrypted != 0;
    }

    /// The st_mode the entry was made with, if by a system that has one.
    pub fn unixMode(e: *const Entry) ?u32 {
        if (e.host != 3 and e.host != 19) return null;
        const m = e.external >> 16;
        return if (m == 0) null else m;
    }

    pub fn kind(e: *const Entry) Kind {
        if (std.mem.endsWith(u8, e.name, "/")) return .directory;
        return switch ((e.unixMode() orelse return .file) & 0o170000) {
            0, 0o100000 => .file,
            0o120000 => .link,
            // Some writers leave out the slash.
            0o040000 => if (e.size == 0) .directory else .special,
            else => .special,
        };
    }

    /// Modification time in seconds since 1970 UTC, when an extra field has it.
    pub fn mtime(e: *const Entry) ?i64 {
        const b = field(e.extra, 0x5455) orelse return null;
        if (b.len < 5 or b[0] & 1 == 0) return null;
        return le(i32, b, 1);
    }
};

/// The contents of the first extra field `id`. A damaged list ends at the damage.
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

/// `extra` without the fields that writing sets anew, and without a damaged end.
pub fn keptFields(a: Allocator, extra: []const u8) Allocator.Error![]const u8 {
    var r: std.ArrayListUnmanaged(u8) = .empty;
    var b = extra;
    while (b.len >= 4) {
        const n = @as(usize, le(u16, b, 2)) + 4;
        if (n > b.len) break;
        if (le(u16, b, 0) != 1) try r.appendSlice(a, b[0..n]);
        b = b[n..];
    }
    return r.items;
}

/// Wall-clock fields of an MS-DOS date, made valid where they are not.
pub const DosTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    min: u8,
    sec: u8,

    pub fn from(d: u32) DosTime {
        return .{
            .year = 1980 + @as(u16, @intCast(d >> 25)),
            .month = std.math.clamp(@as(u8, @intCast(d >> 21 & 15)), 1, 12),
            .day = @max(@as(u8, @intCast(d >> 16 & 31)), 1),
            .hour = @min(@as(u8, @intCast(d >> 11 & 31)), 23),
            .min = @min(@as(u8, @intCast(d >> 5 & 63)), 59),
            .sec = @min(@as(u8, @intCast(d & 31)) * 2, 58),
        };
    }

    /// Years outside 1980 to 2107 become the nearest end of that span.
    pub fn pack(year: i64, month: u8, day: u8, hour: u8, min: u8, sec: u8) u32 {
        if (year < 1980) return 1 << 21 | 1 << 16;
        if (year > 2107) return 127 << 25 | 12 << 21 | 31 << 16 | 23 << 11 | 59 << 5 | 29;
        return @as(u32, @intCast(year - 1980)) << 25 | @as(u32, month) << 21 | @as(u32, day) << 16 |
            @as(u32, hour) << 11 | @as(u32, min) << 5 | @min(sec, 59) / 2;
    }
};

// ── Reading ─────────────────────────────────────────────────────────────────

pub const Options = struct {
    /// Largest directory accepted, in bytes. It is held in memory.
    max_directory: u64 = 128 << 20,
};

/// Working memory for one entry at a time.
pub const Buffers = struct {
    in: [65536]u8,
    window: [flate.max_window_len * 2]u8,
};

pub const Archive = struct {
    src: Source,
    /// In the directory's order.
    entries: []Entry,
    comment: []const u8,
    /// Bytes before the archive proper, such as a self-extractor.
    before: u64,
    /// Bytes after its end.
    after: u64,

    /// Read and check the directory. `a` should be an arena: what is returned, and
    /// what is left over on failure, is not freed piece by piece.
    pub fn open(a: Allocator, src: Source, o: Options) Error!Archive {
        const end = try findEnd(a, src);
        const e = end.rec;
        var count: u64 = le(u16, e, 10);
        var dir_size: u64 = le(u32, e, 12);
        var dir_off: u64 = le(u32, e, 16);
        var dir_end = end.at;
        const sixty_four = try end64(src, end.at);
        if (sixty_four) |x| {
            // A field that is not all ones must say the same in both records.
            if (count != 0xffff and count != x.count or
                dir_size != 0xffffffff and dir_size != x.size or
                dir_off != 0xffffffff and dir_off != x.off) return error.Ambiguous;
            count = x.count;
            dir_size = x.size;
            dir_off = x.off;
            dir_end = x.at;
        } else if (le(u16, e, 4) != 0 or le(u16, e, 6) != 0 or le(u16, e, 8) != count) return error.MultiDisk;

        if (dir_size > dir_end or dir_off > dir_end - dir_size) return error.BadDirectory;
        if (dir_size > o.max_directory) return error.DirectoryTooLarge;
        // Bytes put in front move everything; the directory still ends at its end record.
        const before = dir_end - dir_size - dir_off;
        const dir_at = dir_end - dir_size;

        const dir = try a.alloc(u8, @intCast(dir_size));
        try src.get(dir_at, dir);
        var list: std.ArrayListUnmanaged(Entry) = .empty;
        var at: usize = 0;
        while (at < dir.len) {
            const b = dir[at..];
            if (b.len < central_len or le(u32, b, 0) != sig_central) return error.BadDirectory;
            const n: usize = le(u16, b, 28);
            const x: usize = le(u16, b, 30);
            const c: usize = le(u16, b, 32);
            if (n + x + c > b.len - central_len) return error.BadDirectory;
            var entry: Entry = .{
                .raw_name = b[central_len..][0..n],
                .name = undefined,
                .extra = b[central_len + n ..][0..x],
                .comment = b[central_len + n + x ..][0..c],
                .version = b[4],
                .host = b[5],
                .needed = le(u16, b, 6),
                .flags = le(u16, b, 8),
                .method = le(u16, b, 10),
                .dos = @as(u32, le(u16, b, 14)) << 16 | le(u16, b, 12),
                .crc = le(u32, b, 16),
                .csize = le(u32, b, 20),
                .size = le(u32, b, 24),
                .offset = le(u32, b, 42),
                .limit = dir_at,
                .internal = le(u16, b, 36),
                .external = le(u32, b, 38),
            };
            if (entry.csize == 0xffffffff or entry.size == 0xffffffff or entry.offset == 0xffffffff or le(u16, b, 34) == 0xffff) {
                // Without the field the numbers are what they say.
                if (field(entry.extra, 1)) |f| {
                    var g = f;
                    inline for (.{ "size", "csize", "offset" }) |k| if (@field(entry, k) == 0xffffffff) {
                        if (g.len < 8) return error.BadDirectory;
                        @field(entry, k) = le(u64, g, 0);
                        g = g[8..];
                    };
                }
            } else if (le(u16, b, 34) != 0) return error.MultiDisk;
            entry.offset = std.math.add(u64, entry.offset, before) catch return error.BadDirectory;
            entry.name = try readableName(a, &entry);
            try list.append(a, entry);
            at += central_len + n + x + c;
        }
        // Writers without ZIP64 count modulo 65536.
        if (if (sixty_four != null) list.items.len != count else list.items.len % 65536 != count) return error.BadDirectory;
        try separate(a, list.items, dir_at);
        return .{
            .src = src,
            .entries = list.items,
            .comment = end.comment,
            .before = before,
            .after = src.size - end.at - end_len - end.comment.len,
        };
    }

    /// Check the local header and return where the data starts.
    fn locate(z: *const Archive, e: *const Entry, m: *Buffers) Error!u64 {
        var h: [local_len]u8 = undefined;
        z.src.get(e.offset, &h) catch |x| return if (x == error.Truncated) error.BadLocalHeader else x;
        const flags = le(u16, &h, 6);
        const n = le(u16, &h, 26);
        const x = le(u16, &h, 28);
        const start = e.offset + local_len + n + x;
        if (le(u32, &h, 0) != sig_local or n != e.raw_name.len or le(u16, &h, 8) != e.method or
            (flags ^ e.flags) & flag_encrypted != 0) return error.BadLocalHeader;
        if (start > e.limit or e.csize > e.limit - start) return error.Overlap;
        const name = m.in[0..n];
        z.src.get(e.offset + local_len, name) catch |t| return if (t == error.Truncated) error.BadLocalHeader else t;
        if (!std.mem.eql(u8, name, e.raw_name)) return error.BadLocalHeader;
        if (flags & flag_descriptor == 0) {
            // A program that reads from the front goes by these.
            var csize: u64 = le(u32, &h, 18);
            var size: u64 = le(u32, &h, 22);
            if (csize == 0xffffffff or size == 0xffffffff) {
                const extra = m.in[0..x];
                z.src.get(e.offset + local_len + n, extra) catch |t| return if (t == error.Truncated) error.BadLocalHeader else t;
                if (field(extra, 1)) |f| {
                    var g = f;
                    inline for (.{ &size, &csize }) |p| if (p.* == 0xffffffff) {
                        if (g.len < 8) return error.BadLocalHeader;
                        p.* = le(u64, g, 0);
                        g = g[8..];
                    };
                }
            }
            if (le(u32, &h, 14) != e.crc or csize != e.csize or size != e.size) return error.BadLocalHeader;
        }
        return start;
    }

    /// Decode an entry into `out`, which gets no more than `e.size` bytes. Returning
    /// without an error means that length and CRC-32 were right.
    pub fn extract(z: *const Archive, e: *const Entry, out: *Writer, m: *Buffers) Error!void {
        if (e.encrypted()) return error.Encrypted;
        if (e.method != stored and e.method != deflated) return error.Unsupported;
        var part: Part = .init(z.src, try z.locate(e, m), e.csize, &m.in);
        var sum: Sum = .{ .out = out, .left = e.size };
        const r = &part.reader;
        if (e.method == stored) {
            if (e.csize != e.size) return error.BadLength;
            while (true) {
                const b = r.peekGreedy(1) catch |x| switch (x) {
                    error.EndOfStream => break,
                    error.ReadFailed => return part.err,
                };
                try sum.add(b);
                r.toss(b.len);
            }
        } else {
            var d: flate.Decompress = .init(r, .raw, &m.window);
            while (true) {
                const b = d.reader.peekGreedy(1) catch |x| switch (x) {
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        try sum.add(d.reader.buffered());
                        return switch (d.err orelse error.ReadFailed) {
                            error.EndOfStream => error.Truncated,
                            error.ReadFailed => part.err,
                            else => error.Corrupt,
                        };
                    },
                };
                try sum.add(b);
                d.reader.toss(b.len);
            }
            if (d.state != .end) return error.Truncated;
            // Data after the last block would be seen by some programs and not by others.
            if (part.left > 0 or r.bufferedLen() > 0) return error.BadLength;
        }
        if (sum.left != 0) return error.BadLength;
        if (sum.crc.final() != e.crc) return error.BadCheck;
    }

    /// Copy an entry's data as it is, compressed. Its contents are not checked.
    pub fn copyRaw(z: *const Archive, e: *const Entry, out: *Writer, m: *Buffers) Error!void {
        const start = try z.locate(e, m);
        var part: Part = .init(z.src, start, e.csize, &m.in);
        while (true) {
            const b = part.reader.peekGreedy(1) catch |x| switch (x) {
                error.EndOfStream => return,
                error.ReadFailed => return part.err,
            };
            try out.writeAll(b);
            part.reader.toss(b.len);
        }
    }

    /// The extra fields of an entry's local header.
    pub fn localExtra(z: *const Archive, a: Allocator, e: *const Entry) Error![]const u8 {
        var h: [local_len]u8 = undefined;
        z.src.get(e.offset, &h) catch |x| return if (x == error.Truncated) error.BadLocalHeader else x;
        if (le(u32, &h, 0) != sig_local) return error.BadLocalHeader;
        const b = try a.alloc(u8, le(u16, &h, 28));
        z.src.get(e.offset + local_len + le(u16, &h, 26), b) catch |x| return if (x == error.Truncated) error.BadLocalHeader else x;
        return b;
    }
};

const Sum = struct {
    out: *Writer,
    left: u64,
    crc: std.hash.Crc32 = .init(),

    fn add(s: *Sum, b: []const u8) Error!void {
        if (b.len > s.left) return error.BadLength;
        s.left -= b.len;
        s.crc.update(b);
        try s.out.writeAll(b);
    }
};

/// A stretch of a source as a stream.
const Part = struct {
    src: Source,
    at: u64,
    left: u64,
    err: error{ ReadFailed, Truncated } = error.ReadFailed,
    reader: Reader,

    fn init(src: Source, at: u64, len: u64, buf: []u8) Part {
        return .{ .src = src, .at = at, .left = len, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buf, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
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

const End = struct { at: u64, rec: *const [end_len]u8, comment: []const u8 };

/// Find the end record: the last there is. Its comment may hold anything, even an end
/// record of its own, so when an earlier one has a comment that reaches exactly to the
/// end of the file, programs would disagree on which counts.
fn findEnd(a: Allocator, src: Source) Error!End {
    if (src.size < end_len) return error.NotZip;
    const n: usize = @intCast(@min(src.size, end_len + 65535));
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
    const comment = tail[at + end_len ..];
    const len = le(u16, tail, at + 20);
    // Cut off in the comment.
    if (len > comment.len) return error.NotZip;
    return .{ .at = from + at, .rec = tail[at..][0..end_len], .comment = comment[0..len] };
}

/// The ZIP64 end record, if a locator stands before the end record.
fn end64(src: Source, end_at: u64) Error!?struct { at: u64, count: u64, size: u64, off: u64 } {
    if (end_at < locator_len + end64_len) return null;
    var l: [locator_len]u8 = undefined;
    const locator_at = end_at - locator_len;
    try src.get(locator_at, &l);
    if (le(u32, &l, 0) != sig_locator) return null;
    if (le(u32, &l, 4) != 0 or le(u32, &l, 16) > 1) return error.MultiDisk;
    var b: [end64_len]u8 = undefined;
    // The offset is off by what was put in front, so try the usual place as well.
    var at = le(u64, &l, 8);
    for (0..2) |_| {
        if (at <= locator_at - end64_len) {
            try src.get(at, &b);
            if (le(u32, &b, 0) == sig_end64) break;
        }
        at = locator_at - end64_len;
    } else return error.BadDirectory;
    const len = std.math.add(u64, le(u64, &b, 4), 12) catch return error.BadDirectory;
    if (len < end64_len or len != locator_at - at) return error.BadDirectory;
    if (le(u32, &b, 16) != 0 or le(u32, &b, 20) != 0 or le(u64, &b, 24) != le(u64, &b, 32)) return error.MultiDisk;
    return .{ .at = at, .count = le(u64, &b, 32), .size = le(u64, &b, 40), .off = le(u64, &b, 48) };
}

/// Give every entry its limit, and refuse those that cannot fit below it.
fn separate(a: Allocator, entries: []Entry, dir_at: u64) Error!void {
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
        if (e.offset > limit or least > limit - e.offset or e.csize > limit - e.offset - least) return error.Overlap;
        e.limit = limit;
        limit = e.offset;
    }
}

/// Info-ZIP's Unicode Path field, else the UTF-8 flag, else what the system that made
/// the entry used: bytes as they are on Unix, code page 437 on the others.
fn readableName(a: Allocator, e: *const Entry) Allocator.Error![]const u8 {
    if (e.flags & flag_utf8 != 0) return e.raw_name;
    if (field(e.extra, 0x7075)) |f| {
        if (f.len >= 5 and f[0] == 1 and le(u32, f, 1) == std.hash.Crc32.hash(e.raw_name) and std.unicode.utf8ValidateSlice(f[5..])) return f[5..];
    }
    if (e.host == 3 or e.host == 19) return e.raw_name;
    // Some programs for Windows write its separator, which the format does not allow.
    const slashes = std.mem.indexOfScalar(u8, e.raw_name, '/') == null and std.mem.indexOfScalar(u8, e.raw_name, '\\') != null;
    var r: std.ArrayListUnmanaged(u8) = .empty;
    for (e.raw_name) |c| {
        if (c == '\\' and slashes) {
            try r.append(a, '/');
        } else if (c < 0x80) {
            try r.append(a, c);
        } else {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp437[c - 0x80], &b) catch unreachable;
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

// ── Where an entry may go ───────────────────────────────────────────────────

pub const PathError = error{
    /// A component "..".
    Climbs,
    /// Holds a NUL, where the system would cut the name.
    Nul,
    /// Names nothing.
    Empty,
    /// A component of more than 255 bytes, or more than 4095 in all.
    TooLong,
    OutOfMemory,
};

/// The path below the target directory that a name stands for: no leading slash, no
/// "." and no empty components. A name with ".." is refused, not repaired.
pub fn safePath(a: Allocator, name: []const u8) PathError![]const u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.Nul;
    var r: std.ArrayListUnmanaged(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, name, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) return error.Climbs;
        if (c.len > 255) return error.TooLong;
        if (r.items.len > 0) try r.append(a, '/');
        try r.appendSlice(a, c);
    }
    if (r.items.len == 0) return error.Empty;
    if (r.items.len > 4095) return error.TooLong;
    return r.items;
}

/// Whether a symbolic link at `path` (from `safePath`) stays below the target
/// directory wherever it is followed from. ".." is allowed only at the start of the
/// link, where the directories above are real ones: after a name it would lead out
/// of whatever that name turns out to be a link to.
pub fn linkStays(path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target[0] == '/' or std.mem.indexOfScalar(u8, target, 0) != null) return false;
    var depth = std.mem.count(u8, path, "/");
    var named = false;
    var it = std.mem.tokenizeScalar(u8, target, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (!std.mem.eql(u8, c, "..")) {
            named = true;
            continue;
        }
        if (named or depth == 0) return false;
        depth -= 1;
    }
    return true;
}

/// More than deflate can make of `csize` bytes: such an entry lies about its size.
/// The format's best is 258 bytes for 2 bits, 1032 to 1.
pub fn impossible(e: *const Entry) bool {
    if (e.encrypted()) return false;
    return switch (e.method) {
        stored => e.size != e.csize,
        deflated => e.size > e.csize *| 1032,
        else => false,
    };
}

// ── Writing ─────────────────────────────────────────────────────────────────

pub const New = struct {
    name: []const u8,
    comment: []const u8 = "",
    extra_local: []const u8 = "",
    extra_central: []const u8 = "",
    host: u8 = 3,
    version: u8 = 30,
    /// UTF-8 is set by itself where the name needs it.
    flags: u16 = 0,
    method: u16 = stored,
    dos: u32 = 0,
    crc: u32 = 0,
    csize: u64 = 0,
    size: u64 = 0,
    offset: u64 = 0,
    internal: u16 = 0,
    external: u32 = 0,
    /// The local header has room for sizes of 4 GiB and more. This must be known
    /// before the data is written.
    zip64: bool = false,

    fn allFlags(n: *const New) u16 {
        if (n.flags & flag_utf8 != 0) return n.flags;
        for (n.name) |c| if (c >= 0x80) return if (std.unicode.utf8ValidateSlice(n.name)) n.flags | flag_utf8 else n.flags;
        return n.flags;
    }

    fn needs(n: *const New, sixty_four: bool) u16 {
        if (sixty_four) return 45;
        return if (n.method == deflated) 20 else 10;
    }

    /// Whether the sizes fit the header that `zip64` chose.
    pub fn fits(n: *const New) bool {
        return n.zip64 or n.csize < 0xffffffff and n.size < 0xffffffff;
    }
};

pub const WriteError = error{ WriteFailed, NameTooLong };

fn put(w: *Writer, comptime T: type, v: T) Writer.Error!void {
    try w.writeInt(T, v, .little);
}

fn low(v: u64) u32 {
    return if (v >= 0xffffffff) 0xffffffff else @intCast(v);
}

fn len16(n: usize) error{NameTooLong}!u16 {
    return std.math.cast(u16, n) orelse error.NameTooLong;
}

pub fn writeLocal(w: *Writer, n: *const New) WriteError!void {
    std.debug.assert(n.fits());
    const f = n.allFlags();
    // With a descriptor the sizes are not known yet.
    const later = f & flag_descriptor != 0;
    try put(w, u32, sig_local);
    try put(w, u16, n.needs(n.zip64));
    try put(w, u16, f);
    try put(w, u16, n.method);
    try put(w, u16, @truncate(n.dos));
    try put(w, u16, @truncate(n.dos >> 16));
    try put(w, u32, if (later) 0 else n.crc);
    try put(w, u32, if (n.zip64) 0xffffffff else if (later) 0 else low(n.csize));
    try put(w, u32, if (n.zip64) 0xffffffff else if (later) 0 else low(n.size));
    try put(w, u16, try len16(n.name.len));
    try put(w, u16, try len16(n.extra_local.len + @as(usize, if (n.zip64) 20 else 0)));
    try w.writeAll(n.name);
    if (n.zip64) {
        try put(w, u16, 1);
        try put(w, u16, 16);
        try put(w, u64, if (later) 0 else n.size);
        try put(w, u64, if (later) 0 else n.csize);
    }
    try w.writeAll(n.extra_local);
}

/// What follows the data when `flag_descriptor` is set.
pub fn writeDescriptor(w: *Writer, n: *const New) Writer.Error!void {
    try put(w, u32, sig_descriptor);
    try put(w, u32, n.crc);
    if (n.zip64) {
        try put(w, u64, n.csize);
        try put(w, u64, n.size);
    } else {
        try put(w, u32, @intCast(n.csize));
        try put(w, u32, @intCast(n.size));
    }
}

pub fn writeCentral(w: *Writer, n: *const New) WriteError!void {
    var big: [3]u64 = undefined;
    var k: usize = 0;
    for ([_]u64{ n.size, n.csize, n.offset }) |v| if (v >= 0xffffffff) {
        big[k] = v;
        k += 1;
    };
    try put(w, u32, sig_central);
    try w.writeByte(n.version);
    try w.writeByte(n.host);
    try put(w, u16, n.needs(n.zip64 or k > 0));
    try put(w, u16, n.allFlags());
    try put(w, u16, n.method);
    try put(w, u16, @truncate(n.dos));
    try put(w, u16, @truncate(n.dos >> 16));
    try put(w, u32, n.crc);
    try put(w, u32, low(n.csize));
    try put(w, u32, low(n.size));
    try put(w, u16, try len16(n.name.len));
    try put(w, u16, try len16(n.extra_central.len + if (k > 0) 4 + k * 8 else 0));
    try put(w, u16, try len16(n.comment.len));
    try put(w, u16, 0);
    try put(w, u16, n.internal);
    try put(w, u32, n.external);
    try put(w, u32, low(n.offset));
    try w.writeAll(n.name);
    if (k > 0) {
        try put(w, u16, 1);
        try put(w, u16, @intCast(k * 8));
        for (big[0..k]) |v| try put(w, u64, v);
    }
    try w.writeAll(n.extra_central);
    try w.writeAll(n.comment);
}

/// The end of the archive, for `count` entries and a directory of `size` bytes at `off`.
pub fn writeEnd(w: *Writer, count: u64, size: u64, off: u64, comment: []const u8, zip64: bool) WriteError!void {
    if (zip64 or count >= 0xffff or size >= 0xffffffff or off >= 0xffffffff) {
        try put(w, u32, sig_end64);
        try put(w, u64, end64_len - 12);
        try put(w, u16, 3 << 8 | 45);
        try put(w, u16, 45);
        try put(w, u32, 0);
        try put(w, u32, 0);
        try put(w, u64, count);
        try put(w, u64, count);
        try put(w, u64, size);
        try put(w, u64, off);
        try put(w, u32, sig_locator);
        try put(w, u32, 0);
        try put(w, u64, off + size);
        try put(w, u32, 1);
    }
    const c: u16 = @intCast(@min(count, 0xffff));
    try put(w, u32, sig_end);
    try put(w, u16, 0);
    try put(w, u16, 0);
    try put(w, u16, c);
    try put(w, u16, c);
    try put(w, u32, low(size));
    try put(w, u32, low(off));
    try put(w, u16, try len16(comment.len));
    try w.writeAll(comment);
}

test {
    _ = @import("zip_test.zig");
}
