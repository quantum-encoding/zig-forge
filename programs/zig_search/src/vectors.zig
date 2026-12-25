//! A vector for each document, in a `zig_db.vector.Index` under the document's number: written in
//! the same transaction as the words and deleted with the document.
//!
//! zig_db's graph finds the nearest by angle. For the dot product of vectors that differ in length,
//! each is stored with one more coordinate, sqrt(max_norm² - |x|²), which makes all of them equally
//! long; the query gets a 0 there. The dot product stays what it was, and its order is that of the
//! angles (Bachrach et al., RecSys 2014).
const std = @import("std");
const zdb = @import("zig_db");
const index = @import("index.zig");
const codec = @import("codec.zig");
const search = @import("search.zig");
const inner = zdb.vector;
const Hit = search.Hit;

pub const Error = index.Error || inner.Error || error{
    InvalidVectorConfig,
    /// The index was not made for vectors.
    NoVectors,
    /// Longer than `Config.max_norm`.
    VectorTooLong,
    /// A graph needs cosine, or `Config.max_norm`.
    GraphUnsupported,
};

pub const Kind = inner.Kind;
pub const Metric = inner.Metric;
pub const Graph = zdb.AnnParams;
pub const max_dim = inner.max_dim - 1;
/// The length of the longest vector.
pub const longest = 1e18;

pub const Config = struct {
    dim: u32,
    /// `.i8` takes a quarter of the space and rounds each coordinate to a 127th of the largest.
    kind: Kind = .f32,
    metric: Metric = .cosine,
    /// The longest vector there will be. Needed for a graph with `.dot`, which then takes `.f32` only.
    max_norm: ?f32 = null,

    fn valid(c: Config) bool {
        if (c.dim == 0 or c.dim > max_dim) return false;
        const m = c.max_norm orelse return true;
        return c.metric == .dot and c.kind == .f32 and m > 0 and m <= longest;
    }
};

pub const Options = struct {
    /// Compare with every vector, also when there is a graph.
    exact: bool = false,
    /// Candidates the graph search keeps. More is slower and misses less.
    ef: u32 = 128,
};

pub const Vectors = struct {
    config: Config,
    at: inner.Index,

    const prefix = "zig_search/";

    fn innerName(buf: *[prefix.len + index.max_name]u8, ix: *const index.Index) []const u8 {
        return std.fmt.bufPrint(buf, prefix ++ "{s}", .{ix.name()}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest name
    }

    /// Open the vectors of `ix`, making room for them if there is none.
    pub fn create(ix: *const index.Index, txn: *zdb.Txn, config: Config) Error!Vectors {
        if (!config.valid()) return error.InvalidVectorConfig;
        if (try open(ix, txn)) |old| return if (std.meta.eql(old.config, config)) old else error.ConfigMismatch;
        try txn.checkWrite();
        errdefer txn.failed = true;
        var nb: [prefix.len + index.max_name]u8 = undefined;
        const v: Vectors = .{ .config = config, .at = try inner.Index.create(txn, innerName(&nb, ix), config.dim + @intFromBool(config.max_norm != null), config.kind) };
        var b: [16]u8 = undefined;
        b[0] = @intFromEnum(config.kind);
        b[1] = @intFromBool(config.metric == .dot);
        std.mem.writeInt(u32, b[2..6], @bitCast(config.max_norm orelse 0), .little);
        const n = 6 + codec.putVarint(b[6..], config.dim);
        var kb: index.KeyBuf = undefined;
        try txn.putRaw(ix.recordKey(&kb, .vectors, ""), b[0..n]);
        return v;
    }

    /// Null when the index keeps no vectors.
    pub fn open(ix: *const index.Index, txn: *zdb.Txn) Error!?Vectors {
        var kb: index.KeyBuf = undefined;
        var r: codec.Reader = .{ .bytes = (try txn.getRaw(ix.recordKey(&kb, .vectors, ""))) orelse return null };
        const kind = std.enums.fromInt(Kind, try r.byte()) orelse return error.Corrupt;
        const dot = try r.byte();
        const norm: f32 = @bitCast(std.mem.readInt(u32, (try r.slice(4))[0..4], .little));
        const config: Config = .{ .kind = kind, .metric = if (dot == 1) .dot else .cosine, .max_norm = if (norm == 0) null else norm, .dim = try r.varint(u32) };
        if (!r.done() or dot > 1 or !config.valid()) return error.Corrupt;
        var nb: [prefix.len + index.max_name]u8 = undefined;
        const at = (try inner.Index.open(txn, innerName(&nb, ix))) orelse return error.Corrupt;
        if (at.kind != kind or at.dim != config.dim + @intFromBool(config.max_norm != null)) return error.Corrupt;
        return .{ .config = config, .at = at };
    }

    /// The squared length of a vector that can be stored or searched for: short enough that no
    /// product of two leaves the range of f32.
    fn squared(v: *const Vectors, x: []const f32) Error!f64 {
        if (x.len != v.config.dim) return error.DimensionMismatch;
        var sum: f64 = 0;
        for (x) |c| sum += @as(f64, c) * c;
        return if (sum <= longest * longest) sum else error.InvalidVector;
    }

    pub fn count(v: *const Vectors, txn: *zdb.Txn) Error!u64 {
        return v.at.count(txn);
    }

    /// Give document `doc` a vector, in place of the one it has. `Writer.setVector` finds the document.
    pub fn set(v: *const Vectors, txn: *zdb.Txn, gpa: std.mem.Allocator, doc: u32, x: []const f32) Error!void {
        const sum = try v.squared(x);
        const m = v.config.max_norm orelse return v.at.add(txn, doc, x);
        const most = @as(f64, m) * m;
        // A vector scaled to the longest length may come out a rounding error longer.
        if (sum > most * (1 + 1e-6)) return error.VectorTooLong;
        const y = try gpa.alloc(f32, x.len + 1);
        defer gpa.free(y);
        @memcpy(y[0..x.len], x);
        y[x.len] = @floatCast(@sqrt(@max(0, most - sum)));
        return v.at.add(txn, doc, y);
    }

    /// False if the document has none.
    pub fn remove(v: *const Vectors, txn: *zdb.Txn, doc: u32) Error!bool {
        return v.at.remove(txn, doc);
    }

    /// The vector of `doc` in `out`, as stored: rounded if `.i8`. False if it has none.
    pub fn get(v: *const Vectors, txn: *zdb.Txn, gpa: std.mem.Allocator, doc: u32, out: []f32) Error!bool {
        if (out.len != v.config.dim) return error.DimensionMismatch;
        if (v.config.max_norm == null) return v.at.get(txn, doc, out);
        const y = try gpa.alloc(f32, out.len + 1);
        defer gpa.free(y);
        if (!try v.at.get(txn, doc, y)) return false;
        @memcpy(out, y[0..out.len]);
        return true;
    }

    /// Build a graph over the vectors here now and keep it up to date. Faster after adding many
    /// vectors than before.
    pub fn enableGraph(v: *const Vectors, txn: *zdb.Txn, p: Graph) Error!void {
        if (v.config.metric == .dot and v.config.max_norm == null) return error.GraphUnsupported;
        return v.at.enableAnn(txn, p);
    }

    pub fn disableGraph(v: *const Vectors, txn: *zdb.Txn) Error!void {
        return v.at.disableAnn(txn);
    }

    pub fn graph(v: *const Vectors, txn: *zdb.Txn) Error!?Graph {
        return v.at.annParams(txn);
    }

    /// The best `out.len` documents for `q`, best first, equal scores in order of number; returns
    /// how many there are. With a graph some of the best may be missing; scores are exact.
    pub fn top(v: *const Vectors, txn: *zdb.Txn, gpa: std.mem.Allocator, q: []const f32, options: Options, out: []Hit) Error!usize {
        _ = try v.squared(q);
        const hits = try gpa.alloc(inner.Hit, out.len);
        defer gpa.free(hits);
        const long = if (v.config.max_norm != null) try gpa.alloc(f32, q.len + 1) else null;
        defer if (long) |l| gpa.free(l);
        if (long) |l| {
            @memcpy(l[0..q.len], q);
            l[q.len] = 0;
        }
        const x = long orelse q;
        const by_graph = !options.exact and (try v.graph(txn)) != null;
        if (by_graph and v.config.metric == .dot and v.config.max_norm == null) return error.Corrupt;
        const n = if (by_graph) try v.at.searchAnn(txn, x, options.ef, hits) else try v.at.search(txn, x, v.config.metric, hits);
        for (hits[0..n], out[0..n]) |h, *o| {
            const doc = std.math.cast(u32, h.id) orelse return error.Corrupt;
            o.* = .{ .doc = doc, .score = h.score };
            if (by_graph and v.config.metric == .dot) {
                var kb: inner.KeyBuf = undefined;
                const stored = (try txn.getRaw(inner.vectorKey(&kb, v.at.name(), h.id))) orelse return error.Corrupt;
                if (stored.len != 4 + 4 * x.len) return error.Corrupt;
                o.score = inner.dotF32(x, stored[4..]);
            }
            // Damaged vectors may hold any bits.
            if (std.math.isNan(o.score)) return error.Corrupt;
        }
        if (by_graph) std.sort.pdq(Hit, out[0..n], {}, search.better);
        return n;
    }

    /// Every vector belongs to a document, and the graph to the vectors. Returns how many there are.
    pub fn check(v: *const Vectors, ix: *const index.Index, txn: *zdb.Txn) Error!u64 {
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(txn.allocator());
        try v.at.collect(txn, .vectors, &ids);
        if (ids.items.len != try v.count(txn)) return error.Corrupt;
        for (ids.items) |id| {
            const doc = std.math.cast(u32, id) orelse return error.Corrupt;
            if (!try ix.has(txn, doc)) return error.Corrupt;
        }
        if (try v.graph(txn) != null) _ = try v.at.checkAnn(txn);
        return ids.items.len;
    }
};
