//! Differential fuzzing against C zlib: streams written bit by bit from a grammar of deflate
//! (right, incomplete and oversubscribed codes, symbols that do not exist, distances before the
//! start), streams that zlib made, and damage to both, in every container. The two decoders have
//! to agree on whether a stream is whole, on every byte, and on where it ends. Input arrives in
//! pieces through small buffers.
//!
//! usage: fuzz SECONDS SEED        one thread for each CPU
//!        fuzz --case SEED NUMBER  one case again
//!
//! Always ReleaseSafe: `zig build fuzz`, with zlib's library installed.

const std = @import("std");
const zi = @import("zig_inflate");
const Allocator = std.mem.Allocator;

const z = struct {
    const Stream = extern struct {
        next_in: ?[*]const u8 = null,
        avail_in: c_uint = 0,
        total_in: c_ulong = 0,
        next_out: ?[*]u8 = null,
        avail_out: c_uint = 0,
        total_out: c_ulong = 0,
        msg: ?[*:0]const u8 = null,
        state: ?*anyopaque = null,
        zalloc: ?*anyopaque = null,
        zfree: ?*anyopaque = null,
        opaque_: ?*anyopaque = null,
        data_type: c_int = 0,
        adler: c_ulong = 0,
        reserved: c_ulong = 0,
    };
    extern "c" fn zlibVersion() [*:0]const u8;
    extern "c" fn inflateInit2_(*Stream, c_int, [*:0]const u8, c_int) c_int;
    extern "c" fn inflate(*Stream, c_int) c_int;
    extern "c" fn inflateReset(*Stream) c_int;
    extern "c" fn inflateEnd(*Stream) c_int;
    extern "c" fn deflateInit2_(*Stream, c_int, c_int, c_int, c_int, c_int, [*:0]const u8, c_int) c_int;
    extern "c" fn deflate(*Stream, c_int) c_int;
    extern "c" fn deflateEnd(*Stream) c_int;
};

const max_out = 1 << 18;

const Verdict = enum { whole, cut, bad, long };
const Result = struct { verdict: Verdict, out: []const u8, used: usize = 0 };

fn bits(container: zi.Container) c_int {
    return switch (container) {
        .raw => -15,
        .zlib => 15,
        .gzip => 31,
    };
}

/// What zlib says, joining gzip members as gzip does.
fn judge(d: []const u8, container: zi.Container, out: []u8) Result {
    var s: z.Stream = .{ .next_in = d.ptr, .avail_in = @intCast(d.len), .next_out = out.ptr, .avail_out = @intCast(out.len) };
    if (z.inflateInit2_(&s, bits(container), z.zlibVersion(), @sizeOf(z.Stream)) != 0) @panic("inflateInit2");
    defer _ = z.inflateEnd(&s);
    while (true) {
        const r = z.inflate(&s, 0);
        const n = out.len - s.avail_out;
        switch (r) {
            1 => {
                const used = d.len - s.avail_in;
                if (container == .gzip and s.avail_in > 0 and s.next_in.?[0] == 0x1f) {
                    _ = z.inflateReset(&s);
                    continue;
                }
                return .{ .verdict = .whole, .out = out[0..n], .used = used };
            },
            0, -5 => {
                if (s.avail_out == 0) return .{ .verdict = .long, .out = out[0..n] };
                if (s.avail_in == 0) return .{ .verdict = .cut, .out = out[0..n] };
                if (r == -5) return .{ .verdict = .bad, .out = out[0..n] };
            },
            else => return .{ .verdict = .bad, .out = out[0..n] },
        }
    }
}

/// Input in pieces of random size.
const Pieces = struct {
    d: []const u8,
    r: std.Random,
    reader: std.Io.Reader,

    fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const p: *Pieces = @alignCast(@fieldParentPtr("reader", io_r));
        if (p.d.len == 0) return error.EndOfStream;
        const n = try w.write(limit.sliceConst(p.d[0..@min(p.d.len, p.r.intRangeAtMost(usize, 1, 40))]));
        p.d = p.d[n..];
        return n;
    }
};

fn ours(r: std.Random, d: []const u8, container: zi.Container, out: []u8, window: []u8) Result {
    var buffer: [300]u8 = undefined;
    var pieces: Pieces = .{ .d = d, .r = r, .reader = undefined };
    pieces.reader = .{ .vtable = &.{ .stream = Pieces.stream }, .buffer = buffer[0..r.intRangeAtMost(usize, 10, buffer.len)], .seek = 0, .end = 0 };
    var i: zi.Inflate = .init(&pieces.reader, container, .leave, window);
    const all = r.boolean();
    var n: usize = 0;
    while (n < out.len) {
        const want = if (all) out.len - n else @min(out.len - n, r.intRangeAtMost(usize, 1, 700));
        const got = i.reader.readSliceShort(out[n..][0..want]) catch {
            return .{ .verdict = switch (i.err.?) {
                error.Truncated => .cut,
                error.ReadFailed, error.TrailingData => @panic("wrong error"),
                else => .bad,
            }, .out = out[0..n] };
        };
        n += got;
        if (got < want) return .{ .verdict = .whole, .out = out[0..n], .used = d.len - pieces.d.len - pieces.reader.bufferedLen() };
    }
    return .{ .verdict = .long, .out = out[0..n] };
}

// ---- streams -----------------------------------------------------------------------------------

const BitWriter = struct {
    out: *std.ArrayList(u8),
    gpa: Allocator,
    held: u64 = 0,
    have: u6 = 0,

    fn put(b: *BitWriter, v: u32, n: u6) !void {
        b.held |= @as(u64, v & @as(u32, @truncate((@as(u64, 1) << n) - 1))) << b.have;
        b.have += n;
        while (b.have >= 8) {
            try b.out.append(b.gpa, @truncate(b.held));
            b.held >>= 8;
            b.have -= 8;
        }
    }
    fn code(b: *BitWriter, v: u32, n: u6) !void {
        if (n > 0) try b.put(@bitReverse(v) >> @intCast(32 - @as(u32, n)), n);
    }
    fn byteAlign(b: *BitWriter, fill: u32) !void {
        if (b.have > 0) try b.put(fill, @intCast(8 - @as(u32, b.have)));
    }
};

const Codes = struct {
    lens: [320]u8 = @splat(0),
    codes: [320]u32 = @splat(0),

    fn assign(c: *Codes, n: usize) void {
        var next: u32 = 0;
        for (1..16) |l| {
            next <<= 1;
            for (c.lens[0..n], c.codes[0..n]) |x, *o| if (x == l) {
                o.* = next;
                next += 1;
            };
        }
    }

    /// Lengths of at most `top` bits for `used` of `n` symbols that fill the code exactly.
    fn complete(c: *Codes, r: std.Random, n: usize, used: usize, top: u8) void {
        c.lens = @splat(0);
        var lens: [320]u8 = undefined;
        lens[0] = 0;
        var count: usize = 1;
        while (count < used) {
            // Split one leaf that is not at the bottom.
            var k = r.uintLessThan(usize, count);
            for (0..count) |_| {
                if (lens[k] < top) break;
                k = (k + 1) % count;
            } else break;
            lens[k] += 1;
            lens[count] = lens[k];
            count += 1;
        }
        if (count == 1) lens[0] = 1;
        for (lens[0..count]) |l| {
            var at = r.uintLessThan(usize, n);
            while (c.lens[at] != 0) at = (at + 1) % n;
            c.lens[at] = l;
        }
    }
};

const length_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const length_extra = [29]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const distance_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };

fn symbols(b: *BitWriter, r: std.Random, lit: *const Codes, dist: *const Codes, made: *usize, wild: bool) !void {
    const count = r.uintLessThan(usize, if (r.uintLessThan(u8, 8) == 0) 3000 else 100);
    for (0..count) |_| {
        // The end code comes last, unless a wild stream has it earlier.
        var s = r.uintLessThan(usize, 288);
        for (0..288) |_| {
            if (lit.lens[s] != 0 and s != 256 and (wild or s < 286)) break;
            s = (s + 1) % 288;
        } else break;
        if (s > 256) {
            const k = s - 257;
            var d = r.uintLessThan(usize, 32);
            // A distance that reaches no further than there is, unless wild.
            const far = wild and r.uintLessThan(u8, 40) == 0;
            for (0..32) |_| {
                if (dist.lens[d] != 0 and (far or (d < 30 and distance_base[d] <= made.*))) break;
                d = (d + 1) % 32;
            } else continue;
            try b.code(lit.codes[s], @intCast(lit.lens[s]));
            var length: usize = 0;
            if (k < 29) {
                const extra = r.int(u32) & ((@as(u32, 1) << @intCast(length_extra[k])) - 1);
                try b.put(extra, length_extra[k]);
                length = length_base[k] + extra;
            }
            try b.code(dist.codes[d], @intCast(dist.lens[d]));
            if (d < 30) {
                const n: u6 = @intCast(if (d < 4) 0 else d / 2 - 1);
                const room = if (far) std.math.maxInt(u32) else made.* - distance_base[d];
                const top = (@as(usize, 1) << n) - 1;
                // Often the furthest possible.
                try b.put(@intCast(if (r.boolean()) @min(room, top) else r.uintAtMost(usize, @min(room, top))), n);
            }
            made.* += length;
        } else {
            try b.code(lit.codes[s], @intCast(lit.lens[s]));
            made.* += 1;
        }
    }
    try b.code(lit.codes[256], @intCast(lit.lens[256]));
}

fn dynamic(b: *BitWriter, r: std.Random, made: *usize, wild: bool) !void {
    const nlen: usize = if (r.uintLessThan(u8, 4) == 0) 286 else r.intRangeAtMost(usize, 257, if (wild) 288 else 286);
    const ndist: usize = if (r.uintLessThan(u8, 4) == 0) 30 else r.intRangeAtMost(usize, 1, if (wild) 32 else 30);
    var lit: Codes = .{};
    var dist: Codes = .{};
    lit.complete(r, nlen, r.intRangeAtMost(usize, 1, nlen), 15);
    if (lit.lens[256] == 0 and !(wild and r.uintLessThan(u8, 8) == 0)) {
        // Give the end code some other symbol's place.
        for (lit.lens[0..nlen]) |*l| if (l.* != 0) {
            std.mem.swap(u8, l, &lit.lens[256]);
            break;
        };
    }
    dist.complete(r, ndist, r.intRangeAtMost(usize, 1, ndist), 15);
    if (r.uintLessThan(u8, 6) == 0) dist.lens = @splat(0);
    if (wild) switch (r.uintLessThan(u8, 6)) {
        0 => lit.lens[r.uintLessThan(usize, nlen)] = r.uintAtMost(u8, 15),
        1 => dist.lens[r.uintLessThan(usize, ndist)] = r.uintAtMost(u8, 15),
        else => {},
    };
    lit.assign(288);
    dist.assign(32);
    var all: [320]u8 = undefined;
    @memcpy(all[0..nlen], lit.lens[0..nlen]);
    @memcpy(all[nlen..][0..ndist], dist.lens[0..ndist]);
    const total = nlen + ndist;
    // Run lengths, taken or not at random.
    var ops: [320]struct { u8, u8 } = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < total) {
        var run: usize = 1;
        while (i + run < total and all[i + run] == all[i]) run += 1;
        if (all[i] == 0 and run >= 3 and r.uintLessThan(u8, 8) > 0) {
            const k = @min(run, 138);
            ops[n] = if (k <= 10) .{ 17, @intCast(k - 3) } else .{ 18, @intCast(k - 11) };
            i += k;
        } else if (i > 0 and all[i] == all[i - 1] and run >= 3 and r.boolean()) {
            const k = @min(run, 6);
            ops[n] = .{ 16, @intCast(k - 3) };
            i += k;
        } else {
            ops[n] = .{ all[i], 0 };
            i += 1;
        }
        n += 1;
    }
    if (wild) switch (r.uintLessThan(u8, 8)) {
        0 => ops[n - 1] = .{ 16 + r.uintLessThan(u8, 3), r.int(u8) }, // past the end
        1 => ops[0] = .{ 16, 0 }, // nothing before to repeat
        else => {},
    };
    var used: [19]bool = @splat(false);
    var kinds: usize = 0;
    for (ops[0..n]) |o| if (!used[o[0]]) {
        used[o[0]] = true;
        kinds += 1;
    };
    var cl: Codes = .{};
    var shape: Codes = .{};
    shape.complete(r, 19, kinds, 7);
    var at: usize = 0;
    for (0..19) |s| if (used[s]) {
        while (shape.lens[at] == 0) at += 1;
        cl.lens[s] = shape.lens[at];
        at += 1;
    };
    if (wild and r.uintLessThan(u8, 8) == 0) cl.lens[r.uintLessThan(usize, 19)] = r.uintAtMost(u8, 7);
    cl.assign(19);
    const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    var hclen: usize = 19;
    while (hclen > 4 and cl.lens[order[hclen - 1]] == 0 and r.uintLessThan(u8, 8) > 0) hclen -= 1;
    try b.put(@intCast(nlen - 257), 5);
    try b.put(@intCast(ndist - 1), 5);
    try b.put(@intCast(hclen - 4), 4);
    for (order[0..hclen]) |s| try b.put(cl.lens[s], 3);
    for (ops[0..n]) |o| {
        try b.code(cl.codes[o[0]], @intCast(cl.lens[o[0]]));
        switch (o[0]) {
            16 => try b.put(o[1], 2),
            17 => try b.put(o[1], 3),
            18 => try b.put(o[1], 7),
            else => {},
        }
    }
    try symbols(b, r, &lit, &dist, made, wild);
}

fn grammar(gpa: Allocator, r: std.Random, out: *std.ArrayList(u8), wild: bool) !void {
    var b: BitWriter = .{ .out = out, .gpa = gpa };
    var made: usize = 0;
    const blocks = r.intRangeAtMost(usize, 1, 6);
    for (0..blocks) |k| {
        try b.put(@intFromBool(k + 1 == blocks), 1);
        const kind = if (wild and r.uintLessThan(u8, 30) == 0) 3 else r.uintLessThan(u32, 3);
        try b.put(kind, 2);
        switch (kind) {
            0 => {
                try b.byteAlign(if (r.boolean()) r.int(u32) else 0);
                const n: u16 = switch (r.uintLessThan(u8, 8)) {
                    0 => 0,
                    1 => r.intRangeAtMost(u16, 32700, 65535),
                    else => r.uintLessThan(u16, 300),
                };
                try b.put(n, 16);
                try b.put(if (wild and r.uintLessThan(u8, 16) == 0) r.int(u16) else ~n, 16);
                const to = try out.addManyAsSlice(gpa, n);
                r.bytes(to);
                made += n;
            },
            1 => {
                var lit: Codes = .{};
                var dist: Codes = .{};
                for (lit.lens[0..288], 0..) |*l, i| l.* = if (i < 144) 8 else if (i < 256) 9 else if (i < 280) 7 else 8;
                @memset(dist.lens[0..32], 5);
                lit.assign(288);
                dist.assign(32);
                try symbols(&b, r, &lit, &dist, &made, wild);
            },
            2 => try dynamic(&b, r, &made, wild),
            else => {},
        }
    }
    try b.byteAlign(if (r.boolean()) r.int(u32) else 0);
}

fn deflated(gpa: Allocator, r: std.Random, out: *std.ArrayList(u8)) !void {
    const src = try gpa.alloc(u8, r.uintLessThan(usize, if (r.uintLessThan(u8, 8) == 0) 100_000 else 3000));
    defer gpa.free(src);
    const kind = r.uintLessThan(u8, 4);
    for (src, 0..) |*c, i| c.* = switch (kind) {
        0 => r.int(u8),
        1 => if (i > 0 and r.uintLessThan(u8, 30) > 0) src[i - 1 - r.uintLessThan(usize, @min(i, 60))] else r.int(u8),
        2 => 'a' + @as(u8, @intCast(@min(20, @ctz(r.int(u32) | 1 << 25)))),
        else => 0,
    };
    var s: z.Stream = .{ .next_in = src.ptr, .avail_in = @intCast(src.len) };
    if (z.deflateInit2_(&s, r.intRangeAtMost(c_int, 0, 9), 8, -r.intRangeAtMost(c_int, 9, 15), r.intRangeAtMost(c_int, 1, 9), r.intRangeAtMost(c_int, 0, 4), z.zlibVersion(), @sizeOf(z.Stream)) != 0) @panic("deflateInit2");
    defer _ = z.deflateEnd(&s);
    while (true) {
        const to = try out.addManyAsSlice(gpa, 4096);
        s.next_out = to.ptr;
        s.avail_out = 4096;
        // Flushes of every kind leave their own small blocks.
        const done = s.avail_in == 0;
        const e = z.deflate(&s, if (done) 4 else r.intRangeAtMost(c_int, 0, 3));
        out.items.len -= s.avail_out;
        if (e == 1) return;
    }
}

fn case(gpa: Allocator, seed: u64, number: u64, o1: []u8, o2: []u8, window: []u8) !Verdict {
    var prng: std.Random.DefaultPrng = .init(seed ^ number *% 0x9e3779b97f4a7c15);
    const r = prng.random();
    var d: std.ArrayList(u8) = .empty;
    defer d.deinit(gpa);
    const container = r.enumValue(zi.Container);
    const wild = r.uintLessThan(u8, 3) == 0;
    for (0..if (container == .gzip) r.intRangeAtMost(usize, 1, 3) else 1) |_| {
        const from = d.items.len;
        switch (container) {
            .raw => {},
            .zlib => {
                const cmf: u8 = @as(u8, r.uintLessThan(u8, 8)) << 4 | 8;
                const flags = @as(u8, r.uintLessThan(u8, 4)) << 6 | (if (wild and r.uintLessThan(u8, 8) == 0) @as(u8, 0x20) else 0);
                try d.appendSlice(gpa, &.{ cmf, flags + @as(u8, @intCast(31 - (@as(u16, cmf) << 8 | flags) % 31)) });
            },
            .gzip => {
                const flags: u8 = if (r.boolean()) 0 else r.uintLessThan(u8, 32);
                try d.appendSlice(gpa, &.{ 0x1f, 0x8b, 8, flags });
                for (0..6) |_| try d.append(gpa, r.int(u8));
                if (flags & 4 != 0) {
                    const n = r.uintLessThan(u16, 600);
                    try d.appendSlice(gpa, &.{ @truncate(n), @truncate(n >> 8) });
                    r.bytes(try d.addManyAsSlice(gpa, n));
                }
                for ([2]u8{ 8, 16 }) |f| if (flags & f != 0) {
                    for (0..r.uintLessThan(usize, 500)) |_| try d.append(gpa, r.intRangeAtMost(u8, 1, 255));
                    try d.append(gpa, 0);
                };
                if (flags & 2 != 0) {
                    const c = std.hash.Crc32.hash(d.items[from..]);
                    try d.appendSlice(gpa, &.{ @truncate(c), @truncate(c >> 8) });
                }
            },
        }
        const body = d.items.len;
        if (r.uintLessThan(u8, 3) == 0) try deflated(gpa, r, &d) else try grammar(gpa, r, &d, wild);
        if (container == .raw) continue;
        const inside = judge(d.items[body..], .raw, o1);
        // What zlib says ends the stream is where the trailer goes.
        if (inside.verdict == .whole) d.items.len = body + inside.used;
        var t: [8]u8 = undefined;
        if (container == .gzip) {
            std.mem.writeInt(u32, t[0..4], std.hash.Crc32.hash(inside.out), .little);
            std.mem.writeInt(u32, t[4..8], @intCast(inside.out.len), .little);
            try d.appendSlice(gpa, &t);
        } else {
            std.mem.writeInt(u32, t[0..4], std.hash.Adler32.hash(inside.out), .big);
            try d.appendSlice(gpa, t[0..4]);
        }
    }
    if (r.uintLessThan(u8, 4) == 0) r.bytes(try d.addManyAsSlice(gpa, r.uintLessThan(usize, 40)));
    if (r.uintLessThan(u8, 3) == 0 and d.items.len > 0) for (0..@as(usize, 1) << r.uintAtMost(u3, 3)) |_| {
        // Headers and tables sit near the front.
        const at = r.uintLessThan(usize, if (r.boolean()) @min(d.items.len, 40) else d.items.len);
        switch (r.uintLessThan(u8, 4)) {
            0, 1 => d.items[at] ^= @as(u8, 1) << r.int(u3),
            2 => d.items[at] = r.int(u8),
            else => if (at > 0) {
                d.items.len = at;
            },
        }
    };

    const a = judge(d.items, container, o1);
    const b = ours(r, d.items, container, o2, window);
    // After an error only the verdict counts: how much came before it depends on the pieces.
    if (a.verdict != b.verdict and !(a.verdict == .cut and b.verdict == .bad) and !(a.verdict == .bad and b.verdict == .cut)) return tell(d.items, container, a, b);
    if (!std.mem.startsWith(u8, a.out, b.out) and !std.mem.startsWith(u8, b.out, a.out)) return tell(d.items, container, a, b);
    if (a.verdict == .whole and (a.used != b.used or a.out.len != b.out.len)) return tell(d.items, container, a, b);

    // The whole buffer at once, where nothing may follow.
    const whole = a.verdict == .whole and a.used == d.items.len;
    if (zi.decodeAlloc(gpa, d.items, container, max_out)) |got| {
        defer gpa.free(got);
        if (a.verdict != .long and (!whole or !std.mem.eql(u8, got, a.out))) return tell(d.items, container, a, b);
    } else |e| if (whole or (e == error.TrailingData) != (a.verdict == .whole)) {
        if (e == error.StreamTooLong and a.verdict == .long) return .long;
        if (e != error.StreamTooLong or a.verdict != .long) if (a.verdict != .long) return tell(d.items, container, a, b);
    }
    return a.verdict;
}

fn tell(d: []const u8, container: zi.Container, a: Result, b: Result) error{Different} {
    std.debug.print("{t}, {d} bytes: zlib {t} {d} after {d}, ours {t} {d} after {d}\n{x}\n", .{ container, d.len, a.verdict, a.out.len, a.used, b.verdict, b.out.len, b.used, d[0..@min(d.len, 400)] });
    return error.Different;
}

const Shared = struct {
    io: std.Io,
    seed: u64,
    end: std.Io.Timestamp,
    next: std.atomic.Value(u64) = .init(0),
    counts: [4]std.atomic.Value(u64) = @splat(.init(0)),
    slowest: std.atomic.Value(u64) = .init(0),
};

fn work(s: *Shared) void {
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    const gpa = debug.allocator();
    const o1 = gpa.alloc(u8, max_out) catch @panic("memory");
    const o2 = gpa.alloc(u8, max_out) catch @panic("memory");
    const window = gpa.alloc(u8, zi.Inflate.buffer_len) catch @panic("memory");
    while (true) {
        const from = std.Io.Clock.awake.now(s.io);
        if (from.nanoseconds >= s.end.nanoseconds) break;
        const n = s.next.fetchAdd(1, .monotonic);
        // Looking for leaks is slow.
        const v = case(if (n % 16 == 0) gpa else std.heap.smp_allocator, s.seed, n, o1, o2, window) catch |e| std.debug.panic("--case {d} {d}: {t}", .{ s.seed, n, e });
        _ = s.counts[@backingInt(v)].fetchAdd(1, .monotonic);
        _ = s.slowest.fetchMax(@intCast(from.untilNow(s.io, .awake).nanoseconds), .monotonic);
    }
    gpa.free(o1);
    gpa.free(o2);
    gpa.free(window);
    if (debug.deinit() == .leak) std.debug.panic("leak", .{});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    if (std.mem.eql(u8, args[1], "--case")) {
        const a = init.gpa;
        const buffer = try a.alloc(u8, 2 * max_out + zi.Inflate.buffer_len);
        defer a.free(buffer);
        std.debug.print("{t}\n", .{try case(a, try std.fmt.parseInt(u64, args[2], 10), try std.fmt.parseInt(u64, args[3], 10), buffer[0..max_out], buffer[max_out..][0..max_out], buffer[2 * max_out ..])});
        return;
    }
    const now = std.Io.Clock.awake.now(init.io);
    var s: Shared = .{ .io = init.io, .seed = try std.fmt.parseInt(u64, args[2], 10), .end = .{ .nanoseconds = now.nanoseconds + try std.fmt.parseInt(i96, args[1], 10) * std.time.ns_per_s } };
    const threads = try init.arena.allocator().alloc(std.Thread, std.Thread.getCpuCount() catch 1);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&s});
    for (threads) |t| t.join();
    std.debug.print("zlib {s}: {d} streams, whole {d}, cut {d}, bad {d}, long {d}; slowest {d} ms\n", .{ z.zlibVersion(), s.next.load(.monotonic), s.counts[0].load(.monotonic), s.counts[1].load(.monotonic), s.counts[2].load(.monotonic), s.counts[3].load(.monotonic), s.slowest.load(.monotonic) / std.time.ns_per_ms });
}
