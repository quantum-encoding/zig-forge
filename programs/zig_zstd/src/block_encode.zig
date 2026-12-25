//! Writing compressed blocks, RFC 8878 section 3.1.1.3: from literals and sequences to
//! bytes, with whichever tables come out smallest.

const std = @import("std");
const bits = @import("bits.zig");
const fse = @import("fse.zig");
const fse_encode = @import("fse_encode.zig");
const huffman_encode = @import("huffman_encode.zig");
const tables = @import("tables.zig");
const Dictionary = @import("dictionary.zig").Dictionary;
const Norm = fse_encode.Norm;

/// `offset` is the distance itself; whether it is one of the last three is found here.
pub const Sequence = struct { literals: u32, match: u32, offset: u32 };

/// Matches of a block have 3 bytes at least.
pub const sequences_max = tables.block_max / 3 + 1;

const small_literal_codes = codes(64, .literal);
const small_match_codes = codes(131, .match);

fn codes(comptime n: usize, kind: fse.Kind) [n]u8 {
    @setEvalBranchQuota(10000);
    var t: [n]u8 = @splat(0);
    var c: u8 = 0;
    for (&t, 0..) |*x, v| {
        while (c + 1 < kind.symbols() and kind.code(c + 1).base <= v) c += 1;
        x.* = c;
    }
    return t;
}

pub inline fn literalCode(n: u32) u8 {
    return if (n < 64) small_literal_codes[n] else @as(u8, std.math.log2_int(u32, n)) + 19;
}
pub inline fn matchCode(n: u32) u8 {
    return if (n < 131) small_match_codes[n] else @as(u8, std.math.log2_int(u32, n - 3)) + 36;
}

/// The last three offsets, as a decoder keeps them.
pub const Repeat = struct {
    r: [3]u32 = tables.repeat_default,

    /// What stands for an offset: 1 to 3 for the last ones, else 3 more than it is.
    pub inline fn value(x: *const Repeat, offset: u32, literals: u32) u32 {
        if (literals != 0) {
            if (offset == x.r[0]) return 1;
            if (offset == x.r[1]) return 2;
            if (offset == x.r[2]) return 3;
        } else {
            if (offset == x.r[1]) return 1;
            if (offset == x.r[2]) return 2;
            if (offset == x.r[0] - 1) return 3;
        }
        return offset + 3;
    }

    pub inline fn update(x: *Repeat, offset: u32, literals: u32) void {
        if (offset == x.r[0] and literals != 0) return;
        // Without literals the third is one less than the first, and all three move.
        if (offset != x.r[1]) x.r[2] = x.r[1];
        x.r[1] = x.r[0];
        x.r[0] = offset;
    }
};

const Coder = struct {
    norm: Norm = .{},
    table: fse_encode.Table = .{},
    /// A later block may use it again.
    valid: bool = false,

    fn set(c: *Coder, norm: Norm) void {
        c.norm = norm;
        c.table.build(norm.slice(), norm.log);
        c.valid = true;
    }
};

const Entropy = struct {
    huffman: huffman_encode.Code = .{},
    literal: Coder = .{},
    offset: Coder = .{},
    match: Coder = .{},
};

const Counts = struct {
    literal: [tables.literal_codes]u32,
    offset: [tables.offset_codes]u32,
    match: [tables.match_codes]u32,
};

const default_tables = blk: {
    @setEvalBranchQuota(100000);
    var t: [3]Coder = undefined;
    for (&t, [_]fse.Kind{ .literal, .offset, .match }) |*c, kind| {
        const d = kind.default();
        c.* = .{ .table = .{ .next = @splat(0), .symbol = @splat(.{ .find = 0, .bits = 0 }) } };
        var n: Norm = .{ .count = d.norm.len, .log = d.log };
        @memcpy(n.n[0..d.norm.len], d.norm);
        c.set(n);
    }
    break :blk t;
};

/// Large; belongs on the heap.
pub const Blocks = struct {
    /// What the last compressed block left to the decoder, and what this one will.
    entropy: [2]Entropy = @splat(.{}),
    now: u1 = 0,
    repeat: Repeat = .{},
    next_repeat: Repeat = .{},
    /// Raw literals, for speed.
    raw_literals: bool = false,
    values: [sequences_max]u32 = undefined,

    pub fn reset(e: *Blocks, dictionary: ?*const Dictionary) void {
        const x = &e.entropy[e.now];
        x.huffman.count = 0;
        inline for (.{ "literal", "offset", "match" }) |k| @field(x, k).valid = false;
        e.repeat = .{};
        const p = (dictionary orelse return).parts orelse return;
        if (p.weights.log <= tables.huffman_bits_max) x.huffman = .fromWeights(&p.weights);
        inline for (.{ "literal", "offset", "match" }) |k| {
            const n = &@field(p, k ++ "_norm");
            var norm: Norm = .{ .count = n.count, .log = n.log };
            @memcpy(norm.n[0..n.count], n.slice());
            @field(x, k).set(norm);
        }
        e.repeat = .{ .r = p.repeat };
    }

    /// The block was used, so that the next one builds on it.
    pub fn commit(e: *Blocks) void {
        e.now ^= 1;
        e.repeat = e.next_repeat;
    }

    /// Returns the size, or null if it does not fit in `out`.
    pub fn write(e: *Blocks, literals: []const u8, seqs: []const Sequence, out: []u8) ?usize {
        const before = &e.entropy[e.now];
        const next = &e.entropy[e.now ^ 1];
        var at = writeLiterals(before, next, literals, e.raw_literals, out) orelse return null;
        if (out.len - at < 4) return null;
        const n = seqs.len;
        if (n < 128) {
            out[at] = @intCast(n);
            at += 1;
        } else if (n < 0x7f00) {
            out[at] = @intCast((n >> 8) + 128);
            out[at + 1] = @truncate(n);
            at += 2;
        } else {
            out[at] = 255;
            std.mem.writeInt(u16, out[at + 1 ..][0..2], @intCast(n - 0x7f00), .little);
            at += 3;
        }
        e.next_repeat = e.repeat;
        if (n == 0) {
            inline for (.{ "literal", "offset", "match" }) |k| @field(next, k) = @field(before, k);
            return at;
        }
        const modes = at;
        if (at == out.len) return null;
        at += 1;

        var counts: Counts = undefined;
        e.next_repeat = e.count(e.repeat, seqs, &counts);
        const last = seqs[n - 1];
        const lc = literalCode(last.literals);
        const oc: u8 = std.math.log2_int(u32, e.values[n - 1]);
        const mc = matchCode(last.match);
        var w: bits.Writer = .{ .b = out[at..] };
        const lm = choose(.literal, &before.literal, &next.literal, &counts.literal, lc, @intCast(n), &w);
        const om = choose(.offset, &before.offset, &next.offset, &counts.offset, oc, @intCast(n), &w);
        const mm = choose(.match, &before.match, &next.match, &counts.match, mc, @intCast(n), &w);
        at += w.finish() orelse return null;
        out[modes] = lm << 6 | om << 4 | mm << 2;

        const lt = if (lm == 0) &default_tables[0].table else &next.literal.table;
        const ot = if (om == 0) &default_tables[1].table else &next.offset.table;
        const mt = if (mm == 0) &default_tables[2].table else &next.match.table;
        w = .{ .b = out[at..] };
        var ls = lt.start(lc);
        var os = ot.start(oc);
        var ms = mt.start(mc);
        extra(&w, last, e.values[n - 1], lc, oc, mc);
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            const s = seqs[i];
            const v = e.values[i];
            const l = literalCode(s.literals);
            const o: u8 = std.math.log2_int(u32, v);
            const m = matchCode(s.match);
            ot.put(&w, &os, o);
            mt.put(&w, &ms, m);
            lt.put(&w, &ls, l);
            w.flush();
            extra(&w, s, v, l, o, m);
        }
        mt.end(&w, ms);
        ot.end(&w, os);
        lt.end(&w, ls);
        return at + (w.finishMarked() orelse return null);
    }

    inline fn extra(w: *bits.Writer, s: Sequence, value: u32, l: u8, o: u8, m: u8) void {
        const lx = tables.literal_code[l];
        const mx = tables.match_code[m];
        w.add(s.literals - lx.base, lx.extra);
        w.add(s.match - mx.base, mx.extra);
        // 7 waiting bits and twice 16.
        if (lx.extra + mx.extra > 24) w.flush();
        w.add(value - (@as(u32, 1) << @intCast(o)), o);
        w.flush();
    }

    /// Finds `values`, and how often there is each code.
    fn count(e: *Blocks, from: Repeat, seqs: []const Sequence, c: *Counts) Repeat {
        c.* = .{ .literal = @splat(0), .offset = @splat(0), .match = @splat(0) };
        var r = from;
        for (seqs, e.values[0..seqs.len]) |s, *v| {
            v.* = r.value(s.offset, s.literals);
            r.update(s.offset, s.literals);
            c.literal[literalCode(s.literals)] += 1;
            c.offset[std.math.log2_int(u32, v.*)] += 1;
            c.match[matchCode(s.match)] += 1;
        }
        return r;
    }

    /// About how many bytes the block would take, beginning with fresh tables.
    pub fn estimate(e: *Blocks, literals: []const u8, seqs: []const Sequence) usize {
        const before = &e.entropy[e.now];
        var sum: usize = 0;
        {
            var c: [256]u32 = undefined;
            histogram(literals, &c);
            var best = literals.len;
            if (!e.raw_literals) {
                if (huffman_encode.Code.from(&c, 11)) |x| {
                    var b: [200]u8 = undefined;
                    if (x.describe(&b)) |head| best = @min(best, head + x.cost(&c).? + 6);
                } else best = @min(best, 1);
                if (before.huffman.count > 0) if (before.huffman.cost(&c)) |k| {
                    best = @min(best, k + 6);
                };
            }
            sum += 3 + best;
        }
        if (seqs.len == 0) return sum + 1;
        var c: Counts = undefined;
        _ = e.count(e.repeat, seqs, &c);
        var quarter_bytes: u64 = 0;
        inline for (.{ .literal, .offset, .match }) |kind| {
            const k: fse.Kind = kind;
            const all = trim(&@field(c, @tagName(k)));
            const p = plan(k, &@field(before, @tagName(k)), all, @intCast(seqs.len));
            quarter_bytes += p.cost;
            for (all, 0..) |x, s| quarter_bytes += @as(u64, x) * k.code(@intCast(s)).extra * 256;
        }
        return sum + 4 + @as(usize, @intCast(quarter_bytes / (256 * 8)));
    }
};

fn trim(counts: []const u32) []const u32 {
    var n = counts.len;
    while (counts[n - 1] == 0) n -= 1;
    return counts[0..n];
}

const Plan = struct { mode: u8, cost: u64, norm: Norm = .{} };

/// Which mode is the best for a table. The cost is in 1/256 bit.
fn plan(kind: fse.Kind, before: *const Coder, counts: []const u32, total: u32) Plan {
    const usual = default_tables[@intFromEnum(kind)].norm.cost(counts);
    if (counts[counts.len - 1] == total) {
        if (total <= 2) if (usual) |c| return .{ .mode = 0, .cost = c };
        return .{ .mode = 1, .cost = 8 * 256 };
    }
    var best: Plan = .{ .mode = 0, .cost = usual orelse std.math.maxInt(u64) };
    if (before.valid) if (before.norm.cost(counts)) |c| {
        if (c < best.cost) best = .{ .mode = 3, .cost = c };
    };
    const log = fse_encode.tableLog(total, counts.len, kind.maxLog());
    const norm: Norm = .from(counts, total, log);
    var b: [128]u8 = undefined;
    var w: bits.Writer = .{ .b = &b };
    norm.write(&w);
    const c = norm.cost(counts).? + w.finish().? * 8 * 256;
    if (c < best.cost) best = .{ .mode = 2, .cost = c, .norm = norm };
    return best;
}

/// Decide, describe, and leave the table in `next`. Returns the mode.
fn choose(kind: fse.Kind, before: *const Coder, next: *Coder, all: []u32, last: u8, n: u32, w: *bits.Writer) u8 {
    // The last symbol costs nothing, being where the states begin.
    var total = n;
    if (all[last] > 1) {
        all[last] -= 1;
        total -= 1;
    }
    const p = plan(kind, before, trim(all), total);
    switch (p.mode) {
        // Never repeated, as they can be had again for nothing or for a byte.
        0 => next.valid = false,
        1 => {
            next.valid = false;
            next.table.single(last);
            w.add(last, 8);
            w.flush();
        },
        2 => {
            next.set(p.norm);
            p.norm.write(w);
            // Whole bytes.
            w.flush();
            if (w.n > 0) {
                w.n = 8;
                w.flush();
            }
        },
        else => next.* = before.*,
    }
    return p.mode;
}

fn histogram(b: []const u8, out: *[256]u32) void {
    // Four, so that runs of one byte do not wait for each other.
    var c: [4][256]u32 = @splat(@splat(0));
    var i: usize = 0;
    while (b.len - i >= 4) : (i += 4) {
        inline for (0..4) |k| c[k][b[i + k]] += 1;
    }
    for (b[i..]) |x| c[0][x] += 1;
    for (out, 0..) |*o, s| o.* = c[0][s] + c[1][s] + c[2][s] + c[3][s];
}

fn writeLiterals(before: *const Entropy, next: *Entropy, b: []const u8, only_raw: bool, out: []u8) ?usize {
    const n = b.len;
    if (out.len < 6) return null;
    next.huffman = before.huffman;
    const head: usize = if (n < 32) 1 else if (n < 4096) 2 else 3;
    const first: u32 = @intCast(if (head == 1) n << 3 else n << 4 | (if (head == 2) @as(usize, 1) else 3) << 2);
    var kind: u32 = 0;
    if (n >= 8 and !only_raw) compress: {
        var c: [256]u32 = undefined;
        histogram(b, &c);
        if (c[b[0]] == n) {
            kind = 1;
            break :compress;
        }
        const large: usize = if (n < 1024) 3 else if (n < 16384) 4 else 5;
        const four = n >= 256;
        const more: usize = if (four) 10 else 1;
        var body = out[large..];
        const old = if (before.huffman.count > 0) before.huffman.cost(&c) else null;
        var size = n - n / 64 - @min(n - n / 64, 2);
        var use_old = false;
        if (old) |k| if (k + more < size) {
            size = k + more;
            use_old = true;
        };
        var table: usize = 0;
        if (huffman_encode.Code.from(&c, 11)) |x| if (x.cost(&c).? + more < size) if (x.describe(body)) |k| {
            if (k + x.cost(&c).? + more < size) {
                table = k;
                next.huffman = x;
                size = 0;
                use_old = false;
            }
        };
        if (table == 0 and !use_old) break :compress;
        const k = table + (next.huffman.write(b, four, body[table..]) orelse {
            next.huffman = before.huffman;
            break :compress;
        });
        if (k >= n) {
            next.huffman = before.huffman;
            break :compress;
        }
        const format: u64 = if (!four) 0 else large - 2;
        const width: u6 = switch (large) {
            3 => 10,
            4 => 14,
            else => 18,
        };
        const v = @as(u64, if (use_old) 3 else 2) | format << 2 | @as(u64, n) << 4 | @as(u64, k) << (4 + width);
        var h: [8]u8 = undefined;
        std.mem.writeInt(u64, &h, v, .little);
        @memcpy(out[0..large], h[0..large]);
        return large + k;
    }
    var h: [4]u8 = undefined;
    std.mem.writeInt(u32, &h, first | kind, .little);
    @memcpy(out[0..head], h[0..head]);
    const body = if (kind == 1) b[0..1] else b;
    if (out.len - head < body.len) return null;
    @memcpy(out[head..][0..body.len], body);
    return head + body.len;
}
