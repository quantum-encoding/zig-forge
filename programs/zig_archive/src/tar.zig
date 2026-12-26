//! tar: reading v7, ustar, pax, GNU and star archives, writing ustar, pax and GNU.
//!
//! After POSIX.1-2024 (pax) and the GNU tar manual, "Basic Tar Format". The reader takes one
//! pass over the caller's `std.Io.Reader`. Where programs disagree about what an archive
//! holds, it refuses the archive: a stream has only one meaning here.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const block = 512;
pub const Block = [block]u8;

pub const Kind = enum {
    file,
    hard_link,
    symlink,
    char_device,
    block_device,
    dir,
    fifo,
    /// A type that only `Entry.typeflag` tells. It may have data.
    other,
};

pub const Time = struct {
    sec: i64 = 0,
    /// Always counts forwards, also before 1970.
    nsec: u32 = 0,
};

pub const Record = struct { key: []const u8, value: []const u8 };
pub const Segment = struct { offset: u64, len: u64 };

pub const Entry = struct {
    /// As the archive has it: it may be absolute, hold ".." or end in a slash.
    name: []const u8,
    /// What a link leads to.
    link: []const u8 = "",
    kind: Kind = .file,
    /// Set by the reader; the writer goes by `kind`.
    typeflag: u8 = '0',
    mode: u16 = 0o644,
    uid: u64 = 0,
    gid: u64 = 0,
    uname: []const u8 = "",
    gname: []const u8 = "",
    /// Of the file, with its holes.
    size: u64 = 0,
    mtime: Time = .{},
    atime: ?Time = null,
    ctime: ?Time = null,
    major: u32 = 0,
    minor: u32 = 0,
    /// The parts of a sparse file that are not holes. The writer writes holes as zeros.
    sparse: ?[]const Segment = null,
    /// The pax records of this entry alone, those that the fields above come from included.
    /// The writer wants only others here, such as SCHILY.xattr.*.
    records: []const Record = &.{},
};

// ── Fields ──────────────────────────────────────────────────────────────────

fn isZero(b: []const u8) bool {
    return std.mem.allEqual(u8, b, 0);
}

/// A number in octal, or in base 256 if the first byte has its top bit set. Null: neither.
/// An empty field is `if_empty`.
fn number(f: []const u8, if_empty: ?i64) ?i64 {
    if (f[0] & 0x80 != 0) {
        const negative = f[0] & 0x40 != 0;
        var v: i64 = if (negative) -1 else 0;
        for (f, 0..) |c, i| {
            const b: u8 = if (i == 0) (if (negative) c else c & 0x7f) else c;
            v = std.math.mul(i64, v, 256) catch return null;
            v |= b;
        }
        return v;
    }
    const t = std.mem.trimStart(u8, f, " ");
    var v: u64 = 0;
    var i: usize = 0;
    while (i < t.len and t[i] >= '0' and t[i] <= '7') : (i += 1) {
        // A field has at most 12 digits.
        v = v * 8 + (t[i] - '0');
    }
    for (t[i..]) |c| if (c != 0 and c != ' ') return null;
    if (i == 0) return if_empty;
    return @intCast(v);
}

fn unsigned(f: []const u8, if_empty: ?i64) ?u64 {
    return std.math.cast(u64, number(f, if_empty) orelse return null);
}

fn sums(b: *const Block) struct { u: u32, s: i32 } {
    var u: u32 = 0;
    var s: i32 = 0;
    for (b, 0..) |c, i| {
        const x: u8 = if (i >= 148 and i < 156) ' ' else c;
        u += x;
        s += @as(i8, @bitCast(x));
    }
    return .{ .u = u, .s = s };
}

/// Some old programs added up signed characters.
fn checksumFits(b: *const Block) bool {
    const want = number(b[148..156], null) orelse return false;
    const s = sums(b);
    return want == s.u or want == s.s;
}

// ── Reading ─────────────────────────────────────────────────────────────────

pub const Error = error{
    /// No header where one has to be, or one whose numbers make no sense.
    BadHeader,
    /// Extended attributes, a long name or a sparse map that make no sense.
    BadRecord,
    /// Programs would disagree on what this is, such as a link that says it has data.
    Ambiguous,
    /// A sparse format that is not known.
    Unsupported,
    /// Something is larger than `Limits` allow.
    LimitExceeded,
    /// The input ends before the archive does.
    Truncated,
    /// Something other than zeros follows the archive.
    TrailingData,
    /// The caller's reader failed.
    ReadFailed,
    OutOfMemory,
};

pub const Limits = struct {
    /// All that stands before the header of one entry: long names and pax records, in bytes.
    meta: u32 = 1 << 20,
    /// Records that hold for all entries that follow, and their bytes.
    global_records: u16 = 256,
    global_bytes: u32 = 64 << 10,
    /// Parts of one sparse file.
    segments: u32 = 1 << 20,
};

pub const Options = struct {
    limits: Limits = .{},
    /// What may follow the two blocks of zeros.
    trailing: enum {
        /// Only more zeros, which programs write to fill the last record.
        zeros,
        /// Anything. It is left unread.
        leave,
    } = .zeros,
    /// Take the end of the input for the end of the archive, though nothing tells it from
    /// one that was cut off.
    allow_missing_end: bool = false,
};

/// What pax records say instead of a header.
const Over = struct {
    path: ?[]const u8 = null,
    link: ?[]const u8 = null,
    uname: ?[]const u8 = null,
    gname: ?[]const u8 = null,
    size: ?u64 = null,
    uid: ?u64 = null,
    gid: ?u64 = null,
    mtime: ?Time = null,
    atime: ?Time = null,
    ctime: ?Time = null,
    sparse_name: ?[]const u8 = null,
    sparse_size: ?u64 = null,
    sparse_map: ?[]const u8 = null,
    sparse_major: ?u64 = null,
    sparse_minor: ?u64 = null,
    sparse_blocks: ?u64 = null,
    /// What star says of sparse files. Some programs take it for the size.
    star_size: ?u64 = null,
    segments: std.ArrayList(Segment) = .empty,
    /// The last sparse record was an offset, which its length has to follow.
    half: bool = false,

    const Key = enum {
        path,
        linkpath,
        uname,
        gname,
        size,
        uid,
        gid,
        mtime,
        atime,
        ctime,
        @"GNU.sparse.name",
        @"GNU.sparse.realsize",
        @"GNU.sparse.size",
        @"GNU.sparse.map",
        @"GNU.sparse.major",
        @"GNU.sparse.minor",
        @"GNU.sparse.offset",
        @"GNU.sparse.numbytes",
        @"GNU.sparse.numblocks",
        @"SCHILY.realsize",
    };

    fn set(o: *Over, a: Allocator, limits: Limits, r: Record) Error!void {
        const key = std.meta.stringToEnum(Key, r.key) orelse return;
        const v = r.value;
        switch (key) {
            // pax takes this for no record at all, others for an empty name or no data.
            .path, .linkpath, .size, .@"GNU.sparse.name" => if (v.len == 0) return error.Ambiguous,
            else => {},
        }
        switch (key) {
            .path => o.path = try text(v),
            .linkpath => o.link = try text(v),
            .uname => o.uname = try text(v),
            .gname => o.gname = try text(v),
            .size => o.size = try count(v),
            .uid => o.uid = try count(v),
            .gid => o.gid = try count(v),
            .mtime => o.mtime = try moment(v),
            .atime => o.atime = try moment(v),
            .ctime => o.ctime = try moment(v),
            .@"GNU.sparse.name" => o.sparse_name = try text(v),
            .@"GNU.sparse.realsize", .@"GNU.sparse.size" => {
                const n = try count(v);
                if (o.sparse_size != null and n != o.sparse_size) return error.Ambiguous;
                o.sparse_size = n;
            },
            .@"GNU.sparse.map" => o.sparse_map = v,
            .@"GNU.sparse.major" => o.sparse_major = try count(v),
            .@"GNU.sparse.minor" => o.sparse_minor = try count(v),
            .@"GNU.sparse.numblocks" => {
                // It begins a map for libarchive, while others only count.
                if (o.segments.items.len > 0) return error.Ambiguous;
                o.sparse_blocks = try count(v);
            },
            .@"SCHILY.realsize" => o.star_size = try count(v),
            .@"GNU.sparse.offset" => {
                if (o.half) return error.BadRecord;
                if (o.segments.items.len >= limits.segments) return error.LimitExceeded;
                try o.segments.append(a, .{ .offset = try count(v) orelse return error.BadRecord, .len = 0 });
                o.half = true;
            },
            .@"GNU.sparse.numbytes" => {
                if (!o.half) return error.BadRecord;
                o.segments.items[o.segments.items.len - 1].len = try count(v) orelse return error.BadRecord;
                o.half = false;
            },
        }
    }

    /// An empty value takes back what was said before.
    fn text(v: []const u8) Error!?[]const u8 {
        if (std.mem.indexOfScalar(u8, v, 0) != null) return error.BadRecord;
        return if (v.len == 0) null else v;
    }

    fn count(v: []const u8) Error!?u64 {
        return if (v.len == 0) null else try decimal(v);
    }

    fn moment(v: []const u8) Error!?Time {
        if (v.len == 0) return null;
        const negative = v[0] == '-';
        const t = if (negative) v[1..] else v;
        const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
        const whole = std.math.cast(i64, try decimal(t[0..dot])) orelse return error.BadRecord;
        var ns: u32 = 0;
        if (dot < t.len) {
            const f = t[dot + 1 ..];
            for (f) |c| if (!std.ascii.isDigit(c)) return error.BadRecord;
            for (0..9) |i| ns = ns * 10 + if (i < f.len) f[i] - '0' else 0;
        }
        if (!negative) return .{ .sec = whole, .nsec = ns };
        // Written as a sign and a magnitude.
        if (ns == 0) return .{ .sec = -whole };
        return .{ .sec = -whole - 1, .nsec = 1_000_000_000 - ns };
    }

    fn isSparse(o: *const Over) bool {
        return o.sparse_name != null or o.sparse_size != null or o.sparse_map != null or
            o.sparse_major != null or o.sparse_minor != null or o.sparse_blocks != null or o.segments.items.len > 0;
    }
};

/// Digits and nothing else, unlike `std.fmt.parseInt`.
fn decimal(v: []const u8) error{BadRecord}!u64 {
    if (v.len == 0) return error.BadRecord;
    var n: u64 = 0;
    for (v) |c| {
        if (!std.ascii.isDigit(c)) return error.BadRecord;
        n = std.math.mul(u64, n, 10) catch return error.BadRecord;
        n = std.math.add(u64, n, c - '0') catch return error.BadRecord;
    }
    return n;
}

pub const Reader = struct {
    in: *std.Io.Reader,
    options: Options,
    /// Bytes of the archive taken from `in`.
    at: u64 = 0,
    /// What belongs to the present entry.
    arena: std.heap.ArenaAllocator,
    global_arena: std.heap.ArenaAllocator,
    globals: std.ArrayList(Record) = .empty,
    global_bytes: usize = 0,

    /// Bytes of the entry in the archive that are not read yet, and the padding after them.
    stored: u64 = 0,
    padding: u64 = 0,
    /// Place in the file and its size. The parts not reached yet, or null for no holes.
    pos: u64 = 0,
    size: u64 = 0,
    map: ?[]const Segment = null,

    ended: bool = false,
    /// Nothing after an error can be trusted, so it stays.
    failure: ?Error = null,

    pub fn init(gpa: Allocator, in: *std.Io.Reader, options: Options) Reader {
        return .{ .in = in, .options = options, .arena = .init(gpa), .global_arena = .init(gpa) };
    }

    pub fn deinit(r: *Reader) void {
        r.arena.deinit();
        r.global_arena.deinit();
        r.* = undefined;
    }

    /// The next entry, or null after the end of the archive. What the entry points to is
    /// valid until the next call. Data that was not read is passed over.
    pub fn next(r: *Reader) Error!?Entry {
        if (r.failure) |e| return e;
        if (r.ended) return null;
        return r.advance() catch |e| r.fail(e);
    }

    /// The next bytes of the entry's contents, holes as zeros. 0 at their end, or if `buf`
    /// is empty.
    pub fn read(r: *Reader, buf: []u8) Error!usize {
        if (r.failure) |e| return e;
        if (buf.len == 0 or r.pos == r.size) return 0;
        const h = r.holeLeft();
        if (h > 0) {
            const n: usize = @intCast(@min(h, buf.len));
            @memset(buf[0..n], 0);
            r.pass(n);
            return n;
        }
        const n: usize = @intCast(@min(buf.len, r.partLeft()));
        r.take(buf[0..n]) catch |e| return r.fail(e);
        r.stored -= n;
        r.pass(n);
        return n;
    }

    /// Pass over the hole that comes next in the file, if one does, and return its length.
    pub fn skipHole(r: *Reader) u64 {
        const h = r.holeLeft();
        r.pass(h);
        return h;
    }

    /// Give the rest of the entry's contents to `out`.
    pub fn stream(r: *Reader, out: *std.Io.Writer) (Error || error{WriteFailed})!void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try r.read(&buf);
            if (n == 0) return;
            try out.writeAll(buf[0..n]);
        }
    }

    fn fail(r: *Reader, e: Error) Error {
        r.failure = e;
        return e;
    }

    fn holeLeft(r: *const Reader) u64 {
        const m = r.map orelse return 0;
        const until = if (m.len > 0) m[0].offset else r.size;
        return until -| r.pos;
    }

    /// Bytes up to the next hole or the end.
    fn partLeft(r: *const Reader) u64 {
        const m = r.map orelse return r.size - r.pos;
        return m[0].offset + m[0].len - r.pos;
    }

    fn pass(r: *Reader, n: u64) void {
        r.pos += n;
        if (r.map) |*m| while (m.len > 0 and r.pos >= m.*[0].offset + m.*[0].len) {
            m.* = m.*[1..];
        };
    }

    fn take(r: *Reader, buf: []u8) Error!void {
        r.in.readSliceAll(buf) catch |e| return switch (e) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => error.ReadFailed,
        };
        r.at += buf.len;
    }

    /// A whole block, or null if the input ends before its first byte.
    fn takeBlock(r: *Reader, b: *Block) Error!?void {
        const n = r.in.readSliceShort(b) catch return error.ReadFailed;
        r.at += n;
        if (n == 0) return null;
        if (n < block) return error.Truncated;
    }

    fn skip(r: *Reader, n: u64) Error!void {
        r.in.discardAll64(n) catch |e| return switch (e) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => error.ReadFailed,
        };
        r.at += n;
    }

    fn end(r: *Reader) Error!void {
        r.ended = true;
        if (r.options.trailing == .leave) return;
        var b: [block]u8 = undefined;
        while (true) {
            const n = r.in.readSliceShort(&b) catch return error.ReadFailed;
            r.at += n;
            if (!isZero(b[0..n])) return error.TrailingData;
            if (n < b.len) return;
        }
    }

    fn advance(r: *Reader) Error!?Entry {
        try r.skip(r.stored);
        try r.skip(r.padding);
        r.stored = 0;
        r.padding = 0;
        r.pos = 0;
        r.size = 0;
        r.map = null;
        _ = r.arena.reset(.{ .retain_with_limit = 64 << 10 });
        const a = r.arena.allocator();
        const limits = r.options.limits;

        var own: []const Record = &.{};
        var long_name: ?[]const u8 = null;
        var long_link: ?[]const u8 = null;
        var extended = false;
        var meta: u64 = 0;
        var b: Block = undefined;
        while (true) {
            try r.takeBlock(&b) orelse {
                if (meta > 0 or !r.options.allow_missing_end) return error.Truncated;
                r.ended = true;
                return null;
            };
            if (isZero(&b)) {
                if (meta > 0) return error.BadHeader;
                try r.takeBlock(&b) orelse {
                    if (!r.options.allow_missing_end) return error.Truncated;
                    r.ended = true;
                    return null;
                };
                if (!isZero(&b)) return error.BadHeader;
                try r.end();
                return null;
            }
            if (!checksumFits(&b)) return error.BadHeader;
            const flag = b[156];
            switch (flag) {
                'L', 'K', 'x', 'X', 'g' => {},
                else => break,
            }
            const size = unsigned(b[124..136], null) orelse return error.BadHeader;
            meta += block + size;
            if (meta > @as(u64, limits.meta) + block) return error.LimitExceeded;
            const text = try a.alloc(u8, @intCast(size));
            try r.take(text);
            // CPython reads the padding as well.
            var filler: Block = undefined;
            const rest = filler[0..@intCast(paddingOf(size))];
            try r.take(rest);
            if (!isZero(rest)) return error.Ambiguous;
            switch (flag) {
                'L', 'K' => {
                    const which = if (flag == 'L') &long_name else &long_link;
                    if (which.* != null) return error.Ambiguous;
                    const stop = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
                    if (stop == 0 or !isZero(text[stop..])) return error.BadRecord;
                    which.* = text[0..stop];
                },
                'g' => {
                    // Some programs forget what they read for the entry when these follow.
                    if (extended or long_name != null or long_link != null) return error.Ambiguous;
                    try r.addGlobals(try parseRecords(a, text));
                },
                else => {
                    if (extended) return error.Ambiguous;
                    extended = true;
                    own = try parseRecords(a, text);
                },
            }
        }

        var over: Over = .{};
        for (r.globals.items) |g| try over.set(a, limits, g);
        for (own) |x| try over.set(a, limits, x);
        if (over.half) return error.BadRecord;
        if (long_name != null and over.path != null or long_link != null and over.link != null) return error.Ambiguous;

        const posix = std.mem.eql(u8, b[257..263], "ustar\x00");
        const gnu = std.mem.eql(u8, b[257..265], "ustar  \x00");
        const star = posix and std.mem.eql(u8, b[508..512], "tar\x00");
        var e: Entry = .{ .name = "", .typeflag = b[156], .records = own };
        e.kind = switch (e.typeflag) {
            0, '0', '7', 'S' => .file,
            '1' => .hard_link,
            '2' => .symlink,
            '3' => .char_device,
            '4' => .block_device,
            '5' => .dir,
            '6' => .fifo,
            else => .other,
        };
        // Of what is no prefix here, some programs make one.
        if (gnu and (number(b[345..357], 0) == null or number(b[357..369], 0) == null) or
            !gnu and !posix and b[345] != 0) return error.Ambiguous;
        const name = std.mem.sliceTo(b[0..100], 0);
        const prefix: []const u8 = if (posix) std.mem.sliceTo(b[345..if (star) 476 else 500], 0) else "";
        e.name = long_name orelse over.path orelse if (prefix.len > 0)
            try std.mem.concat(a, u8, &.{ prefix, "/", name })
        else
            try a.dupe(u8, name);
        e.link = long_link orelse over.link orelse try a.dupe(u8, std.mem.sliceTo(b[157..257], 0));
        // Some programs put the type of the file here as well.
        e.mode = @intCast((unsigned(b[100..108], 0) orelse return error.BadHeader) & 0o7777);
        e.uid = over.uid orelse unsigned(b[108..116], 0) orelse return error.BadHeader;
        e.gid = over.gid orelse unsigned(b[116..124], 0) orelse return error.BadHeader;
        e.mtime = over.mtime orelse .{ .sec = number(b[136..148], 0) orelse return error.BadHeader };
        e.atime = over.atime;
        e.ctime = over.ctime;
        if (posix or gnu) {
            e.uname = over.uname orelse try a.dupe(u8, std.mem.sliceTo(b[265..297], 0));
            e.gname = over.gname orelse try a.dupe(u8, std.mem.sliceTo(b[297..329], 0));
            if (e.kind == .char_device or e.kind == .block_device) {
                e.major = std.math.cast(u32, unsigned(b[329..337], 0) orelse return error.BadHeader) orelse return error.BadHeader;
                e.minor = std.math.cast(u32, unsigned(b[337..345], 0) orelse return error.BadHeader) orelse return error.BadHeader;
            }
        } else {
            e.uname = over.uname orelse "";
            e.gname = over.gname orelse "";
        }
        // Programs that do not know these write other things there.
        if (star or gnu) {
            const from: usize = if (star) 476 else 345;
            if (e.atime == null) if (number(b[from..][0..12], null)) |t| {
                e.atime = .{ .sec = t };
            };
            if (e.ctime == null) if (number(b[from + 12 ..][0..12], null)) |t| {
                e.ctime = .{ .sec = t };
            };
        }

        const noted = unsigned(b[124..136], null) orelse return error.BadHeader;
        r.stored = over.size orelse noted;
        r.padding = paddingOf(r.stored);
        e.size = r.stored;
        if (e.typeflag == 'S') {
            if (over.isSparse()) return error.Ambiguous;
            // Without GNU's magic libarchive takes it for a file without holes.
            if (!gnu) return error.Ambiguous;
            e.size = unsigned(b[483..495], null) orelse return error.BadRecord;
            e.sparse = try r.oldSparse(&b);
        } else if (over.isSparse()) {
            if (e.kind != .file) return error.BadRecord;
            // GNU tar goes on at another place behind such a file if the magic is not pax's.
            if (!posix) return error.Ambiguous;
            e.size = over.sparse_size orelse return error.BadRecord;
            if (over.sparse_name) |s| {
                // GNU's own `path` is a made up name for programs that do not know these.
                if (over.path) |x| if (!std.mem.eql(u8, x, s) and std.mem.indexOf(u8, x, "GNUSparseFile.") == null) return error.Ambiguous;
                e.name = s;
            }
            if (over.sparse_major) |major| {
                if (major == 1) {
                    if (over.sparse_minor == null) return error.Ambiguous;
                    if (over.sparse_minor != 0) return error.Unsupported;
                    if (over.sparse_map != null or over.segments.items.len > 0) return error.Ambiguous;
                    e.sparse = try r.mapFromData();
                } else if (major != 0) return error.Unsupported;
            }
            if (e.sparse == null) e.sparse = if (over.sparse_map) |s| from_text: {
                if (over.segments.items.len > 0) return error.Ambiguous;
                break :from_text try mapFromText(a, limits, s);
            } else if (over.sparse_blocks != null) over.segments.items else return error.Ambiguous;
            if (over.sparse_blocks) |n| if (n != e.sparse.?.len) return error.Ambiguous;
        }
        if (e.sparse) |m| {
            try checkMap(m, e.size, r.stored);
            // GNU tar ends every map with a part, if an empty one. Some programs go by that.
            if (m.len == 0 and e.size > 0) return error.Ambiguous;
        }
        if (over.star_size) |n| if (n != e.size) return error.Ambiguous;

        if (e.name.len == 0) return error.BadHeader;
        // v7 has no other mark for a directory.
        if (e.kind == .file and e.name[e.name.len - 1] == '/') {
            if (e.sparse != null) return error.Ambiguous;
            e.kind = .dir;
        }
        switch (e.kind) {
            .file, .other => {},
            // Some programs pass over the data that such a header announces, some do not.
            else => if (r.stored != 0) return error.Ambiguous,
        }
        if ((e.kind == .symlink or e.kind == .hard_link) and e.link.len == 0) return error.BadHeader;
        r.size = e.size;
        r.map = e.sparse;
        r.pass(0);
        return e;
    }

    fn addGlobals(r: *Reader, records: []const Record) Error!void {
        for (records) |x| {
            // For all files alike these make no sense, and few programs heed them.
            for ([_][]const u8{ "path", "linkpath", "size" }) |k| if (std.mem.eql(u8, x.key, k)) return error.Ambiguous;
            if (std.mem.startsWith(u8, x.key, "GNU.sparse.")) return error.Ambiguous;
            const a = r.global_arena.allocator();
            r.global_bytes += x.key.len + x.value.len;
            if (r.global_bytes > r.options.limits.global_bytes) return error.LimitExceeded;
            const value = try a.dupe(u8, x.value);
            for (r.globals.items) |*g| {
                if (std.mem.eql(u8, g.key, x.key)) {
                    g.value = value;
                    break;
                }
            } else {
                if (r.globals.items.len >= r.options.limits.global_records) return error.LimitExceeded;
                try r.globals.append(a, .{ .key = try a.dupe(u8, x.key), .value = value });
            }
        }
    }

    /// The map in a header of type S, which goes on in blocks of its own.
    fn oldSparse(r: *Reader, head: *const Block) Error![]const Segment {
        var list: std.ArrayList(Segment) = .empty;
        var full = try r.oldSegments(&list, head[386..482]);
        var more = head[482] != 0;
        while (more) {
            // The map has ended and is said to go on: GNU tar takes the next block for contents,
            // others for more of the map.
            if (!full) return error.Ambiguous;
            var b: Block = undefined;
            try r.take(&b);
            full = try r.oldSegments(&list, b[0..504]);
            more = b[504] != 0;
        }
        return list.items;
    }

    /// False if the map ends before `f` does.
    fn oldSegments(r: *Reader, list: *std.ArrayList(Segment), f: []const u8) Error!bool {
        var i: usize = 0;
        while (i + 24 <= f.len) : (i += 24) {
            if (f[i + 12] == 0) return false;
            if (list.items.len >= r.options.limits.segments) return error.LimitExceeded;
            try list.append(r.arena.allocator(), .{
                .offset = unsigned(f[i..][0..12], null) orelse return error.BadRecord,
                .len = unsigned(f[i + 12 ..][0..12], null) orelse return error.BadRecord,
            });
        }
        return true;
    }

    /// Version 1.0 has the map before the data, as lines that are filled up to a block.
    fn mapFromData(r: *Reader) Error![]const Segment {
        var list: std.ArrayList(Segment) = .empty;
        var want: ?u64 = null;
        var offset: ?u64 = null;
        var line: [20]u8 = undefined;
        var n: usize = 0;
        while (true) {
            if (r.stored < block) return error.BadRecord;
            var b: Block = undefined;
            try r.take(&b);
            r.stored -= block;
            for (b) |c| {
                if (c != '\n') {
                    if (n == line.len) return error.BadRecord;
                    line[n] = c;
                    n += 1;
                    continue;
                }
                const v = try decimal(line[0..n]);
                n = 0;
                if (want == null) {
                    if (v > r.options.limits.segments) return error.LimitExceeded;
                    want = v;
                } else if (offset) |o| {
                    try list.append(r.arena.allocator(), .{ .offset = o, .len = v });
                    offset = null;
                } else offset = v;
                if (list.items.len == want.?) return list.items;
            }
        }
    }
};

fn paddingOf(size: u64) u64 {
    return (block - size % block) % block;
}

fn parseRecords(a: Allocator, all: []const u8) Error![]const Record {
    var list: std.ArrayList(Record) = .empty;
    var s = all;
    while (s.len > 0) {
        const space = std.mem.indexOfScalar(u8, s[0..@min(s.len, 21)], ' ') orelse return error.BadRecord;
        const n = std.math.cast(usize, try decimal(s[0..space])) orelse return error.BadRecord;
        if (n <= space + 1 or n > s.len or s[n - 1] != '\n') return error.BadRecord;
        const x = s[space + 1 .. n - 1];
        const eq = std.mem.indexOfScalar(u8, x, '=') orelse return error.BadRecord;
        if (eq == 0) return error.BadRecord;
        try list.append(a, .{ .key = x[0..eq], .value = x[eq + 1 ..] });
        s = s[n..];
    }
    return list.items;
}

fn mapFromText(a: Allocator, limits: Limits, s: []const u8) Error![]const Segment {
    var list: std.ArrayList(Segment) = .empty;
    if (s.len == 0) return list.items;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |offset| {
        if (list.items.len >= limits.segments) return error.LimitExceeded;
        try list.append(a, .{ .offset = try decimal(offset), .len = try decimal(it.next() orelse return error.BadRecord) });
    }
    return list.items;
}

/// Segments have to be in order, inside the file, and add up to the data.
fn checkMap(map: []const Segment, size: u64, stored: u64) Error!void {
    var at: u64 = 0;
    var sum: u64 = 0;
    for (map) |s| {
        if (s.offset < at) return error.BadRecord;
        at = std.math.add(u64, s.offset, s.len) catch return error.BadRecord;
        if (at > size) return error.BadRecord;
        sum += s.len;
    }
    if (sum != stored) return error.BadRecord;
}

// ── Writing ─────────────────────────────────────────────────────────────────

pub const Format = enum { ustar, pax, gnu };

pub const WriteError = error{
    /// The format has no room for this name, link or number. pax has room for all.
    DoesNotFit,
    /// An entry that no archive can hold, such as a name with a NUL.
    BadEntry,
    /// More or less data than `size` announced.
    WrongSize,
    /// The caller's writer failed.
    WriteFailed,
    OutOfMemory,
};

pub const WriteOptions = struct {
    format: Format = .pax,
    /// The archive's length becomes a multiple of this, itself a multiple of 512.
    record: u32 = 20 * block,
};

pub const Writer = struct {
    out: *std.Io.Writer,
    options: WriteOptions,
    /// Bytes written so far.
    at: u64 = 0,
    left: u64 = 0,
    padding: u64 = 0,
    extended: std.Io.Writer.Allocating,

    pub fn init(gpa: Allocator, out: *std.Io.Writer, options: WriteOptions) Writer {
        std.debug.assert(options.record > 0 and options.record % block == 0);
        return .{ .out = out, .options = options, .extended = .init(gpa) };
    }

    pub fn deinit(w: *Writer) void {
        w.extended.deinit();
        w.* = undefined;
    }

    /// Write an entry's header. `e.size` bytes have to follow through `write`. When it does
    /// not fit the format, nothing has been written.
    pub fn begin(w: *Writer, e: Entry) WriteError!void {
        if (w.left != 0) return error.WrongSize;
        try w.zeros(w.padding);
        w.padding = 0;

        const format = w.options.format;
        for ([_][]const u8{ e.name, e.link, e.uname, e.gname }) |s| if (std.mem.indexOfScalar(u8, s, 0) != null) return error.BadEntry;
        const is_link = e.kind == .symlink or e.kind == .hard_link;
        if (e.name.len == 0 or is_link != (e.link.len > 0)) return error.BadEntry;
        if (e.kind != .file and e.size != 0 or e.kind == .other or e.mode > 0o7777 or e.mtime.nsec > 999_999_999) return error.BadEntry;
        const slash = e.name[e.name.len - 1] == '/';
        // To readers the slash means a directory.
        if (slash and e.kind != .dir) return error.BadEntry;
        const full: Name = .{ .text = e.name, .slash = e.kind == .dir and !slash };

        w.extended.clearRetainingCapacity();
        var b: Block = @splat(0);
        var long_name = false;
        const foreign = format == .pax and isForeign(e.name);
        if (foreign) try w.record("path", e.name, full.slash);
        if (full.len() <= 100) {
            full.copy(b[0..100], 0);
        } else if (if (format == .gnu) null else full.split()) |cut| {
            @memcpy(b[345..][0..cut], e.name[0..cut]);
            full.copy(b[0..100], cut + 1);
        } else {
            full.copy(b[0..100], 0);
            switch (format) {
                .gnu => long_name = true,
                .pax => if (!foreign) try w.record("path", e.name, full.slash),
                .ustar => return error.DoesNotFit,
            }
        }
        const long_link = e.link.len > 100;
        copy(b[157..257], e.link);
        if (long_link and format == .ustar) return error.DoesNotFit;
        if (format == .pax and (long_link or isForeign(e.link))) try w.record("linkpath", e.link, false);
        _ = octal(b[100..108], e.mode);
        try w.numberField(b[108..116], "uid", e.uid);
        try w.numberField(b[116..124], "gid", e.gid);
        try w.numberField(b[124..136], "size", e.size);
        if (e.mtime.sec < 0 or !octal(b[136..148], @intCast(e.mtime.sec))) switch (format) {
            .gnu => binary(b[136..148], e.mtime.sec),
            .pax => _ = octal(b[136..148], 0),
            .ustar => return error.DoesNotFit,
        };
        copy(b[265..297], e.uname);
        copy(b[297..329], e.gname);
        for ([_][]const u8{ e.uname, e.gname }, [_][]const u8{ "uname", "gname" }) |s, key| {
            // GNU's readers take all 32 bytes, others want the last one to be a NUL.
            if (s.len >= 32 and format != .pax) return error.DoesNotFit;
            if (format == .pax and (s.len >= 32 or isForeign(s))) try w.record(key, s, false);
        }
        switch (e.kind) {
            .char_device, .block_device => {
                if (!octal(b[329..337], e.major) or !octal(b[337..345], e.minor)) {
                    if (format != .gnu) return error.DoesNotFit;
                    binary(b[329..337], e.major);
                    binary(b[337..345], e.minor);
                }
            },
            else => {},
        }
        if (format == .pax) {
            const t = e.mtime;
            if (t.nsec != 0 or t.sec < 0 or t.sec >= 1 << 33) try w.timeRecord("mtime", t);
            if (e.atime) |x| try w.timeRecord("atime", x);
            if (e.ctime) |x| try w.timeRecord("ctime", x);
            for (e.records) |x| {
                if (x.key.len == 0 or std.mem.indexOfAny(u8, x.key, "=\x00") != null or
                    std.meta.stringToEnum(Over.Key, x.key) != null) return error.BadEntry;
                try w.record(x.key, x.value, false);
            }
        } else if (e.records.len > 0) return error.DoesNotFit;
        b[156] = switch (e.kind) {
            .file => '0',
            .hard_link => '1',
            .symlink => '2',
            .char_device => '3',
            .block_device => '4',
            .dir => '5',
            .fifo => '6',
            .other => unreachable,
        };
        @memcpy(b[257..265], if (format == .gnu) "ustar  \x00" else "ustar\x0000");
        seal(&b);

        // Nothing is refused from here on.
        if (long_link) if (format == .gnu) try w.longText('K', e.link, false);
        if (long_name) try w.longText('L', e.name, full.slash);
        const x = w.extended.written();
        if (x.len > 0) {
            var h: Block = @splat(0);
            headerName(h[0..100], e.name);
            _ = octal(h[100..108], 0o644);
            _ = octal(h[108..116], 0);
            _ = octal(h[116..124], 0);
            if (!octal(h[124..136], x.len)) return error.DoesNotFit;
            _ = octal(h[136..148], @intCast(std.math.clamp(e.mtime.sec, 0, (1 << 33) - 1)));
            h[156] = 'x';
            @memcpy(h[257..265], "ustar\x0000");
            seal(&h);
            try w.raw(&h);
            try w.raw(x);
            try w.zeros(paddingOf(x.len));
        }
        try w.raw(&b);
        w.left = e.size;
        w.padding = paddingOf(e.size);
    }

    /// Some of the present entry's contents.
    pub fn write(w: *Writer, bytes: []const u8) WriteError!void {
        if (bytes.len > w.left) return error.WrongSize;
        try w.raw(bytes);
        w.left -= bytes.len;
    }

    /// An entry whose contents are all there. `e.size` is set from them.
    pub fn add(w: *Writer, e: Entry, contents: []const u8) WriteError!void {
        var x = e;
        x.size = contents.len;
        try w.begin(x);
        try w.write(contents);
    }

    /// The end of the archive. The caller's writer is not flushed.
    pub fn finish(w: *Writer) WriteError!void {
        if (w.left != 0) return error.WrongSize;
        try w.zeros(w.padding + 2 * block);
        w.padding = 0;
        const record_size: u64 = w.options.record;
        try w.zeros((record_size - w.at % record_size) % record_size);
    }

    fn raw(w: *Writer, bytes: []const u8) WriteError!void {
        try w.out.writeAll(bytes);
        w.at += bytes.len;
    }

    fn zeros(w: *Writer, n: u64) WriteError!void {
        try w.out.splatByteAll(0, @intCast(n));
        w.at += n;
    }

    fn numberField(w: *Writer, f: []u8, key: []const u8, v: u64) WriteError!void {
        if (octal(f, v)) return;
        const signed = std.math.cast(i64, v) orelse return error.DoesNotFit;
        switch (w.options.format) {
            // Seven bytes are too few for all numbers.
            .gnu => if (f.len > 8 or v < 1 << 55) binary(f, signed) else return error.DoesNotFit,
            .pax => {
                _ = octal(f, 0);
                var t: [20]u8 = undefined;
                try w.record(key, std.fmt.bufPrint(&t, "{d}", .{v}) catch return error.BadEntry, false);
            },
            .ustar => return error.DoesNotFit,
        }
    }

    /// "LENGTH KEY=VALUE\n", where the length counts itself.
    fn record(w: *Writer, key: []const u8, value: []const u8, slash: bool) WriteError!void {
        const rest = key.len + value.len + @intFromBool(slash) + 3;
        var n = rest + 1;
        while (std.fmt.count("{d}", .{n}) + rest != n) n = std.fmt.count("{d}", .{n}) + rest;
        w.extended.writer.print("{d} {s}={s}{s}\n", .{ n, key, value, if (slash) "/" else "" }) catch return error.OutOfMemory;
    }

    fn timeRecord(w: *Writer, key: []const u8, t: Time) WriteError!void {
        if (t.nsec > 999_999_999) return error.BadEntry;
        var sec: u64 = @abs(t.sec);
        var ns = t.nsec;
        if (t.sec < 0 and ns > 0) {
            sec -= 1;
            ns = 1_000_000_000 - ns;
        }
        var buf: [40]u8 = undefined;
        const sign = if (t.sec < 0) "-" else "";
        const s = if (ns == 0)
            std.fmt.bufPrint(&buf, "{s}{d}", .{ sign, sec }) catch return error.BadEntry
        else
            std.mem.trimEnd(u8, std.fmt.bufPrint(&buf, "{s}{d}.{d:0>9}", .{ sign, sec, ns }) catch return error.BadEntry, "0");
        try w.record(key, s, false);
    }

    fn longText(w: *Writer, flag: u8, s: []const u8, slash: bool) WriteError!void {
        const len = s.len + @intFromBool(slash) + 1;
        var b: Block = @splat(0);
        copy(b[0..100], "././@LongLink");
        _ = octal(b[100..108], 0o644);
        _ = octal(b[108..116], 0);
        _ = octal(b[116..124], 0);
        if (!octal(b[124..136], len)) return error.DoesNotFit;
        _ = octal(b[136..148], 0);
        b[156] = flag;
        @memcpy(b[257..265], "ustar  \x00");
        copy(b[265..297], "root");
        copy(b[297..329], "root");
        seal(&b);
        try w.raw(&b);
        try w.raw(s);
        if (slash) try w.raw("/");
        try w.zeros(1 + paddingOf(len));
    }
};

/// Text whose encoding a header leaves open, while a record says that it is UTF-8.
fn isForeign(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return std.unicode.utf8ValidateSlice(s);
    return false;
}

/// A name with the slash that a directory gets.
const Name = struct {
    text: []const u8,
    slash: bool,

    fn len(n: Name) usize {
        return n.text.len + @intFromBool(n.slash);
    }

    fn copy(n: Name, f: []u8, from: usize) void {
        const k = @min(f.len, n.text.len - from);
        @memcpy(f[0..k], n.text[from..][0..k]);
        if (n.slash and k < f.len) f[k] = '/';
    }

    /// Where ustar's prefix ends: as late as it can.
    fn split(n: Name) ?usize {
        if (n.len() > 256) return null;
        var i = @min(n.len() - 1, 156);
        while (i > 1) {
            i -= 1;
            if (n.text[i] != '/') continue;
            const rest = n.len() - i - 1;
            return if (rest > 0 and rest <= 100) i else null;
        }
        return null;
    }
};

/// Where the records stand for a program that does not know them.
fn headerName(f: *[100]u8, name: []const u8) void {
    const t = std.mem.trimEnd(u8, name, "/");
    const cut = std.mem.lastIndexOfScalar(u8, t, '/');
    var w: std.Io.Writer = .fixed(f);
    w.print("{s}/PaxHeaders/{s}", .{
        if (cut) |i| (if (i == 0) "/" else t[0..i]) else ".",
        t[if (cut) |i| i + 1 else 0..],
    }) catch {}; // Cut off at 100 bytes.
}

fn copy(f: []u8, s: []const u8) void {
    const n = @min(f.len, s.len);
    @memcpy(f[0..n], s[0..n]);
}

/// Digits up to the last byte, which is a NUL.
fn octal(f: []u8, v: u64) bool {
    const digits = f.len - 1;
    if (v >> @intCast(digits * 3) != 0) return false;
    var x = v;
    var i = digits;
    f[digits] = 0;
    while (i > 0) {
        i -= 1;
        f[i] = '0' + @as(u8, @intCast(x & 7));
        x >>= 3;
    }
    return true;
}

fn binary(f: []u8, v: i64) void {
    var x = v;
    var i = f.len;
    while (i > 1) {
        i -= 1;
        f[i] = @truncate(@as(u64, @bitCast(x)));
        x >>= 8;
    }
    f[0] = if (v < 0) 0xff else 0x80;
}

fn seal(b: *Block) void {
    _ = octal(b[148..155], sums(b).u);
    b[155] = ' ';
}
