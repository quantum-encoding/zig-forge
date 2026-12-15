//! Exact-scan vector index stored in the B+tree, so it commits and rolls back with
//! everything else. Cosine and dot product over `f32` or symmetric `i8`-quantised
//! embeddings, computed with `@Vector` SIMD.
//!
//! Layout (namespace 0x01): `01 | len | name | 00` → config (`dim u32 | kind u8 | count u64`),
//! `01 | len | name | 01 | id u64 BE` → one vector:
//!   f32: `norm f32 | dim × f32`; i8: `scale f32 | qnorm f32 | dim × i8` (little-endian).

const std = @import("std");
const builtin = @import("builtin");
const db = @import("db.zig");
const Txn = db.Txn;

pub const Kind = enum(u8) { f32 = 1, i8 = 2 };
pub const Metric = enum { cosine, dot };
pub const Hit = struct { id: u64, score: f32 };

pub const max_name = 64;
pub const max_dim = 16384;

pub const Error = db.Error || error{ IndexMismatch, DimensionMismatch, InvalidVector, InvalidName };

const sub_config: u8 = 0;
const sub_vec: u8 = 1;
const key_cap = 3 + max_name + 8;
const little = builtin.cpu.arch.endian() == .little;

fn prefixKey(buf: *[key_cap]u8, name: []const u8, sub: u8) []u8 {
    buf[0] = db.ns_vector;
    buf[1] = @intCast(name.len);
    @memcpy(buf[2..][0..name.len], name);
    buf[2 + name.len] = sub;
    return buf[0 .. 3 + name.len];
}

fn vecKey(buf: *[key_cap]u8, name: []const u8, id: u64) []u8 {
    const p = prefixKey(buf, name, sub_vec);
    std.mem.writeInt(u64, buf[p.len..][0..8], id, .big);
    return buf[0 .. p.len + 8];
}

pub const Index = struct {
    name_buf: [max_name]u8 = undefined,
    name_len: usize = 0,
    dim: u32,
    kind: Kind,

    pub fn name(self: *const Index) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn checkName(n: []const u8) Error!void {
        if (n.len == 0 or n.len > max_name) return error.InvalidName;
    }

    /// Open the index `name`, creating it if absent. Fails if it exists with another shape.
    pub fn create(txn: *Txn, n: []const u8, dim: u32, kind: Kind) Error!Index {
        try checkName(n);
        if (dim == 0 or dim > max_dim) return error.DimensionMismatch;
        if (try open(txn, n)) |ix| {
            if (ix.dim != dim or ix.kind != kind) return error.IndexMismatch;
            return ix;
        }
        var ix: Index = .{ .dim = dim, .kind = kind, .name_len = n.len };
        @memcpy(ix.name_buf[0..n.len], n);
        try ix.writeConfig(txn, 0);
        return ix;
    }

    pub fn open(txn: *Txn, n: []const u8) Error!?Index {
        try checkName(n);
        var kb: [key_cap]u8 = undefined;
        const v = (try txn.getRaw(prefixKey(&kb, n, sub_config))) orelse return null;
        if (v.len != 13) return error.Corrupt;
        const kind: Kind = switch (v[4]) {
            1 => .f32,
            2 => .i8,
            else => return error.Corrupt,
        };
        var ix: Index = .{ .dim = std.mem.readInt(u32, v[0..4], .little), .kind = kind, .name_len = n.len };
        @memcpy(ix.name_buf[0..n.len], n);
        return ix;
    }

    fn writeConfig(self: *const Index, txn: *Txn, count_: u64) Error!void {
        var kb: [key_cap]u8 = undefined;
        var v: [13]u8 = undefined;
        std.mem.writeInt(u32, v[0..4], self.dim, .little);
        v[4] = @intFromEnum(self.kind);
        std.mem.writeInt(u64, v[5..13], count_, .little);
        try txn.putRaw(prefixKey(&kb, self.name(), sub_config), &v);
    }

    pub fn count(self: *const Index, txn: *Txn) Error!u64 {
        var kb: [key_cap]u8 = undefined;
        const v = (try txn.getRaw(prefixKey(&kb, self.name(), sub_config))) orelse return error.Corrupt;
        if (v.len != 13) return error.Corrupt;
        return std.mem.readInt(u64, v[5..13], .little);
    }

    fn encodedLen(self: *const Index) usize {
        return switch (self.kind) {
            .f32 => 4 + 4 * @as(usize, self.dim),
            .i8 => 8 + @as(usize, self.dim),
        };
    }

    /// Insert or replace the vector for `id`.
    pub fn add(self: *const Index, txn: *Txn, id: u64, vec: []const f32) Error!void {
        if (vec.len != self.dim) return error.DimensionMismatch;
        for (vec) |x| if (!std.math.isFinite(x)) return error.InvalidVector;
        const a = txn.allocator();
        const buf = try a.alloc(u8, self.encodedLen());
        defer a.free(buf);
        self.encode(vec, buf);
        var kb: [key_cap]u8 = undefined;
        const key = vecKey(&kb, self.name(), id);
        const existed = (try txn.getRaw(key)) != null;
        try txn.putRaw(key, buf);
        if (!existed) try self.writeConfig(txn, (try self.count(txn)) + 1);
    }

    pub fn remove(self: *const Index, txn: *Txn, id: u64) Error!bool {
        var kb: [key_cap]u8 = undefined;
        if (!try txn.deleteRaw(vecKey(&kb, self.name(), id))) return false;
        try self.writeConfig(txn, (try self.count(txn)) -| 1);
        return true;
    }

    /// The stored vector for `id` (dequantised for `i8`).
    pub fn get(self: *const Index, txn: *Txn, id: u64, out: []f32) Error!bool {
        if (out.len != self.dim) return error.DimensionMismatch;
        var kb: [key_cap]u8 = undefined;
        const v = (try txn.getRaw(vecKey(&kb, self.name(), id))) orelse return false;
        if (v.len != self.encodedLen()) return error.Corrupt;
        switch (self.kind) {
            .f32 => for (out, 0..) |*x, i| {
                x.* = @bitCast(std.mem.readInt(u32, v[4 + 4 * i ..][0..4], .little));
            },
            .i8 => {
                const scale: f32 = @bitCast(std.mem.readInt(u32, v[0..4], .little));
                for (out, 0..) |*x, i| x.* = @as(f32, @floatFromInt(@as(i8, @bitCast(v[8 + i])))) * scale;
            },
        }
        return true;
    }

    fn encode(self: *const Index, vec: []const f32, out: []u8) void {
        switch (self.kind) {
            .f32 => {
                std.mem.writeInt(u32, out[0..4], @bitCast(norm(vec)), .little);
                for (vec, 0..) |x, i| std.mem.writeInt(u32, out[4 + 4 * i ..][0..4], @bitCast(x), .little);
            },
            .i8 => {
                const q = quantise(vec, out[8..]);
                std.mem.writeInt(u32, out[0..4], @bitCast(q.scale), .little);
                std.mem.writeInt(u32, out[4..8], @bitCast(q.qnorm), .little);
            },
        }
    }

    /// The `k` best matches for `query`, best first, written to `out[0..k]`; returns how
    /// many were found. Ties keep the smaller id first.
    pub fn search(self: *const Index, txn: *Txn, query: []const f32, metric: Metric, out: []Hit) Error!usize {
        if (query.len != self.dim) return error.DimensionMismatch;
        for (query) |x| if (!std.math.isFinite(x)) return error.InvalidVector;
        if (out.len == 0) return 0;
        const a = txn.allocator();
        const qbytes = try a.alloc(u8, self.dim);
        defer a.free(qbytes);
        const qn = norm(query);
        const qq = if (self.kind == .i8) quantise(query, qbytes) else Quantised{ .scale = 0, .qnorm = 0 };

        var kb: [key_cap]u8 = undefined;
        const prefix = prefixKey(&kb, self.name(), sub_vec);
        var top: TopK = .{ .out = out };
        var cur = txn.cursorRaw();
        defer cur.deinit();
        var e = try cur.seek(prefix);
        const want = self.encodedLen();
        while (e) |kv| : (e = try cur.next()) {
            if (kv.key.len != prefix.len + 8 or !std.mem.startsWith(u8, kv.key, prefix)) break;
            if (kv.value.len != want) return error.Corrupt;
            const id = std.mem.readInt(u64, kv.key[prefix.len..][0..8], .big);
            const v = kv.value;
            const score: f32 = switch (self.kind) {
                .f32 => blk: {
                    const d = dotF32(query, v[4..]);
                    if (metric == .dot) break :blk d;
                    const vn: f32 = @bitCast(std.mem.readInt(u32, v[0..4], .little));
                    break :blk if (vn == 0 or qn == 0) 0 else d / (qn * vn);
                },
                .i8 => blk: {
                    const d: f32 = @floatFromInt(dotI8(qbytes, v[8..]));
                    const vs: f32 = @bitCast(std.mem.readInt(u32, v[0..4], .little));
                    if (metric == .dot) break :blk d * qq.scale * vs;
                    const vq: f32 = @bitCast(std.mem.readInt(u32, v[4..8], .little));
                    break :blk if (vq == 0 or qq.qnorm == 0) 0 else d / (qq.qnorm * vq);
                },
            };
            top.offer(id, score);
        }
        return top.len;
    }
};

/// Keeps the best `out.len` hits, sorted best first.
pub const TopK = struct {
    out: []Hit,
    len: usize = 0,

    pub fn offer(t: *TopK, id: u64, score: f32) void {
        if (t.len == t.out.len and !(score > t.out[t.len - 1].score)) return;
        var i = t.len;
        if (t.len < t.out.len) t.len += 1 else i -= 1;
        // Shift worse hits down; equal scores stay ahead (earlier id wins ties).
        while (i > 0 and t.out[i - 1].score < score) : (i -= 1) t.out[i] = t.out[i - 1];
        t.out[i] = .{ .id = id, .score = score };
    }
};

const Quantised = struct { scale: f32, qnorm: f32 };

/// Symmetric per-vector quantisation to [-127, 127].
fn quantise(vec: []const f32, out: []u8) Quantised {
    var maxabs: f32 = 0;
    for (vec) |x| maxabs = @max(maxabs, @abs(x));
    if (maxabs == 0) {
        @memset(out[0..vec.len], 0);
        return .{ .scale = 0, .qnorm = 0 };
    }
    const scale = maxabs / 127.0;
    var sq: i64 = 0;
    for (vec, 0..) |x, i| {
        const q: i8 = @intFromFloat(std.math.clamp(@round(x / scale), -127, 127));
        out[i] = @bitCast(q);
        sq += @as(i64, q) * q;
    }
    return .{ .scale = scale, .qnorm = @sqrt(@as(f32, @floatFromInt(sq))) };
}

fn norm(v: []const f32) f32 {
    var s: f32 = 0;
    for (v) |x| s += x * x;
    return @sqrt(s);
}

const lanes = 16;

/// Dot product of `a` with the little-endian f32 array in `b`.
pub fn dotF32(a: []const f32, b: []const u8) f32 {
    const V = @Vector(lanes, f32);
    var acc: V = @splat(0);
    var i: usize = 0;
    if (little) {
        while (i + lanes <= a.len) : (i += lanes) {
            const va: V = a[i..][0..lanes].*;
            const pb: *align(1) const [lanes]f32 = @ptrCast(b[4 * i ..].ptr);
            const vb: V = pb.*;
            acc += va * vb;
        }
    }
    var s = @reduce(.Add, acc);
    while (i < a.len) : (i += 1) s += a[i] * @as(f32, @bitCast(std.mem.readInt(u32, b[4 * i ..][0..4], .little)));
    return s;
}

/// Dot product of two i8 vectors (as bytes), accumulated exactly in i32.
pub fn dotI8(a: []const u8, b: []const u8) i32 {
    const n = 32;
    var acc: @Vector(n, i32) = @splat(0);
    var i: usize = 0;
    while (i + n <= a.len) : (i += n) {
        const va: @Vector(n, i8) = @bitCast(a[i..][0..n].*);
        const vb: @Vector(n, i8) = @bitCast(b[i..][0..n].*);
        const wa: @Vector(n, i16) = va;
        const wb: @Vector(n, i16) = vb;
        const prod: @Vector(n, i32) = wa * wb;
        acc += prod;
    }
    var s: i32 = @reduce(.Add, acc);
    while (i < a.len) : (i += 1) s += @as(i32, @as(i8, @bitCast(a[i]))) * @as(i8, @bitCast(b[i]));
    return s;
}

// ---- tests --------------------------------------------------------------------------

const MemStorage = @import("storage.zig").MemStorage;

test "vector: SIMD dot products equal the scalar definition" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var a: [100]f32 = undefined;
    var b: [100]f32 = undefined;
    var bb: [400]u8 = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = r.float(f32) * 2 - 1;
        y.* = r.float(f32) * 2 - 1;
        std.mem.writeInt(u32, bb[4 * i ..][0..4], @bitCast(y.*), .little);
    }
    var want: f64 = 0;
    for (a, b) |x, y| want += @as(f64, x) * y;
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(want)), dotF32(&a, &bb), 1e-4);

    var qa: [77]u8 = undefined;
    var qb: [77]u8 = undefined;
    r.bytes(&qa);
    r.bytes(&qb);
    var wi: i32 = 0;
    for (qa, qb) |x, y| wi += @as(i32, @as(i8, @bitCast(x))) * @as(i8, @bitCast(y));
    try std.testing.expectEqual(wi, dotI8(&qa, &qb));
}

test "vector: exact search ranks by cosine and dot, transactional" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const d = try db.Db.open(a, mem.storage(), .{});
    defer d.close();
    var w = try d.beginWrite();
    const ix = try Index.create(&w, "emb", 4, .f32);
    try ix.add(&w, 1, &.{ 1, 0, 0, 0 });
    try ix.add(&w, 2, &.{ 0.9, 0.1, 0, 0 });
    try ix.add(&w, 3, &.{ 0, 1, 0, 0 });
    try ix.add(&w, 4, &.{ -1, 0, 0, 0 });
    try ix.add(&w, 5, &.{ 10, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 5), try ix.count(&w));
    try w.commit();

    var r = try d.beginRead();
    defer r.end();
    const rx = (try Index.open(&r, "emb")).?;
    var hits: [3]Hit = undefined;
    const n = try rx.search(&r, &.{ 1, 0, 0, 0 }, .cosine, &hits);
    try std.testing.expectEqual(@as(usize, 3), n);
    // 1 and 5 are both cosine 1: the smaller id first.
    try std.testing.expectEqual(@as(u64, 1), hits[0].id);
    try std.testing.expectEqual(@as(u64, 5), hits[1].id);
    try std.testing.expectEqual(@as(u64, 2), hits[2].id);
    try std.testing.expectApproxEqAbs(@as(f32, 1), hits[0].score, 1e-6);
    const m = try rx.search(&r, &.{ 1, 0, 0, 0 }, .dot, &hits);
    try std.testing.expectEqual(@as(usize, 3), m);
    try std.testing.expectEqual(@as(u64, 5), hits[0].id);
    try std.testing.expectApproxEqAbs(@as(f32, 10), hits[0].score, 1e-6);

    // An aborted transaction leaves the index as it was.
    var w2 = try d.beginWrite();
    _ = try ix.remove(&w2, 5);
    w2.abort();
    var r2 = try d.beginRead();
    defer r2.end();
    try std.testing.expectEqual(@as(u64, 5), try rx.count(&r2));
}

test "vector: i8 quantised search agrees with f32 on the best match" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const d = try db.Db.open(a, mem.storage(), .{});
    defer d.close();
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var w = try d.beginWrite();
    const fx = try Index.create(&w, "f", 64, .f32);
    const qx = try Index.create(&w, "q", 64, .i8);
    var vecs: [200][64]f32 = undefined;
    for (&vecs, 0..) |*v, id| {
        for (v) |*x| x.* = r.floatNorm(f32);
        try fx.add(&w, id, v);
        try qx.add(&w, id, v);
    }
    try w.commit();
    var rt = try d.beginRead();
    defer rt.end();
    var agree: usize = 0;
    var t: usize = 0;
    while (t < 20) : (t += 1) {
        var q = vecs[t * 7];
        for (&q) |*x| x.* += 0.1 * r.floatNorm(f32);
        var h1: [1]Hit = undefined;
        var h2: [1]Hit = undefined;
        _ = try fx.search(&rt, &q, .cosine, &h1);
        _ = try qx.search(&rt, &q, .cosine, &h2);
        if (h1[0].id == h2[0].id) agree += 1;
        try std.testing.expectApproxEqAbs(h1[0].score, h2[0].score, 0.02);
    }
    try std.testing.expect(agree >= 19);
    var back: [64]f32 = undefined;
    try std.testing.expect(try qx.get(&rt, 3, &back));
    for (back, vecs[3]) |x, y| try std.testing.expectApproxEqAbs(y, x, 0.05);
}
