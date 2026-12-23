//! Reading gzip, xz, lzma and zstd data, and writing gzip.
//!
//! The algorithms are those of Zig's library, which leaves the checks in these
//! formats unverified. Here every check value, length and index record is compared,
//! and `decode` returns only when the whole input was sound. Memory is bounded by
//! the window that the data asks for, never by its uncompressed size.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
/// That of Zig 0.16 reads past the end of a stream that is cut short.
const Inflate = if (@import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 0 }) == .lt) @import("inflate16.zig") else flate.Decompress;
const lzma = std.compress.lzma;
const lzma2 = @import("lzma2.zig");
const Crc32 = @import("hash.zig").Crc32;
const Crc64 = @import("hash.zig").Crc64;
const zstd = @import("zstd.zig");

pub const Error = error{
    /// The input ends too early.
    Truncated,
    /// No such format.
    Unrecognized,
    /// The compressed data makes no sense.
    Corrupt,
    /// A check value or a length differs.
    BadCheck,
    BadLength,
    /// Sound as far as it can be told, but needs something not supported.
    Unsupported,
    /// The window is larger than allowed.
    TooMuchMemory,
    OutOfMemory,
    /// The reason is in `Source.err`.
    ReadFailed,
    /// The reason is in `Sink.err`.
    WriteFailed,
};

// ── Input and output ────────────────────────────────────────────────────────

/// Compressed input from a descriptor.
pub const Source = struct {
    fd: sys.fd_t,
    err: ?sys.Error = null,
    /// Bytes read from the descriptor.
    total: u64 = 0,
    reader: Reader,

    pub fn init(fd: sys.fd_t, buf: []u8) Source {
        return .{ .fd = fd, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buf, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const s: *Source = @alignCast(@fieldParentPtr("reader", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = sys.read(s.fd, dest) catch |e| {
            s.err = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        s.total += n;
        w.advance(n);
        return n;
    }

    /// Whether everything has been taken.
    pub fn atEnd(s: *Source) Error!bool {
        s.reader.fill(1) catch |e| return switch (e) {
            error.EndOfStream => true,
            error.ReadFailed => error.ReadFailed,
        };
        return false;
    }
};

/// Where decoded data goes: a descriptor, or nowhere for a test.
pub const Sink = struct {
    fd: ?sys.fd_t,
    err: ?sys.Error = null,
    total: u64 = 0,
    /// Bytes of gzip headers and trailers met or made, which ratios leave out.
    overhead: u64 = 0,

    pub fn write(s: *Sink, b: []const u8) error{WriteFailed}!void {
        s.total += b.len;
        const fd = s.fd orelse return;
        sys.writeAll(fd, b) catch |e| {
            s.err = e;
            return error.WriteFailed;
        };
    }
};

fn short(e: Reader.Error) Error {
    return switch (e) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => error.ReadFailed,
    };
}

/// Memory whose pages exist only once they are used, as a window may be declared
/// far larger than the data.
fn window(len: usize) Error![]u8 {
    const p = std.heap.page_allocator.rawAlloc(len, .fromByteUnits(16), @returnAddress()) orelse return error.OutOfMemory;
    return p[0..len];
}

fn release(b: []u8) void {
    std.heap.page_allocator.rawFree(b, .fromByteUnits(16), @returnAddress());
}

// ── Formats ─────────────────────────────────────────────────────────────────

pub const Format = enum { gzip, xz, lzma, zstd };

/// The format that the next bytes announce, or null. `lzma` has no signature: any
/// plausible header will do.
pub fn detect(s: *Source) Error!?Format {
    const r = &s.reader;
    r.fill(13) catch |e| if (e == error.ReadFailed) return error.ReadFailed;
    const b = r.buffered();
    if (std.mem.startsWith(u8, b, "\x1f\x8b")) return .gzip;
    if (std.mem.startsWith(u8, b, xz_magic)) return .xz;
    if (b.len >= 4) {
        const m = std.mem.readInt(u32, b[0..4], .little);
        if (m == zstd_magic or m & 0xfffffff0 == skippable_magic) return .zstd;
    }
    if (b.len >= 13 and properties(b[0]) != null) {
        const dict = std.mem.readInt(u32, b[1..5], .little);
        const size = std.mem.readInt(u64, b[5..13], .little);
        // What xz accepts: a dictionary of 2^n or 2^n + 2^(n-1), and a sane size.
        const low = if (dict == 0) 0 else dict & (~dict +% 1);
        const plain = dict == low or dict == low *% 3 or dict == std.math.maxInt(u32);
        if (dict != 0 and plain and (size == std.math.maxInt(u64) or size < 1 << 38)) return .lzma;
    }
    return null;
}

/// What a gzip header says of the original.
pub const Origin = struct {
    name: ?[]const u8 = null,
    mtime: u32 = 0,
};

/// What happened besides success.
pub const Outcome = struct {
    /// Bytes after the end that belong to no format.
    trailing_garbage: bool = false,
};

/// Decode all of `s`, which must start with data of the given format.
pub fn decode(f: Format, s: *Source, out: *Sink) Error!Outcome {
    switch (f) {
        .gzip => return gunzip(s, out),
        .xz => try unxz(s, out),
        .lzma => try unlzma(s, out),
        .zstd => try unzstd(s, out),
    }
    return .{};
}

// ── gzip, RFC 1952 ──────────────────────────────────────────────────────────

/// Read a member's header. Null if there is none, but only zeros or garbage.
pub fn gzipHeader(r: *Reader) Error!Origin {
    var crc: Crc32 = .init();
    const h = (r.takeArray(10) catch |e| return short(e)).*;
    if (!std.mem.eql(u8, h[0..2], "\x1f\x8b")) return error.Unrecognized;
    if (h[2] != 8 or h[3] & 0xe0 != 0) return error.Unsupported;
    crc.update(&h);
    const flags = h[3];
    var o: Origin = .{ .mtime = std.mem.readInt(u32, h[4..8], .little) };
    if (flags & 4 != 0) {
        const n = (r.takeArray(2) catch |e| return short(e)).*;
        crc.update(&n);
        var left: usize = std.mem.readInt(u16, &n, .little);
        while (left > 0) {
            r.fill(1) catch |e| return short(e);
            const b = r.buffered();
            const k = @min(left, b.len);
            crc.update(b[0..k]);
            r.toss(k);
            left -= k;
        }
    }
    if (flags & 8 != 0) o.name = try text(r, &crc);
    if (flags & 16 != 0) _ = try text(r, &crc);
    if (flags & 2 != 0) {
        const want = r.takeInt(u16, .little) catch |e| return short(e);
        if (@as(u16, @truncate(crc.final())) != want) return error.BadCheck;
    }
    return o;
}

/// A text up to a NUL. More than a path can hold is cut, not kept.
fn text(r: *Reader, crc: *Crc32) Error![]const u8 {
    var b: [4096]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const c = r.takeByte() catch |e| return short(e);
        crc.update(&.{c});
        if (c == 0) return core.dupe(b[0..n]);
        if (n < b.len) {
            b[n] = c;
            n += 1;
        }
    }
}

fn gunzip(s: *Source, out: *Sink) Error!Outcome {
    const r = &s.reader;
    const buf = try window(256 * 1024);
    defer release(buf);
    var first = true;
    while (true) {
        if (!first) {
            // Zeros pad an archive to whole blocks of a tape.
            var zeros = false;
            while (!try s.atEnd() and r.buffered()[0] == 0) {
                zeros = true;
                r.toss(1);
            }
            if (try s.atEnd()) return .{};
            r.fill(2) catch |e| if (e == error.ReadFailed) return error.ReadFailed;
            if (!std.mem.startsWith(u8, r.buffered(), "\x1f\x8b")) return .{ .trailing_garbage = true };
        }
        first = false;
        const o = try gzipHeader(r);
        out.overhead += 18 + if (o.name) |n| n.len + 1 else 0;
        const got = try inflate(r, out, buf);
        const crc = r.takeInt(u32, .little) catch |e| return short(e);
        const len = r.takeInt(u32, .little) catch |e| return short(e);
        if (crc != got.crc) return error.BadCheck;
        if (len != @as(u32, @truncate(got.len))) return error.BadLength;
    }
}

const Sum = struct { crc: u32, len: u64 };

/// Decode one deflate stream and leave `r` at the byte after it.
fn inflate(r: *Reader, out: *Sink, buf: []u8) Error!Sum {
    var d: Inflate = .init(r, .raw, buf);
    var crc: Crc32 = .init();
    var len: u64 = 0;
    while (true) {
        const b = d.reader.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => {
                // What was decoded before the damage may still be of use.
                try out.write(d.reader.buffered());
                return switch (d.err orelse return error.ReadFailed) {
                    error.EndOfStream => error.Truncated,
                    error.ReadFailed => error.ReadFailed,
                    else => error.Corrupt,
                };
            },
        };
        crc.update(b);
        len += b.len;
        try out.write(b);
        d.reader.toss(b.len);
    }
    if (d.state != .end) return error.Truncated;
    return .{ .crc = crc.final(), .len = len };
}

/// Compress all of `s` as one gzip member.
pub fn gzip(s: *Source, out: *Sink, level: u4, o: Origin) Error!void {
    var head: [10]u8 = .{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3 };
    if (o.name != null) head[3] = 8;
    std.mem.writeInt(u32, head[4..8], o.mtime, .little);
    head[8] = if (level == 9) 2 else if (level == 1) 4 else 0;
    try out.write(&head);
    out.overhead = 18 + if (o.name) |n| n.len + 1 else 0;
    if (o.name) |n| {
        try out.write(n);
        try out.write("\x00");
    }
    const L = flate.Compress.Options;
    const levels = [_]L{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };

    const S = struct {
        out: *Sink,
        w: Writer,
        fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
            const x: *@This() = @alignCast(@fieldParentPtr("w", w));
            try x.out.write(w.buffered());
            w.end = 0;
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |d| {
                try x.out.write(d);
                n += d.len;
            }
            for (0..splat) |_| try x.out.write(data[data.len - 1]);
            return n + data[data.len - 1].len * splat;
        }
    };
    const mem = try window(64 * 1024 + 256 * 1024 + @sizeOf(flate.Compress) + 64);
    defer release(mem);
    var sink: S = .{ .out = out, .w = .{ .vtable = &.{ .drain = S.drain }, .buffer = mem[0 .. 64 * 1024] } };
    const at = std.mem.alignForward(usize, @intFromPtr(mem.ptr) + (64 + 256) * 1024, @alignOf(flate.Compress));
    const c: *flate.Compress = @ptrFromInt(at);
    c.* = flate.Compress.init(&sink.w, mem[64 * 1024 ..][0 .. 256 * 1024], .raw, levels[level - 1]) catch return error.WriteFailed;

    var crc: Crc32 = .init();
    var len: u64 = 0;
    while (!try s.atEnd()) {
        const b = s.reader.buffered();
        crc.update(b);
        len += b.len;
        c.writer.writeAll(b) catch return error.WriteFailed;
        s.reader.toss(b.len);
    }
    c.finish() catch return error.WriteFailed;
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], crc.final(), .little);
    std.mem.writeInt(u32, tail[4..8], @truncate(len), .little);
    sink.w.writeAll(&tail) catch return error.WriteFailed;
    sink.w.flush() catch return error.WriteFailed;
}

// ── xz, "The .xz File Format" 1.2 ───────────────────────────────────────────

const xz_magic = "\xfd7zXZ\x00";

/// The check of a block's data.
const Check = union(enum) {
    none,
    crc32: Crc32,
    crc64: Crc64,
    sha256: std.crypto.hash.sha2.Sha256,

    fn init(id: u4) ?Check {
        return switch (id) {
            0 => .none,
            1 => .{ .crc32 = .init() },
            4 => .{ .crc64 = .init() },
            10 => .{ .sha256 = .init(.{}) },
            else => null,
        };
    }

    fn size(c: Check) usize {
        return switch (c) {
            .none => 0,
            .crc32 => 4,
            .crc64 => 8,
            .sha256 => 32,
        };
    }

    fn update(c: *Check, b: []const u8) void {
        switch (c.*) {
            .none => {},
            inline else => |*x| x.update(b),
        }
    }

    fn matches(c: *Check, want: []const u8) bool {
        var b: [32]u8 = undefined;
        switch (c.*) {
            .none => {},
            .crc32 => |*x| std.mem.writeInt(u32, b[0..4], x.final(), .little),
            .crc64 => |*x| std.mem.writeInt(u64, b[0..8], x.final(), .little),
            .sha256 => |*x| x.final(&b),
        }
        return std.mem.eql(u8, b[0..c.size()], want);
    }
};

/// The dictionary: a ring that passes on what it holds whenever it wraps, and has
/// the methods that `std.compress.lzma.Decode.process` calls.
const Ring = struct {
    buf: []u8,
    pos: usize = 0,
    sent: usize = 0,
    /// Bytes since the dictionary was last cleared.
    len: usize = 0,
    /// Bytes put in altogether.
    total: u64 = 0,
    out: *Sink,
    check: *Check,

    pub fn flush(d: *Ring) error{WriteFailed}!void {
        const b = d.buf[d.sent..d.pos];
        d.check.update(b);
        try d.out.write(b);
        if (d.pos == d.buf.len) d.pos = 0;
        d.sent = d.pos;
    }

    fn put(d: *Ring, b: u8) error{WriteFailed}!void {
        d.buf[d.pos] = b;
        d.pos += 1;
        d.len += 1;
        d.total += 1;
        if (d.pos == d.buf.len) try d.flush();
    }

    fn back(d: *const Ring, dist: usize) error{CorruptInput}!usize {
        if (dist == 0 or dist > d.len or dist > d.buf.len) return error.CorruptInput;
        return if (d.pos >= dist) d.pos - dist else d.pos + d.buf.len - dist;
    }

    pub fn lastOr(d: *const Ring, other: u8) u8 {
        return d.buf[d.back(1) catch return other];
    }

    pub fn lastN(d: *const Ring, dist: usize) error{CorruptInput}!u8 {
        return d.buf[try d.back(dist)];
    }

    pub fn appendLiteral(d: *Ring, _: std.mem.Allocator, b: u8, _: *Writer) error{WriteFailed}!void {
        try d.put(b);
    }

    pub fn appendLz(d: *Ring, _: std.mem.Allocator, n: usize, dist: usize, _: *Writer) error{ WriteFailed, CorruptInput }!void {
        var from = try d.back(dist);
        if (dist >= n and from + n <= d.buf.len and d.pos + n < d.buf.len) {
            // Near the wrap the source lies ahead of the destination and may overlap it.
            std.mem.copyForwards(u8, d.buf[d.pos..][0..n], d.buf[from..][0..n]);
            d.pos += n;
            d.len += n;
            d.total += n;
            return;
        }
        for (0..n) |_| {
            try d.put(d.buf[from]);
            from += 1;
            if (from == d.buf.len) from = 0;
        }
    }
};

fn lzmaError(e: anyerror) Error {
    return switch (e) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => error.ReadFailed,
        error.WriteFailed => error.WriteFailed,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Corrupt,
    };
}

/// Too large for the stack.
var lzma_state: lzma2.Decoder = .{};
var chunk_buf: [lzma2.packed_max + lzma2.slack]u8 = undefined;

/// LZMA2 data up to its end mark. Returns how many bytes it took.
fn unlzma2(r: *Reader, d: *Ring) Error!u64 {
    var used: u64 = 0;
    // A stream has to start by clearing the dictionary and setting the properties.
    var need_dict = true;
    var need_props = true;
    while (true) {
        const control = r.takeByte() catch |e| return short(e);
        used += 1;
        if (control == 0) return used;
        if (control == 1 or control >= 0xe0) {
            d.len = 0;
            need_dict = false;
        } else if (need_dict) return error.Corrupt;
        if (control < 0x80) {
            if (control > 2) return error.Corrupt;
            var left: usize = @as(usize, r.takeInt(u16, .big) catch |e| return short(e)) + 1;
            used += 2 + left;
            while (left > 0) {
                r.fill(1) catch |e| return short(e);
                const n = @min(left, r.bufferedLen(), d.buf.len - d.pos);
                @memcpy(d.buf[d.pos..][0..n], r.buffered()[0..n]);
                r.toss(n);
                d.pos += n;
                d.len += n;
                d.total += n;
                left -= n;
                if (d.pos == d.buf.len) try d.flush();
            }
            continue;
        }
        const h = (r.takeArray(4) catch |e| return short(e)).*;
        const plain = (@as(usize, control & 0x1f) << 16) + std.mem.readInt(u16, h[0..2], .big) + 1;
        const size = @as(usize, std.mem.readInt(u16, h[2..4], .big)) + 1;
        used += 4 + size;
        if (control >= 0xc0) {
            const p = r.takeByte() catch |e| return short(e);
            used += 1;
            if (!lzma_state.setProperties(p)) return error.Corrupt;
            need_props = false;
        } else if (need_props) return error.Corrupt;
        if (control >= 0xa0) lzma_state.reset();
        const got = r.readSliceShort(chunk_buf[0..size]) catch return error.ReadFailed;
        @memset(chunk_buf[got..][0..lzma2.slack], 0);
        lzma_state.chunk(&chunk_buf, got, d, plain) catch |e| {
            // Of a file cut short, the part that is there has been decoded.
            return if (got < size and e == error.Corrupt) error.Truncated else e;
        };
        if (got < size) return error.Truncated;
    }
}

/// The LZMA parameters in a byte. Like xz, refuses more than 4 literal bits.
fn properties(b: u8) ?lzma.Decode.Properties {
    if (b >= 225 or b % 9 + b / 9 % 5 > 4) return null;
    return .{ .lc = @intCast(b % 9), .lp = @intCast(b / 9 % 5), .pb = @intCast(b / 45) };
}

/// Takes numbers of 7 bits a byte, as xz stores them.
const Fields = struct {
    b: []const u8,

    fn number(f: *Fields) Error!u64 {
        var v: u64 = 0;
        for (0..9) |i| {
            if (i == f.b.len) return error.Corrupt;
            const x = f.b[i];
            v |= @as(u64, x & 0x7f) << @intCast(7 * i);
            if (x & 0x80 == 0) {
                // A last byte of zero would be another way to write a number.
                if (x == 0 and i > 0) return error.Corrupt;
                f.b = f.b[i + 1 ..];
                return v;
            }
        }
        return error.Corrupt;
    }
};

fn unxz(s: *Source, out: *Sink) Error!void {
    const r = &s.reader;
    while (true) {
        try xzStream(r, out);
        // Zeros in fours may stand between and after streams.
        while (true) {
            if (try s.atEnd()) return;
            if (r.buffered()[0] != 0) break;
            const z = r.takeArray(4) catch |e| return if (e == error.EndOfStream) error.Corrupt else error.ReadFailed;
            if (!std.mem.allEqual(u8, z, 0)) return error.Corrupt;
        }
    }
}

fn xzStream(r: *Reader, out: *Sink) Error!void {
    const h = (r.takeArray(12) catch |e| return short(e)).*;
    if (!std.mem.eql(u8, h[0..6], xz_magic)) return error.Unrecognized;
    if (Crc32.hash(h[6..8]) != std.mem.readInt(u32, h[8..12], .little)) return error.Corrupt;
    if (h[6] != 0 or h[7] > 15) return error.Unsupported;
    const check_id: u4 = @intCast(h[7]);
    if (Check.init(check_id) == null) return error.Unsupported;

    // Each block's sizes, to compare with the index. A running hash of them keeps
    // memory constant however many there are.
    var seen = Records{};
    while (true) {
        const first = r.takeByte() catch |e| return short(e);
        if (first == 0) break;
        try xzBlock(r, out, first, check_id, &seen);
    }

    // The index repeats the sizes.
    var crc: Crc32 = .init();
    crc.update("\x00");
    var size: u64 = 1;
    const count = try indexNumber(r, &crc, &size);
    if (count != seen.count) return error.Corrupt;
    var listed = Records{};
    for (0..count) |_| {
        const unpadded = try indexNumber(r, &crc, &size);
        const plain = try indexNumber(r, &crc, &size);
        listed.add(unpadded, plain);
    }
    if (!listed.eql(&seen)) return error.Corrupt;
    while (size % 4 != 0) : (size += 1) {
        const z = r.takeByte() catch |e| return short(e);
        if (z != 0) return error.Corrupt;
        crc.update(&.{z});
    }
    if (crc.final() != r.takeInt(u32, .little) catch |e| return short(e)) return error.Corrupt;
    size += 4;

    const f = (r.takeArray(12) catch |e| return short(e)).*;
    if (!std.mem.eql(u8, f[10..12], "YZ")) return error.Corrupt;
    if (Crc32.hash(f[4..10]) != std.mem.readInt(u32, f[0..4], .little)) return error.Corrupt;
    if ((@as(u64, std.mem.readInt(u32, f[4..8], .little)) + 1) * 4 != size) return error.Corrupt;
    if (!std.mem.eql(u8, f[8..10], h[6..8])) return error.Corrupt;
}

const Records = struct {
    count: u64 = 0,
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),

    fn add(x: *Records, unpadded: u64, plain: u64) void {
        x.count += 1;
        x.hash.update(std.mem.asBytes(&[2]u64{ unpadded, plain }));
    }

    fn eql(a: *Records, b: *Records) bool {
        return std.mem.eql(u8, &a.hash.finalResult(), &b.hash.finalResult());
    }
};

fn indexNumber(r: *Reader, crc: *Crc32, size: *u64) Error!u64 {
    var b: [9]u8 = undefined;
    for (&b, 1..) |*x, n| {
        x.* = r.takeByte() catch |e| return short(e);
        crc.update(x[0..1]);
        size.* += 1;
        if (x.* & 0x80 == 0) {
            var f: Fields = .{ .b = b[0..n] };
            return f.number();
        }
    }
    return error.Corrupt;
}

fn xzBlock(r: *Reader, out: *Sink, first: u8, check_id: u4, seen: *Records) Error!void {
    var hb: [1024]u8 = undefined;
    const size = (@as(usize, first) + 1) * 4;
    hb[0] = first;
    r.readSliceAll(hb[1..size]) catch |e| return short(e);
    if (Crc32.hash(hb[0 .. size - 4]) != std.mem.readInt(u32, hb[size - 4 ..][0..4], .little)) return error.Corrupt;
    const flags = hb[1];
    if (flags & 0x3c != 0) return error.Unsupported;
    var f: Fields = .{ .b = hb[2 .. size - 4] };
    const want_packed = if (flags & 0x40 != 0) try f.number() else null;
    const want_plain = if (flags & 0x80 != 0) try f.number() else null;
    // Filters other than LZMA2 (for machine code, or differences) are not supported.
    if (flags & 3 != 0 or try f.number() != 0x21) return error.Unsupported;
    if (try f.number() != 1 or f.b.len == 0) return error.Corrupt;
    const bits = f.b[0];
    if (bits > 40) return error.Unsupported;
    if (!std.mem.allEqual(u8, f.b[1..], 0)) return error.Unsupported;
    const dict: u64 = if (bits == 40) std.math.maxInt(u32) else @as(u64, 2 | (bits & 1)) << @intCast(bits / 2 + 11);

    var check = Check.init(check_id).?;
    const buf = try window(@intCast(dict));
    defer release(buf);
    var ring: Ring = .{ .buf = buf, .out = out, .check = &check };
    const used = unlzma2(r, &ring) catch |e| {
        // What was decoded before the damage may still be of use to someone.
        if (e != error.WriteFailed) ring.flush() catch {};
        return e;
    };
    try ring.flush();
    if (want_packed) |n| if (n != used) return error.Corrupt;
    if (want_plain) |n| if (n != ring.total) return error.Corrupt;
    var pad = used;
    while (pad % 4 != 0) : (pad += 1) {
        if (0 != r.takeByte() catch |e| return short(e)) return error.Corrupt;
    }
    var want: [32]u8 = undefined;
    r.readSliceAll(want[0..check.size()]) catch |e| return short(e);
    if (!check.matches(want[0..check.size()])) return error.BadCheck;
    seen.add(size + used + check.size(), ring.total);
}

/// The older format without any check: only its structure can be verified.
fn unlzma(s: *Source, out: *Sink) Error!void {
    const r = &s.reader;
    const h = (r.takeArray(13) catch |e| return short(e)).*;
    const props = properties(h[0]) orelse return error.Unrecognized;
    const dict = @max(4096, std.mem.readInt(u32, h[1..5], .little));
    const declared = std.mem.readInt(u64, h[5..13], .little);
    const size: ?u64 = if (declared == std.math.maxInt(u64)) null else declared;

    const gpa = std.heap.page_allocator;
    var aux: Writer.Allocating = .init(gpa);
    defer aux.deinit();
    var dec = lzma.Decode.init(gpa, props) catch return error.OutOfMemory;
    defer dec.deinit(gpa);
    const buf = try window(dict);
    defer release(buf);
    var check: Check = .none;
    var ring: Ring = .{ .buf = buf, .out = out, .check = &check };
    var n: u64 = 0;
    var rc = lzma.RangeDecoder.initCounting(r, &n) catch |e| return lzmaError(e);
    while (true) {
        // With a known size the end marker may be left out.
        if (size) |x| if (ring.total >= x and (ring.total > x or rc.isFinished())) break;
        const status = dec.process(r, &aux, &ring, &rc, &n) catch |e| {
            if (e != error.WriteFailed) ring.flush() catch {};
            return lzmaError(e);
        };
        if (status == .finished) break;
    }
    try ring.flush();
    if (size) |x| if (ring.total != x) return error.Corrupt;
    if (!try s.atEnd()) return error.Corrupt;
}

// ── Zstandard, RFC 8878 ─────────────────────────────────────────────────────

const zstd_magic = 0xfd2fb528;
const skippable_magic = 0x184d2a50;
/// The largest window that zstd itself accepts without being told to.
const zstd_window_max = 1 << 27;

fn unzstd(s: *Source, out: *Sink) Error!void {
    const r = &s.reader;
    var buf: []u8 = &.{};
    defer if (buf.len > 0) release(buf);
    while (!try s.atEnd()) {
        r.fill(4) catch |e| return short(e);
        const magic = std.mem.readInt(u32, r.buffered()[0..4], .little);
        if (magic & 0xfffffff0 == skippable_magic) {
            r.toss(4);
            const n = r.takeInt(u32, .little) catch |e| return short(e);
            r.discardAll(n) catch |e| return short(e);
            continue;
        }
        if (magic != zstd_magic) return error.Unrecognized;
        try zstdFrame(r, out, &buf);
    }
}

fn zstdFrame(r: *Reader, out: *Sink, buf: *[]u8) Error!void {
    // The header is at most 14 bytes after the magic number.
    r.fill(18) catch |e| if (e == error.ReadFailed) return error.ReadFailed;
    const b = r.buffered();
    if (b.len < 6) return error.Truncated;
    const descriptor = b[4];
    const has_check = descriptor & 4 != 0;
    const single = descriptor & 0x20 != 0;
    if (descriptor & 8 != 0) return error.Unsupported;
    if (descriptor & 3 != 0) return error.Unsupported; // needs a dictionary
    const size_len: usize = switch (descriptor >> 6) {
        0 => if (single) 1 else 0,
        1 => 2,
        2 => 4,
        else => 8,
    };
    const at: usize = if (single) 5 else 6;
    if (b.len < at + size_len) return error.Truncated;
    var size: u64 = 0;
    for (b[at..][0..size_len], 0..) |x, i| size |= @as(u64, x) << @intCast(8 * i);
    if (size_len == 2) size += 256;
    const win: u64 = if (single) size else w: {
        const e: u6 = @intCast(b[5] >> 3);
        const base = @as(u64, 1) << (10 + e);
        break :w base + base / 8 * (b[5] & 7);
    };
    if (win > zstd_window_max) return error.TooMuchMemory;

    r.toss(at + size_len);

    // Room for a block beyond the window; more of it saves moving the window.
    const w: usize = @intCast(win);
    const limit = @min(zstd.block_max, @max(w, 1));
    const need = w + @max(w, 8 * zstd.block_max) + zstd.block_max + zstd.slack;
    if (buf.len < need) {
        if (buf.len > 0) release(buf.*);
        buf.* = &.{};
        buf.* = try window(need);
    }
    const o = buf.*;
    blocks.reset();
    var hash: std.hash.XxHash64 = .init(0);
    var total: u64 = 0;
    var end: usize = 0;
    while (true) {
        const h = (r.takeArray(3) catch |e| return short(e)).*;
        const v = std.mem.readInt(u24, &h, .little);
        const kind = v >> 1 & 3;
        const len: usize = v >> 3;
        if (kind == 3 or len > limit) return error.Corrupt;
        if (o.len - end < limit + zstd.slack) {
            const keep = @min(end, w);
            std.mem.copyForwards(u8, o[0..keep], o[end - keep ..][0..keep]);
            end = keep;
        }
        const n: usize = switch (kind) {
            0 => raw: {
                r.readSliceAll(o[end..][0..len]) catch |e| return short(e);
                break :raw len;
            },
            1 => one: {
                @memset(o[end..][0..len], r.takeByte() catch |e| return short(e));
                break :one len;
            },
            else => packed_block: {
                r.readSliceAll(block_buf[0..len]) catch |e| return short(e);
                break :packed_block blocks.decode(block_buf[0..len], o, end, @min(end, w), limit) catch return error.Corrupt;
            },
        };
        const got = o[end..][0..n];
        hash.update(got);
        total += n;
        try out.write(got);
        end += n;
        if (v & 1 != 0) break;
    }
    if (size_len > 0 and total != size) return error.BadLength;
    if (has_check) {
        const want = r.takeInt(u32, .little) catch |e| return short(e);
        if (@as(u32, @truncate(hash.final())) != want) return error.BadCheck;
    }
}

/// Too large for the stack.
var blocks: zstd.Blocks = .{};
var block_buf: [zstd.block_max + zstd.slack]u8 = undefined;

// ── Tests ───────────────────────────────────────────────────────────────────

/// Files made by Apple gzip 487, XZ Utils 5.8.4 and zstd 1.5.7 from "hello hello hello\n".
const samples = [_]struct { Format, []const u8 }{
    .{ .gzip, "1f8b080890de2b6b00036600cb48cdc9c957c840905c003b7c8adf12000000" },
    .{ .xz, "fd377a585a000004e6d6b44604c014122101160000000000000000000a95197fe00011000c5d00341949ee8de94f7e2121b000001f01d9c887c143c80001301290f2790c1fb6f37d010000000004595a" },
    .{ .lzma, "5d00008000ffffffffffffffff00341949ee8de94f7e21b620b7ffffba340000" },
    .{ .zstd, "28b52ffd24126d00003868656c6c6f200a0100314a11a3aa74ce" },
};

fn tryDecode(f: Format, data: []const u8, out: []u8) !usize {
    const p = try sys.pipe();
    defer sys.close(p[0]);
    const q = try sys.pipe();
    defer sys.close(q[0]);
    {
        defer sys.close(p[1]);
        try sys.writeAll(p[1], data);
    }
    {
        defer sys.close(q[1]);
        var b: [4096]u8 = undefined;
        var s: Source = .init(p[0], &b);
        var k: Sink = .{ .fd = q[1] };
        if ((try decode(f, &s, &k)).trailing_garbage) return error.Trailing;
    }
    return sys.readFull(q[0], out);
}

test "a copy from just ahead of the ring's write position" {
    var sink: Sink = .{ .fd = null };
    var check: Check = .none;
    var buf: [16]u8 = undefined;
    var d: Ring = .{ .buf = &buf, .out = &sink, .check = &check };
    for ("0123456789abcdefXY") |c| try d.put(c);
    // The oldest 14 bytes start at "2", which is where the next byte goes.
    try d.appendLz(std.testing.allocator, 8, 15, undefined);
    try std.testing.expectEqualStrings("XY3456789a", buf[0..10]);
}

test "longer files, with matches near and far, decode; damaged ones never wrongly" {
    // The numbers from 1 on, one a line, cut at 30000 bytes: testdata/numbers.* are
    // from zstd 1.5.7 -9, XZ Utils 5.8.4 -9 and Apple gzip 487 -9.
    var plain: [30000]u8 = undefined;
    var w: Writer = .fixed(&plain);
    var i: u32 = 1;
    while (w.end < plain.len) : (i += 1) w.print("{d}\n", .{i}) catch {};
    const files = [_]struct { Format, []const u8 }{
        .{ .gzip, @embedFile("testdata/numbers.gz") },
        .{ .xz, @embedFile("testdata/numbers.xz") },
        .{ .zstd, @embedFile("testdata/numbers.zst") },
    };
    var prng: std.Random.DefaultPrng = .init(30000);
    var out: [30001]u8 = undefined;
    for (files) |f| {
        var b: [16384]u8 = undefined;
        const d = b[0..f[1].len];
        @memcpy(d, f[1]);
        try std.testing.expectEqualSlices(u8, &plain, out[0..try tryDecode(f[0], d, &out)]);
        for (0..400) |_| {
            const at = prng.random().uintLessThan(usize, d.len);
            const bit = @as(u8, 1) << prng.random().int(u3);
            d[at] ^= bit;
            defer d[at] ^= bit;
            const n = tryDecode(f[0], d, &out) catch continue;
            try std.testing.expectEqualSlices(u8, &plain, out[0..n]);
        }
    }
}

test "real files decode, and no damaged or shortened one passes" {
    const plain = "hello hello hello\n";
    for (samples) |x| {
        var data: [256]u8 = undefined;
        const d = try std.fmt.hexToBytes(&data, x[1]);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(plain, out[0..try tryDecode(x[0], d, &out)]);
        for (0..d.len) |n| {
            const r = tryDecode(x[0], d[0..n], &out);
            // The last bytes of an lzma file may add nothing.
            if (x[0] == .lzma) continue;
            // An empty zstd file holds no frames, which is not an error to it.
            if (x[0] == .zstd and n == 0) continue;
            try std.testing.expect(std.meta.isError(r));
        }
        if (x[0] == .lzma) continue;
        for (0..d.len * 8) |bit| {
            d[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            defer d[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            const n = tryDecode(x[0], d, &out) catch continue;
            // Fields that say nothing of the data may differ: time, flags, name.
            try std.testing.expectEqualStrings(plain, out[0..n]);
        }
    }
}

test "a stream cut at every byte ends as one that is cut" {
    core.arena = std.heap.page_allocator;
    var plain: [6000]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1951);
    // Text, numbers and noise, so that all kinds of codes occur near the end.
    for (&plain, 0..) |*b, i| b.* = if (i % 1500 < 900) "the quick brown fox "[i % 20] else if (i % 3 == 0) prng.random().int(u8) else @intCast('0' + i % 10);
    const p = try sys.pipe();
    defer sys.close(p[0]);
    var in: [64]u8 = undefined;
    var none = Source.init(p[0], &in);
    none.reader = .fixed(&plain);
    var small: [8192]u8 = undefined;
    const file = try sys.pipe();
    defer sys.close(file[0]);
    var sink: Sink = .{ .fd = file[1] };
    for ([_]u4{ 1, 6, 9 }) |level| {
        none.reader = .fixed(&plain);
        sink = .{ .fd = file[1] };
        try gzip(&none, &sink, level, .{});
        const whole = small[0..try sys.read(file[0], &small)];
        for (0..whole.len + 1) |n| {
            var src = Source.init(p[0], &in);
            src.reader = .fixed(whole[0..n]);
            var nowhere: Sink = .{ .fd = null };
            if (decode(.gzip, &src, &nowhere)) |_| {
                try std.testing.expectEqual(whole.len, n);
                try std.testing.expectEqual(plain.len, nowhere.total);
            } else |e| try std.testing.expectEqual(error.Truncated, e);
        }
    }
}
