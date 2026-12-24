//! The tar formats: headers of v7, ustar, GNU and pax archives, read and written.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const block = 512;
pub const Block = [block]u8;

/// A name or attribute record longer than this is a sign of damage.
const max_record = 1 << 20;

pub const Segment = struct { offset: u64, len: u64 };

pub const Member = struct {
    name: []const u8 = "",
    link: []const u8 = "",
    kind: u8 = '0',
    mode: u32 = 0,
    uid: u64 = 0,
    gid: u64 = 0,
    uname: []const u8 = "",
    gname: []const u8 = "",
    /// Bytes of data in the archive.
    stored: u64 = 0,
    /// Size of the file.
    size: u64 = 0,
    mtime: sys.Time = .{ .sec = 0, .nsec = 0 },
    atime: ?sys.Time = null,
    ctime: ?sys.Time = null,
    /// Numbers of a device; `unreadable` if the archive holds none.
    major: u64 = 0,
    minor: u64 = 0,
    /// The parts of a sparse file that are in the archive.
    map: ?[]const Segment = null,
    /// Number of the block its first header is in.
    at: u64 = 0,

    pub fn isDir(m: *const Member) bool {
        return m.kind == '5' or m.kind == 'D';
    }
    pub fn isReg(m: *const Member) bool {
        return switch (m.kind) {
            '1'...'6', 'D', 'V', 'M' => false,
            else => true,
        };
    }
};

/// Holds what belongs to one member; `begin` lets go of it.
var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

pub fn begin() void {
    _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
}

fn keep(s: []const u8) []const u8 {
    return scratch.allocator().dupe(u8, s) catch core.oom();
}

fn join(a: []const u8, b: []const u8) []const u8 {
    return std.mem.concat(scratch.allocator(), u8, &.{ a, "/", b }) catch core.oom();
}

pub const Failure = error{
    /// The archive stops in the middle of a member.
    Truncated,
    /// A record that makes no sense, such as a sparse map that is not in order.
    Damaged,
    ReadFailed,
};

// ── Fields ──────────────────────────────────────────────────────────────────

/// A number in octal, or in base 256 if the first byte's top bit is set.
fn number(f: []const u8) ?i128 {
    if (f[0] == 0x80 or f[0] == 0xff) {
        var v: i128 = if (f[0] == 0xff) -1 else 0;
        for (f[1..]) |c| {
            if (v > std.math.maxInt(i128) >> 9 or v < std.math.minInt(i128) >> 9) return null;
            v = (v << 8) | c;
        }
        return v;
    }
    const t = std.mem.trim(u8, std.mem.sliceTo(std.mem.trimStart(u8, f, " \x00"), 0), " ");
    if (t.len == 0) return 0;
    return std.fmt.parseInt(u64, t, 8) catch null;
}

/// Too large for any device, so that none is made by mistake.
pub const unreadable = std.math.maxInt(u64);

fn unsigned(f: []const u8) ?u64 {
    return std.math.cast(u64, number(f) orelse return null);
}

fn text(f: []const u8) []const u8 {
    return keep(std.mem.sliceTo(f, 0));
}

/// The sum of a header's bytes, with the checksum's own field as spaces.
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

pub fn isZero(b: []const u8) bool {
    return std.mem.allEqual(u8, b, 0);
}

/// Whether the block's checksum fits, computed either way that programs have.
pub fn valid(b: *const Block) bool {
    const want = number(b[148..156]) orelse return false;
    if (isZero(b[148..156])) return false;
    const s = sums(b);
    return want == s.u or want == s.s;
}

// ── Reading ─────────────────────────────────────────────────────────────────

pub const Input = struct {
    fd: sys.fd_t,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    /// Offset in the archive of the next byte to be taken.
    pos: u64 = 0,
    err: sys.Error = error.EIO,
    /// Data of the current member not yet taken, and the padding after it.
    left: u64 = 0,
    pad: u64 = 0,
    seekable: bool = false,

    pub fn init(fd: sys.fd_t) Input {
        const st = sys.fstat(fd) catch null;
        return .{ .fd = fd, .buf = core.alloc(u8, 128 * 1024), .seekable = st != null and st.?.isReg() };
    }

    /// Have `n` bytes in the buffer, or as many as there are.
    pub fn fill(p: *Input, n: usize) Failure![]u8 {
        while (p.end - p.start < n) {
            if (p.start + n > p.buf.len) {
                std.mem.copyForwards(u8, p.buf[0 .. p.end - p.start], p.buf[p.start..p.end]);
                p.end -= p.start;
                p.start = 0;
            }
            const k = sys.read(p.fd, p.buf[p.end..]) catch |e| {
                p.err = e;
                return error.ReadFailed;
            };
            if (k == 0) break;
            p.end += k;
        }
        return p.buf[p.start..@min(p.end, p.start + n)];
    }

    fn take(p: *Input, n: usize) void {
        p.start += n;
        p.pos += n;
    }

    /// The next block, or null at the end. An incomplete one is `Truncated` unless
    /// it is only zeros.
    pub fn next(p: *Input) Failure!?*const Block {
        const b = try p.fill(block);
        if (b.len < block) {
            defer p.take(b.len);
            return if (isZero(b)) null else error.Truncated;
        }
        p.take(block);
        return b[0..block];
    }

    /// Data of the current member; empty when all has been read.
    pub fn data(p: *Input, most: usize) Failure![]const u8 {
        if (p.left == 0) return "";
        const want: usize = @intCast(@min(p.left, most, p.buf.len));
        var b: []const u8 = p.buf[p.start..@min(p.end, p.start + want)];
        if (b.len == 0) b = try p.fill(@min(want, block));
        if (b.len == 0) return error.Truncated;
        p.take(b.len);
        p.left -= b.len;
        return b;
    }

    /// All data of the current member, for records that belong in memory.
    fn whole(p: *Input) Failure![]const u8 {
        if (p.left > max_record) return error.Damaged;
        const r = scratch.allocator().alloc(u8, @intCast(p.left)) catch core.oom();
        var n: usize = 0;
        while (n < r.len) {
            const b = try p.data(r.len - n);
            @memcpy(r[n..][0..b.len], b);
            n += b.len;
        }
        try p.finish();
        return r;
    }

    /// Pass over what is left of the current member.
    pub fn finish(p: *Input) Failure!void {
        var n = p.left +| p.pad;
        p.left = 0;
        p.pad = 0;
        const have = p.end - p.start;
        if (p.seekable and n > have + (1 << 16)) {
            // Go to the last byte and read it, so that a missing end is noticed.
            const skip = n - have - 1;
            if (std.math.cast(i64, skip)) |k| if (sys.seek(p.fd, k, .cur)) |_| {
                p.start = 0;
                p.end = 0;
                p.pos += n - 1;
                n = 1;
            } else |_| {};
        }
        while (n > 0) {
            const b = try p.fill(@intCast(@min(n, block)));
            if (b.len == 0) return error.Truncated;
            p.take(b.len);
            n -= b.len;
        }
    }

    fn expect(p: *Input, size: u64) void {
        p.left = size;
        p.pad = (block - size % block) % block;
    }
};

/// Attributes from pax records, which override the header's fields.
const Records = struct {
    path: ?[]const u8 = null,
    link: ?[]const u8 = null,
    uname: ?[]const u8 = null,
    gname: ?[]const u8 = null,
    size: ?u64 = null,
    uid: ?u64 = null,
    gid: ?u64 = null,
    mtime: ?sys.Time = null,
    atime: ?sys.Time = null,
    ctime: ?sys.Time = null,
    // GNU's sparse files, in versions 0.0, 0.1 and 1.0.
    sparse_name: ?[]const u8 = null,
    sparse_size: ?u64 = null,
    sparse_map: ?[]const u8 = null,
    sparse_major: u64 = 0,
    segments: std.ArrayListUnmanaged(Segment) = .empty,

    fn read(r: *Records, all: []const u8) Failure!void {
        var s = all;
        while (s.len > 0) {
            const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return error.Damaged;
            const n = std.fmt.parseInt(usize, s[0..sp], 10) catch return error.Damaged;
            if (n <= sp + 1 or n > s.len or s[n - 1] != '\n') return error.Damaged;
            const kv = s[sp + 1 .. n - 1];
            s = s[n..];
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.Damaged;
            try r.set(kv[0..eq], kv[eq + 1 ..]);
        }
    }

    fn set(r: *Records, k: []const u8, v: []const u8) Failure!void {
        const eql = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        // A NUL would cut the name short wherever the system sees it.
        const name: ?[]const u8 = if (v.len == 0 or std.mem.indexOfScalar(u8, v, 0) != null) null else v;
        if (eql(k, "path")) r.path = name;
        if (eql(k, "linkpath")) r.link = name;
        if (eql(k, "uname")) r.uname = name;
        if (eql(k, "gname")) r.gname = name;
        if (eql(k, "size")) r.size = try count(v);
        if (eql(k, "uid")) r.uid = try count(v);
        if (eql(k, "gid")) r.gid = try count(v);
        if (eql(k, "mtime")) r.mtime = try parseMoment(v);
        if (eql(k, "atime")) r.atime = try parseMoment(v);
        if (eql(k, "ctime")) r.ctime = try parseMoment(v);
        if (eql(k, "GNU.sparse.name")) r.sparse_name = name;
        if (eql(k, "GNU.sparse.realsize") or eql(k, "GNU.sparse.size")) r.sparse_size = try count(v);
        if (eql(k, "GNU.sparse.map")) r.sparse_map = v;
        if (eql(k, "GNU.sparse.major")) r.sparse_major = try count(v);
        if (eql(k, "GNU.sparse.offset")) r.segments.append(scratch.allocator(), .{ .offset = try count(v), .len = 0 }) catch core.oom();
        if (eql(k, "GNU.sparse.numbytes")) {
            if (r.segments.items.len == 0) return error.Damaged;
            r.segments.items[r.segments.items.len - 1].len = try count(v);
        }
    }

    fn count(v: []const u8) Failure!u64 {
        for (v) |c| if (!std.ascii.isDigit(c)) return error.Damaged;
        return std.fmt.parseInt(u64, v, 10) catch error.Damaged;
    }

    fn parseMoment(v: []const u8) Failure!sys.Time {
        const dot = std.mem.indexOfScalar(u8, v, '.') orelse v.len;
        const sec = std.fmt.parseInt(i64, v[0..dot], 10) catch return error.Damaged;
        var ns: u32 = 0;
        if (dot < v.len) for (0..9) |i| {
            const c = if (dot + 1 + i < v.len) v[dot + 1 + i] else '0';
            if (!std.ascii.isDigit(c)) return error.Damaged;
            ns = ns * 10 + (c - '0');
        };
        // A fraction counts away from zero, a nanosecond field always upwards.
        if (v[0] == '-' and ns > 0) return .{ .sec = std.math.sub(i64, sec, 1) catch return error.Damaged, .nsec = 1_000_000_000 - ns };
        return .{ .sec = sec, .nsec = ns };
    }
};

pub const Step = union(enum) {
    member: Member,
    /// A block of zeros: the end, if another follows.
    zero,
    /// No header where one should be.
    invalid,
    end,
};

/// Attributes that hold for all members that follow.
var global: Records = .{};
/// Whether there are any but comments, and whether the last step read some.
pub var globals: struct { any: bool = false, last: bool = false } = .{};

/// Before another archive is read: such attributes end with their own.
pub fn forgetGlobals() void {
    global = .{};
    globals = .{};
}

fn onlyComments(all: []const u8) bool {
    var s = all;
    while (s.len > 0) {
        const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return false;
        const n = std.fmt.parseInt(usize, s[0..sp], 10) catch return false;
        if (n <= sp + 1 or n > s.len) return false;
        if (!std.mem.startsWith(u8, s[sp + 1 .. n], "comment=")) return false;
        s = s[n..];
    }
    return true;
}

/// Read the next header with everything that extends it. Its texts are valid until
/// the following call.
pub fn next(p: *Input) Failure!Step {
    try p.finish();
    begin();
    globals.last = false;
    const at = p.pos / block;
    var own: Records = global;
    own.segments = .empty;
    var long_name: ?[]const u8 = null;
    var long_link: ?[]const u8 = null;
    while (true) {
        const b = try p.next() orelse return .end;
        if (isZero(b)) return .zero;
        if (!valid(b)) return .invalid;
        const kind = b[156];
        const size = unsigned(b[124..136]) orelse return .invalid;
        switch (kind) {
            'L', 'K', 'x', 'X', 'g' => {
                p.expect(size);
                const s = try p.whole();
                switch (kind) {
                    'L' => long_name = std.mem.sliceTo(s, 0),
                    'K' => long_link = std.mem.sliceTo(s, 0),
                    'g' => {
                        const held = core.dupe(s);
                        if (!onlyComments(held)) globals = .{ .any = true, .last = true };
                        try global.read(held);
                        try own.read(held);
                    },
                    else => try own.read(s),
                }
                continue;
            },
            else => {},
        }
        var m: Member = .{ .kind = if (kind == 0) '0' else kind, .at = at, .stored = size };
        const posix = std.mem.eql(u8, b[257..263], "ustar\x00");
        const gnu = std.mem.eql(u8, b[257..265], "ustar  \x00");
        m.name = text(b[0..100]);
        if (posix and b[345] != 0) m.name = join(text(b[345..500]), m.name);
        m.link = text(b[157..257]);
        m.mode = @truncate(unsigned(b[100..108]) orelse 0);
        m.mode &= 0o7777;
        m.uid = unsigned(b[108..116]) orelse 0;
        m.gid = unsigned(b[116..124]) orelse 0;
        m.mtime.sec = std.math.cast(i64, number(b[136..148]) orelse 0) orelse 0;
        if (posix or gnu) {
            m.uname = text(b[265..297]);
            m.gname = text(b[297..329]);
            m.major = unsigned(b[329..337]) orelse unreadable;
            m.minor = unsigned(b[337..345]) orelse unreadable;
        }
        if (long_name) |s| m.name = s;
        if (long_link) |s| m.link = s;
        if (own.path) |s| m.name = s;
        if (own.link) |s| m.link = s;
        if (own.uname) |s| m.uname = s;
        if (own.gname) |s| m.gname = s;
        if (own.uid) |v| m.uid = v;
        if (own.gid) |v| m.gid = v;
        if (own.mtime) |v| m.mtime = v;
        m.atime = own.atime;
        m.ctime = own.ctime;
        if (own.size) |v| m.stored = v;
        // Old archives mark a directory only by the slash.
        if (m.kind == '0' and std.mem.endsWith(u8, m.name, "/")) m.kind = '5';
        // Links and special files have no data, whatever size is noted.
        switch (m.kind) {
            '1' => if (!posix) {
                m.stored = 0;
            },
            '2', '3', '4', '6', '5' => m.stored = 0,
            else => {},
        }
        m.size = m.stored;
        if (kind == 'S') try oldSparse(p, b, &m);
        p.expect(m.stored);
        if (own.sparse_name) |s| m.name = s;
        if (own.sparse_size) |real| {
            m.size = real;
            if (own.sparse_major >= 1) {
                m.map = try mapFromData(p);
                m.stored = p.left;
            } else if (own.sparse_map) |s| {
                m.map = try mapFromText(s);
            } else m.map = own.segments.items;
            try checkMap(&m);
        }
        return .{ .member = m };
    }
}

/// The map in a GNU header of type S, which goes on in blocks of its own.
fn oldSparse(p: *Input, head: *const Block, m: *Member) Failure!void {
    var list: std.ArrayListUnmanaged(Segment) = .empty;
    try segments(&list, head[386..482]);
    m.size = unsigned(head[483..495]) orelse return error.Damaged;
    var more = head[482] != 0;
    while (more) {
        const b = try p.next() orelse return error.Truncated;
        try segments(&list, b[0..504]);
        more = b[504] != 0;
    }
    m.map = list.items;
    try checkMap(m);
}

fn segments(list: *std.ArrayListUnmanaged(Segment), f: []const u8) Failure!void {
    var i: usize = 0;
    while (i + 24 <= f.len) : (i += 24) {
        if (f[i + 12] == 0) return;
        list.append(scratch.allocator(), .{
            .offset = unsigned(f[i..][0..12]) orelse return error.Damaged,
            .len = unsigned(f[i + 12 ..][0..12]) orelse return error.Damaged,
        }) catch core.oom();
    }
}

fn mapFromText(s: []const u8) Failure![]const Segment {
    var list: std.ArrayListUnmanaged(Segment) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |a| {
        const b = it.next() orelse return if (a.len == 0) list.items else error.Damaged;
        list.append(scratch.allocator(), .{ .offset = try Records.count(a), .len = try Records.count(b) }) catch core.oom();
    }
    return list.items;
}

/// Version 1.0 keeps the map in front of the data, as lines filled up to a block.
fn mapFromData(p: *Input) Failure![]const Segment {
    var list: std.ArrayListUnmanaged(Segment) = .empty;
    var want: ?u64 = null;
    var first: ?u64 = null;
    var v: u64 = 0;
    while (true) {
        if (p.left < block) return error.Damaged;
        const b = try p.fill(block);
        if (b.len < block) return error.Truncated;
        p.take(block);
        p.left -= block;
        for (b) |c| {
            if (c != '\n') {
                if (!std.ascii.isDigit(c)) return error.Damaged;
                v = std.math.mul(u64, v, 10) catch return error.Damaged;
                v = std.math.add(u64, v, c - '0') catch return error.Damaged;
                continue;
            }
            if (want == null) {
                want = v;
                if (v > max_record) return error.Damaged;
            } else if (first) |o| {
                list.append(scratch.allocator(), .{ .offset = o, .len = v }) catch core.oom();
                first = null;
            } else first = v;
            v = 0;
            if (list.items.len == want.?) return list.items;
        }
    }
}

/// Segments must be in order, inside the file, and add up to the data.
fn checkMap(m: *const Member) Failure!void {
    var at: u64 = 0;
    var sum: u64 = 0;
    for (m.map.?) |s| {
        if (s.offset < at) return error.Damaged;
        at = std.math.add(u64, s.offset, s.len) catch return error.Damaged;
        if (at > m.size) return error.Damaged;
        sum += s.len;
    }
    if (sum != m.stored) return error.Damaged;
}

// ── Writing ─────────────────────────────────────────────────────────────────

pub const Kind = enum { gnu, ustar, pax, v7 };

pub const Output = struct {
    fd: sys.fd_t,
    /// One record: what is written at a time, and what the archive's length is a
    /// multiple of.
    buf: []u8,
    end: usize = 0,
    /// Bytes put in so far.
    total: u64 = 0,
    failed: *const fn (sys.Error) noreturn,

    pub fn put(o: *Output, s0: []const u8) void {
        var s = s0;
        o.total += s.len;
        while (s.len > 0) {
            const n = @min(s.len, o.buf.len - o.end);
            @memcpy(o.buf[o.end..][0..n], s[0..n]);
            o.end += n;
            s = s[n..];
            if (o.end == o.buf.len) o.flush();
        }
    }

    pub fn zeros(o: *Output, n0: u64) void {
        const z: [4096]u8 = @splat(0);
        var n = n0;
        while (n > 0) {
            const k: usize = @intCast(@min(n, z.len));
            o.put(z[0..k]);
            n -= k;
        }
    }

    pub fn padding(o: *Output, size: u64) void {
        o.zeros((block - size % block) % block);
    }

    fn flush(o: *Output) void {
        sys.writeAll(o.fd, o.buf[0..o.end]) catch |e| o.failed(e);
        o.end = 0;
    }

    /// Two blocks of zeros, and zeros to the end of the record.
    pub fn finish(o: *Output) void {
        o.zeros(2 * block);
        if (o.end > 0) o.zeros(o.buf.len - o.end);
    }
};

fn octal(f: []u8, v: u64) bool {
    // One byte stays free for the NUL.
    const digits = f.len - 1;
    if (digits < 21 and v >> @intCast(digits * 3) != 0) return false;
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

fn binary(f: []u8, v: i128) void {
    var x: u128 = @bitCast(v);
    var i = f.len;
    while (i > 1) {
        i -= 1;
        f[i] = @truncate(x);
        x >>= 8;
    }
    f[0] = if (v < 0) 0xff else 0x80;
}

pub const Problem = error{ NameTooLong, LinkTooLong, NumberTooLarge };

fn seal(b: *Block) void {
    _ = octal(b[148..155], sums(b).u);
    b[155] = ' ';
}

/// Write the header of `m`, with whatever has to stand before it. Nothing is
/// written when the format cannot express it.
pub fn write(o: *Output, m: *const Member, kind: Kind) Problem!void {
    var b: Block = @splat(0);
    var extra: std.ArrayListUnmanaged(u8) = .empty;

    var prefix: usize = 0;
    var name = m.name;
    if (name.len > 100) {
        if (kind == .ustar or kind == .pax) prefix = split(name) orelse 0;
        if (prefix > 0) {
            @memcpy(b[345..][0..prefix], name[0..prefix]);
            name = name[prefix + 1 ..];
        } else switch (kind) {
            .gnu => {},
            .pax => record(&extra, "path", name),
            .ustar, .v7 => return error.NameTooLong,
        }
    }
    if (m.link.len > 100) switch (kind) {
        .gnu => {},
        .pax => record(&extra, "linkpath", m.link),
        .ustar, .v7 => return error.LinkTooLong,
    };
    copy(b[0..100], name);
    copy(b[157..257], m.link);

    _ = octal(b[100..108], m.mode & 0o7777);
    try field(b[108..116], m.uid, "uid", kind, &extra);
    try field(b[116..124], m.gid, "gid", kind, &extra);
    try field(b[124..136], m.stored, "size", kind, &extra);
    if (m.mtime.sec < 0 or !octal(b[136..148], @intCast(@max(m.mtime.sec, 0)))) switch (kind) {
        .gnu => binary(b[136..148], m.mtime.sec),
        .pax => _ = octal(b[136..148], 0),
        .ustar, .v7 => return error.NumberTooLarge,
    };
    if (kind == .pax) {
        const whole = m.mtime.sec >= 0 and m.mtime.nsec == 0 and m.mtime.sec < 1 << 33;
        if (!whole) moment(&extra, "mtime", m.mtime);
        if (m.atime) |t| moment(&extra, "atime", t);
        if (m.ctime) |t| moment(&extra, "ctime", t);
        if (m.uname.len > 32) record(&extra, "uname", m.uname);
        if (m.gname.len > 32) record(&extra, "gname", m.gname);
    }
    b[156] = if (kind == .v7 and m.kind == '0') 0 else m.kind;
    if (kind != .v7) {
        @memcpy(b[257..265], if (kind == .gnu) "ustar  \x00" else "ustar\x0000");
        copy(b[265..297], m.uname);
        copy(b[297..329], m.gname);
        if (m.kind == '3' or m.kind == '4') {
            if (!octal(b[329..337], m.major) or !octal(b[337..345], m.minor)) {
                if (kind != .gnu) return error.NumberTooLarge;
                binary(b[329..337], m.major);
                binary(b[337..345], m.minor);
            }
        }
    }

    var rest: []const Segment = &.{};
    if (m.map) |map| {
        const n = @min(map.len, 4);
        putMap(b[386..482], map[0..n]);
        rest = map[n..];
        if (rest.len > 0) b[482] = 1;
        if (!octal(b[483..495], m.size)) binary(b[483..495], m.size);
    }
    seal(&b);

    if (kind == .gnu) {
        if (m.link.len > 100) longName(o, 'K', m.link);
        if (m.name.len > 100) longName(o, 'L', m.name);
    }
    if (extra.items.len > 0) {
        var h: Member = .{ .kind = 'x', .mode = 0o644, .stored = extra.items.len, .mtime = .{ .sec = std.math.clamp(m.mtime.sec, 0, (1 << 33) - 1), .nsec = 0 } };
        h.name = headerName(m.name);
        try write(o, &h, .ustar);
        o.put(extra.items);
        o.padding(extra.items.len);
    }
    o.put(&b);
    while (rest.len > 0) {
        var x: Block = @splat(0);
        const n = @min(rest.len, 21);
        putMap(x[0..504], rest[0..n]);
        rest = rest[n..];
        if (rest.len > 0) x[504] = 1;
        o.put(&x);
    }
}

fn putMap(f: []u8, map: []const Segment) void {
    for (map, 0..) |s, i| {
        const e = f[i * 24 ..][0..24];
        if (!octal(e[0..12], s.offset)) binary(e[0..12], s.offset);
        if (!octal(e[12..24], s.len)) binary(e[12..24], s.len);
    }
}

fn copy(f: []u8, s: []const u8) void {
    const n = @min(f.len, s.len);
    @memcpy(f[0..n], s[0..n]);
}

fn field(f: []u8, v: u64, name: []const u8, kind: Kind, extra: *std.ArrayListUnmanaged(u8)) Problem!void {
    if (octal(f, v)) return;
    switch (kind) {
        .gnu => binary(f, v),
        .pax => {
            _ = octal(f, 0);
            var t: [24]u8 = undefined;
            record(extra, name, std.fmt.bufPrint(&t, "{d}", .{v}) catch unreachable);
        },
        .ustar, .v7 => return error.NumberTooLarge,
    }
}

/// Where to divide a name into ustar's prefix and name fields.
fn split(s: []const u8) ?usize {
    if (s.len > 256) return null;
    // As late as the prefix allows, not counting a slash at the end.
    var i = @min(s.len - 1, 156);
    while (i > 0) {
        i -= 1;
        if (s[i] == '/' and i <= 155 and i > 0) {
            const tail = s.len - i - 1;
            return if (tail > 0 and tail <= 100) i else null;
        }
    }
    return null;
}

fn headerName(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, "/");
    const k = std.mem.lastIndexOfScalar(u8, t, '/');
    const dir = if (k) |i| (if (i == 0) "/" else t[0..i]) else ".";
    const r = std.fmt.allocPrint(scratch.allocator(), "{s}/PaxHeaders/{s}", .{ dir, t[if (k) |i| i + 1 else 0..] }) catch core.oom();
    return r[0..@min(r.len, 100)];
}

/// "LENGTH KEY=VALUE\n", where the length counts itself.
fn record(b: *std.ArrayListUnmanaged(u8), key: []const u8, value: []const u8) void {
    const body = key.len + value.len + 3;
    var n = body + 1;
    while (std.fmt.count("{d}", .{n}) + body != n) n = body + std.fmt.count("{d}", .{n});
    b.print(scratch.allocator(), "{d} {s}={s}\n", .{ n, key, value }) catch core.oom();
}

fn moment(b: *std.ArrayListUnmanaged(u8), key: []const u8, t: sys.Time) void {
    var buf: [48]u8 = undefined;
    var sec: i128 = t.sec;
    var ns = t.nsec;
    const neg = sec < 0;
    if (neg) {
        // Written as a sign and a magnitude.
        sec = -sec;
        if (ns > 0) {
            sec -= 1;
            ns = 1_000_000_000 - ns;
        }
    }
    var s: []const u8 = std.fmt.bufPrint(&buf, "{s}{d}.{d:0>9}", .{ if (neg) "-" else "", @as(u128, @intCast(sec)), ns }) catch unreachable;
    s = std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
    if (ns == 0) s = std.fmt.bufPrint(&buf, "{s}{d}", .{ if (neg) "-" else "", @as(u128, @intCast(sec)) }) catch unreachable;
    record(b, key, s);
}

fn longName(o: *Output, kind: u8, s: []const u8) void {
    var b: Block = @splat(0);
    copy(b[0..100], "././@LongLink");
    _ = octal(b[100..108], 0o644);
    _ = octal(b[108..116], 0);
    _ = octal(b[116..124], 0);
    _ = octal(b[124..136], s.len + 1);
    _ = octal(b[136..148], 0);
    b[156] = kind;
    @memcpy(b[257..265], "ustar  \x00");
    copy(b[265..297], "root");
    copy(b[297..329], "root");
    seal(&b);
    o.put(&b);
    o.put(s);
    o.put("\x00");
    o.padding(s.len + 1);
}
