//! Decoding of compressed blocks, RFC 8878 section 3.1.1.3. Everything that comes
//! from the data is checked before it is an index or a length.

const std = @import("std");
const bits = @import("bits.zig");
const fse = @import("fse.zig");
const huffman = @import("huffman.zig");
const tables = @import("tables.zig");

pub const Error = error{Corrupt};

/// Copies go in pieces of this size, up to one piece too far.
const piece = 16;
/// Space wanted behind the data for that; with less it goes on byte by byte.
pub const slack = 2 * piece;

/// Where the data of a frame goes, and what matches may refer to.
pub const Window = struct {
    out: []u8,
    at: usize,
    /// The first byte of this run. `old` comes directly before it: a dictionary, or the
    /// end of the run before when `out` is used in turns.
    start: usize,
    old: []const u8 = &.{},
    /// Bytes of the frame before `start`.
    passed: u64 = 0,
    size: u64,

    /// Section 3.1.1.5: matches reach back `size` bytes, and to the whole dictionary
    /// until that many are decoded.
    fn reach(w: *const Window, at: usize) u64 {
        const run = at - w.start;
        return if (w.passed + run <= w.size) @as(u64, run) + w.old.len else w.size;
    }
};

const literal_default: fse.SequenceTable = .initDefault(.literal);
const offset_default: fse.SequenceTable = .initDefault(.offset);
const match_default: fse.SequenceTable = .initDefault(.match);

/// The tables that a block may take over from the one before, or a frame from its
/// dictionary.
pub const Entropy = struct {
    huffman: ?*const huffman.Table = null,
    literal: ?*const fse.SequenceTable = null,
    offset: ?*const fse.SequenceTable = null,
    match: ?*const fse.SequenceTable = null,
    repeat: [3]u32 = tables.repeat_default,
};

/// Large, and may not be moved while a frame is decoded.
pub const Blocks = struct {
    now: Entropy = .{},
    huffman: huffman.Table = .{},
    literal: fse.SequenceTable = .{},
    offset: fse.SequenceTable = .{},
    match: fse.SequenceTable = .{},
    literals: [tables.block_max + slack]u8 = undefined,

    /// For a new frame.
    pub fn reset(d: *Blocks, from: Entropy) void {
        d.now = from;
    }

    const Literals = struct {
        b: []const u8,
        /// Bytes that may be read from the beginning of `b`.
        room: usize,
        used: usize,
    };

    /// Decode a block to `w`, at most `limit` bytes. Returns their number.
    pub fn decode(d: *Blocks, b: []const u8, w: *Window, limit: usize) Error!usize {
        const start = w.at;
        const literals = try d.readLiterals(b, limit);
        try d.sequences(b[literals.used..], literals, w, start + limit);
        return w.at - start;
    }

    fn readLiterals(d: *Blocks, b: []const u8, limit: usize) Error!Literals {
        if (b.len == 0) return error.Corrupt;
        const kind = b[0] & 3;
        const format = b[0] >> 2 & 3;
        if (kind < 2) {
            const head: usize = switch (format) {
                0, 2 => 1,
                1 => 2,
                else => 3,
            };
            if (b.len < head) return error.Corrupt;
            const n: usize = switch (head) {
                1 => b[0] >> 3,
                2 => std.mem.readInt(u16, b[0..2], .little) >> 4,
                else => std.mem.readInt(u24, b[0..3], .little) >> 4,
            };
            if (n > limit or n > tables.block_max) return error.Corrupt;
            if (kind == 0) {
                if (b.len - head < n) return error.Corrupt;
                return .{ .b = b[head..][0..n], .room = b.len - head, .used = head + n };
            }
            if (b.len == head) return error.Corrupt;
            @memset(d.literals[0..n], b[head]);
            return .{ .b = d.literals[0..n], .room = d.literals.len, .used = head + 1 };
        }
        const head: usize = if (format < 2) 3 else format + 2;
        if (b.len < head) return error.Corrupt;
        var h: [8]u8 = @splat(0);
        @memcpy(h[0..head], b[0..head]);
        const v = bits.read64(&h, 0) >> 4;
        const width: u6 = switch (format) {
            0, 1 => 10,
            2 => 14,
            else => 18,
        };
        const mask = (@as(u64, 1) << width) - 1;
        const n: usize = @intCast(v & mask);
        const size: usize = @intCast(v >> width & mask);
        if (n > limit or n > tables.block_max or b.len - head < size) return error.Corrupt;
        var s = b[head..][0..size];
        if (kind == 2) {
            d.now.huffman = null;
            var weights: huffman.Weights = .{};
            s = s[try weights.read(s)..];
            d.huffman.build(&weights);
            d.now.huffman = &d.huffman;
        }
        const codes = d.now.huffman orelse return error.Corrupt;
        const o = d.literals[0..n];
        if (format == 0) try codes.decode1(s, o) else try codes.decode4(s, o);
        return .{ .b = o, .room = d.literals.len, .used = head + size };
    }

    fn sequences(d: *Blocks, b: []const u8, literals: Literals, w: *Window, end: usize) Error!void {
        if (b.len == 0) return error.Corrupt;
        var count: usize = b[0];
        var i: usize = 1;
        if (count == 255) {
            if (b.len < 3) return error.Corrupt;
            count = @as(usize, std.mem.readInt(u16, b[1..3], .little)) + 0x7f00;
            i = 3;
        } else if (count >= 128) {
            if (b.len < 2) return error.Corrupt;
            count = (count - 128) * 256 + b[1];
            i = 2;
        }
        var from: usize = 0;
        if (count == 0) {
            if (i != b.len) return error.Corrupt;
        } else {
            if (b.len == i) return error.Corrupt;
            const modes = b[i];
            i += 1;
            if (modes & 3 != 0) return error.Corrupt;
            i += try table(.literal, &d.now.literal, &d.literal, &literal_default, modes >> 6, b[i..]);
            i += try table(.offset, &d.now.offset, &d.offset, &offset_default, modes >> 4 & 3, b[i..]);
            i += try table(.match, &d.now.match, &d.match, &match_default, modes >> 2 & 3, b[i..]);
            from = try d.run(b[i..], count, literals, w, end);
        }
        const rest = literals.b[from..];
        if (rest.len > end - w.at) return error.Corrupt;
        @memcpy(w.out[w.at..][0..rest.len], rest);
        w.at += rest.len;
    }

    /// Execute `count` sequences. Returns how many literals they took.
    fn run(d: *Blocks, b: []const u8, count: usize, literals: Literals, w: *Window, end: usize) Error!usize {
        const lt = &d.now.literal.?.s;
        const ot = &d.now.offset.?.s;
        const mt = &d.now.match.?.s;
        const out = w.out.ptr;
        const lit = literals.b.ptr;
        const lit_end = literals.b.len;
        // Below these, whole pieces may be copied. Without room for one that is nowhere:
        // a copy of no bytes takes a piece as well.
        const lit_stop = @min(lit_end + 1, (literals.room + 1) -| piece);
        const stop = @min(end + 1, (w.out.len + 1) -| slack);
        const start = w.start;
        const size: usize = @intCast(@min(w.size, std.math.maxInt(usize)));

        var r: bits.Backward = try .init(b);
        var ls: usize = @intCast(r.read(d.now.literal.?.log));
        var os: usize = @intCast(r.read(d.now.offset.?.log));
        var ms: usize = @intCast(r.read(d.now.match.?.log));
        var r0, var r1, var r2 = d.now.repeat;
        var at = w.at;
        var from: usize = 0;
        var left = count;
        while (true) {
            r.refill();
            const l = lt[ls];
            const o = ot[os];
            const m = mt[ms];
            // At most 31, 16, 16 and 26 bits, of which 57 are there.
            const many = @as(u32, o.extra) + l.extra + m.extra > 57 - 26;
            const raw = o.base + @as(u32, @intCast(r.read(@intCast(o.extra))));
            if (many) {
                @branchHint(.unlikely);
                r.refill();
            }
            const match: usize = m.base + @as(usize, @intCast(r.read(@intCast(m.extra))));
            const lits: usize = l.base + @as(usize, @intCast(r.read(@intCast(l.extra))));
            if (many) {
                @branchHint(.unlikely);
                r.refill();
            }

            var offset: u32 = undefined;
            if (raw > 3) {
                offset = raw - 3;
                r2 = r1;
                r1 = r0;
                r0 = offset;
            } else {
                // One of the last three, or without literals the other two and one less
                // than the last.
                switch (raw - 1 + @intFromBool(lits == 0)) {
                    0 => offset = r0,
                    1 => {
                        offset = r1;
                        r1 = r0;
                        r0 = offset;
                    },
                    else => |k| {
                        offset = if (k == 2) r2 else r0 - 1;
                        // Repeated offsets are never 0, but this may be.
                        if (offset == 0) return error.Corrupt;
                        r2 = r1;
                        r1 = r0;
                        r0 = offset;
                    },
                }
            }

            const lit_to = from + lits;
            const to = at + lits;
            if (lit_to < lit_stop and to + match < stop) {
                @branchHint(.likely);
                // Nothing checks the pointers.
                std.debug.assert(from + copied(lits) <= literals.room);
                std.debug.assert(@max(at + copied(lits), to + copied(match)) <= w.out.len);
                copyApart(out + at, lit + from, lits);
                if (offset <= to - start and offset <= size) {
                    @branchHint(.likely);
                    copyMatch(out + to, offset, match);
                } else try copyOld(w, to, offset, match);
            } else {
                if (lit_to > lit_end or to + match > end) return error.Corrupt;
                @memcpy(out[at..to], lit[from..lit_to]);
                if (offset <= to - start and offset <= size) {
                    for (out[to..][0..match], (out + to - offset)[0..match]) |*x, s| x.* = s;
                } else try copyOld(w, to, offset, match);
            }
            from = lit_to;
            at = to + match;

            left -= 1;
            if (left == 0) break;
            ls = l.next + @as(usize, @intCast(r.read(@intCast(l.bits))));
            ms = m.next + @as(usize, @intCast(r.read(@intCast(m.bits))));
            os = o.next + @as(usize, @intCast(r.read(@intCast(o.bits))));
        }
        r.refill();
        if (!r.done()) return error.Corrupt;
        d.now.repeat = .{ r0, r1, r2 };
        w.at = at;
        return from;
    }

    /// Make a table ready as the mode says: the usual one, a single symbol, described
    /// here, or as before. Returns the bytes that it took.
    fn table(kind: fse.Kind, now: *?*const fse.SequenceTable, own: *fse.SequenceTable, usual: *const fse.SequenceTable, mode: u8, b: []const u8) Error!usize {
        switch (mode) {
            0 => now.* = usual,
            1 => {
                if (b.len == 0 or b[0] >= kind.symbols()) return error.Corrupt;
                own.single(kind, b[0]);
                now.* = own;
                return 1;
            },
            2 => {
                now.* = null;
                var norm: [tables.match_codes]i16 = undefined;
                const x = try fse.describe(b, norm[0..kind.symbols()], kind.maxLog());
                own.build(kind, norm[0..x.count], x.log);
                now.* = own;
                return x.bytes;
            },
            else => if (now.* == null) return error.Corrupt,
        }
        return 0;
    }
};

/// A match that begins before the current run.
fn copyOld(w: *Window, at: usize, offset: usize, match: usize) Error!void {
    @branchHint(.unlikely);
    if (offset > w.reach(at)) return error.Corrupt;
    var n = match;
    var to = at;
    const run = at - w.start;
    if (offset > run) {
        const back = offset - run;
        const k = @min(back, n);
        // `old` may be the end of `out`, being written to from its beginning; the source
        // is always ahead.
        for (w.out[to..][0..k], w.old[w.old.len - back ..][0..k]) |*x, s| x.* = s;
        to += k;
        n -= k;
        if (n == 0) return;
    }
    for (w.out[to..][0..n], w.out[to - offset ..][0..n]) |*x, s| x.* = s;
}

/// Bytes that a copy of `n` in whole pieces takes.
inline fn copied(n: usize) usize {
    return @max(piece, std.mem.alignForward(usize, n, piece));
}

inline fn copyPiece(to: [*]u8, from: [*]const u8) void {
    to[0..piece].* = @as([piece]u8, from[0..piece].*);
}

/// Up to `piece` bytes too many.
inline fn copyApart(to: [*]u8, from: [*]const u8, n: usize) void {
    copyPiece(to, from);
    var i: usize = piece;
    while (i < n) : (i += piece) copyPiece(to + i, from + i);
}

/// Repeat what stands `offset` bytes back, which may run into the copy itself.
/// Up to `piece` bytes too many.
inline fn copyMatch(to: [*]u8, offset: usize, n: usize) void {
    if (offset >= piece) {
        @branchHint(.likely);
        return copyApart(to, to - offset, n);
    }
    const from = to - offset;
    for (0..piece) |i| to[i] = from[i];
    if (n <= piece) return;
    // The data has the period `offset`, so also this multiple of it.
    const far = offset * ((piece - 1) / offset + 1);
    copyApart(to + piece, to + piece - far, n - piece);
}
