//! Approximate nearest-neighbour search beside the exact scan (SPEC §14): an HNSW graph
//! (Malkov and Yashunin, arXiv:1603.09320) over the vectors of a `vector.Index`, stored in
//! the B+tree, so it commits, rolls back and recovers with the vectors themselves.
//!
//! One `Graph` serves one operation: it loads the nodes it touches, changes them in memory
//! and writes the changed ones back at the end.

const std = @import("std");
const db = @import("db.zig");
const Txn = db.Txn;
const vector = @import("vector.zig");
const Index = vector.Index;
const Error = vector.Error;
const Hit = vector.Hit;
const mutation = @import("mutation.zig");

pub const max_layer = 15;

pub const Params = struct {
    /// Links per node on the upper layers; twice that on the bottom one. 2..32.
    m: u8 = 16,
    /// Candidates considered when linking a new vector. More: slower to build, better graph.
    ef_construction: u16 = 128,

    pub fn valid(p: Params) bool {
        return p.m >= 2 and p.m <= 32 and p.ef_construction >= p.m and p.ef_construction <= 4096;
    }
};

/// The graph's part of the index configuration record.
pub const Config = struct {
    params: Params,
    /// Where every search starts; null in an empty graph.
    entry: ?Entry = null,

    pub const Entry = struct { id: u64, level: u8 };
    pub const size = 13;
    const version = 1;
    const no_entry = 0xff;

    pub fn encode(c: Config, out: *[size]u8) void {
        out[0] = version;
        out[1] = c.params.m;
        std.mem.writeInt(u16, out[2..4], c.params.ef_construction, .little);
        out[4] = if (c.entry) |e| e.level else no_entry;
        std.mem.writeInt(u64, out[5..13], if (c.entry) |e| e.id else 0, .little);
    }

    pub fn decode(b: *const [size]u8) error{Corrupt}!Config {
        const p: Params = .{ .m = b[1], .ef_construction = std.mem.readInt(u16, b[2..4], .little) };
        if (b[0] != version or !p.valid()) return error.Corrupt;
        if (b[4] == no_entry) return .{ .params = p };
        if (b[4] > max_layer) return error.Corrupt;
        return .{ .params = p, .entry = .{ .id = std.mem.readInt(u64, b[5..13], .little), .level = b[4] } };
    }
};

const Links = std.ArrayList(u64);

const Node = struct {
    id: u64,
    /// The stored encoding of the vector.
    vec: []const u8,
    /// Loaded when first needed.
    links: ?[]Links = null,
    dirty: bool = false,
    /// The last layer search that reached this node.
    seen: u32 = 0,

    fn level(n: *const Node) usize {
        return n.links.?.len - 1;
    }
};

const Cand = struct {
    node: *Node,
    score: f32,
    expanded: bool = false,

    /// The exact scan's order: higher score first, then the smaller id.
    fn before(a: Cand, b: Cand) bool {
        return a.score > b.score or (a.score == b.score and a.node.id < b.node.id);
    }
};

/// The best `cap` candidates, best first.
const Pool = struct {
    items: std.ArrayList(Cand) = .empty,
    cap: usize,

    /// False if `c` is worse than everything a full pool holds.
    fn offer(p: *Pool, a: std.mem.Allocator, c: Cand) !bool {
        const it = p.items.items;
        if (it.len >= p.cap and !c.before(it[it.len - 1])) return false;
        var lo: usize = 0;
        var hi: usize = it.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (it[mid].before(c)) lo = mid + 1 else hi = mid;
        }
        if (it.len >= p.cap) _ = p.items.pop();
        try p.items.insert(a, lo, c);
        return true;
    }
};

/// Open addressing from id to node; nodes are never removed during one operation.
const Map = struct {
    slots: []?*Node = &.{},
    used: usize = 0,

    fn hash(id: u64) u64 {
        return mix(id);
    }

    fn get(m: *const Map, id: u64) ?*Node {
        if (m.slots.len == 0) return null;
        var i = hash(id) & (m.slots.len - 1);
        while (m.slots[@intCast(i)]) |n| : (i = (i + 1) & (m.slots.len - 1)) if (n.id == id) return n;
        return null;
    }

    fn put(m: *Map, a: std.mem.Allocator, n: *Node) !void {
        if (m.used * 4 >= m.slots.len * 3) {
            const old = m.slots;
            m.slots = try a.alloc(?*Node, @max(256, old.len * 2));
            @memset(m.slots, null);
            for (old) |x| if (x) |o| m.place(o);
        }
        m.place(n);
        m.used += 1;
    }

    fn place(m: *Map, n: *Node) void {
        var i = hash(n.id) & (m.slots.len - 1);
        while (m.slots[@intCast(i)] != null) i = (i + 1) & (m.slots.len - 1);
        m.slots[@intCast(i)] = n;
    }
};

/// splitmix64's finaliser.
fn mix(x: u64) u64 {
    var z = x +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

/// The layer a vector reaches: geometric with ratio 1/m, fixed by its id, so the same
/// inserts always build the same graph.
fn levelOf(id: u64, m: u8) usize {
    var h = mix(id ^ 0xA5A5_5A5A_C3C3_3C3C);
    var l: usize = 0;
    while (l < max_layer and h % m == 0) : (l += 1) h = mix(h);
    return l;
}

pub const Graph = struct {
    ix: *const Index,
    txn: *Txn,
    arena: std.heap.ArenaAllocator,
    cfg: Config,
    cfg_dirty: bool = false,
    map: Map = .{},
    round: u32 = 0,
    pool: Pool = .{ .cap = 1 },
    /// The node being inserted: a link left from an earlier vector of the same id must not
    /// make it its own neighbour.
    inserting: ?*Node = null,
    /// Vectors compared, for benchmarks.
    compared: u64 = 0,

    pub fn init(ix: *const Index, txn: *Txn, cfg: Config) Graph {
        return .{ .ix = ix, .txn = txn, .cfg = cfg, .arena = .init(txn.allocator()) };
    }

    pub fn deinit(g: *Graph) void {
        g.arena.deinit();
    }

    /// Drop every loaded node (after `flush`), to bound memory in a long build.
    pub fn reset(g: *Graph) void {
        _ = g.arena.reset(.retain_capacity);
        g.map = .{};
        g.pool = .{ .cap = 1 };
        g.round = 0;
    }

    pub fn memory(g: *const Graph) usize {
        return g.arena.queryCapacity();
    }

    fn a(g: *Graph) std.mem.Allocator {
        return g.arena.allocator();
    }

    fn maxLinks(g: *const Graph, layer: usize) usize {
        return if (layer == 0) 2 * @as(usize, g.cfg.params.m) else g.cfg.params.m;
    }

    // ---- nodes --------------------------------------------------------------------------

    /// The node, or null if its vector is gone: links to removed ids are left behind and
    /// skipped here.
    fn load(g: *Graph, id: u64) Error!?*Node {
        if (g.map.get(id)) |n| return n;
        const v = (try g.ix.rawVector(g.txn, id)) orelse return null;
        const n = try g.a().create(Node);
        n.* = .{ .id = id, .vec = try g.a().dupe(u8, v) };
        try g.map.put(g.a(), n);
        return n;
    }

    fn links(g: *Graph, n: *Node) Error![]Links {
        if (n.links) |l| return l;
        var kb: vector.KeyBuf = undefined;
        const v = (try g.txn.getRaw(vector.nodeKey(&kb, g.ix.name(), n.id))) orelse return error.Corrupt;
        if (v.len == 0 or v[0] > max_layer) return error.Corrupt;
        const layers = try g.a().alloc(Links, @as(usize, v[0]) + 1);
        var off: usize = 1;
        for (layers, 0..) |*l, layer| {
            l.* = .empty;
            if (off >= v.len) return error.Corrupt;
            const count: usize = v[off];
            off += 1;
            if (count > g.maxLinks(layer) or v.len - off < 8 * count) return error.Corrupt;
            try l.ensureTotalCapacity(g.a(), g.maxLinks(layer) + 1);
            for (0..count) |i| try l.append(g.a(), std.mem.readInt(u64, v[off + 8 * i ..][0..8], .little));
            off += 8 * count;
        }
        if (off != v.len) return error.Corrupt;
        n.links = layers;
        return layers;
    }

    /// Write back what changed.
    pub fn flush(g: *Graph) Error!void {
        var buf: [1 + (max_layer + 2) * (1 + 8 * 32)]u8 = undefined;
        for (g.map.slots) |slot| {
            const n = slot orelse continue;
            if (!n.dirty) continue;
            const ls = n.links.?;
            buf[0] = @intCast(ls.len - 1);
            var off: usize = 1;
            for (ls) |l| {
                buf[off] = @intCast(l.items.len);
                off += 1;
                for (l.items) |id| {
                    std.mem.writeInt(u64, buf[off..][0..8], id, .little);
                    off += 8;
                }
            }
            var kb: vector.KeyBuf = undefined;
            try g.txn.putRaw(vector.nodeKey(&kb, g.ix.name(), n.id), buf[0..off]);
            n.dirty = false;
        }
        if (g.cfg_dirty) try g.ix.setAnn(g.txn, g.cfg);
        g.cfg_dirty = false;
    }

    // ---- search ---------------------------------------------------------------------------

    fn score(g: *Graph, x: []const u8, y: []const u8) f32 {
        g.compared += 1;
        const s = g.ix.cosineEncoded(x, y);
        // A vector written by a hostile file may hold NaNs, which order against nothing.
        return if (std.math.isNan(s)) -std.math.inf(f32) else s;
    }

    /// Best-first search of one layer from the nodes in `pool`, which ends up with the best
    /// `ef` found. Every node is expanded at most once.
    fn searchLayer(g: *Graph, q: []const u8, layer: usize, ef: usize) Error!void {
        g.round += 1;
        g.pool.cap = ef;
        if (g.pool.items.items.len > ef) g.pool.items.shrinkRetainingCapacity(ef);
        for (g.pool.items.items) |*c| {
            c.expanded = false;
            c.node.seen = g.round;
        }
        var i: usize = 0;
        while (i < g.pool.items.items.len) {
            const c = &g.pool.items.items[i];
            if (c.expanded) {
                i += 1;
                continue;
            }
            c.expanded = true;
            const ls = try g.links(c.node);
            if (layer >= ls.len) continue;
            var next = i + 1;
            for (ls[layer].items) |id| {
                const n = (try g.load(id)) orelse continue;
                if (n.seen == g.round or n == g.inserting) continue;
                n.seen = g.round;
                // An id removed and added again may have come back on fewer layers.
                if (layer > 0 and (try g.links(n)).len <= layer) continue;
                const cand: Cand = .{ .node = n, .score = g.score(q, n.vec) };
                if (try g.pool.offer(g.a(), cand)) next = @min(next, g.position(cand));
            }
            i = next;
        }
    }

    fn position(g: *const Graph, c: Cand) usize {
        for (g.pool.items.items, 0..) |x, i| if (x.node == c.node) return i;
        return g.pool.items.items.len;
    }

    /// Fill the pool with the nearest node of the layer above `layer`. False: empty graph.
    fn descend(g: *Graph, q: []const u8, layer: usize) Error!bool {
        const e = g.cfg.entry orelse return false;
        const n = (try g.load(e.id)) orelse return error.Corrupt;
        g.pool.items.clearRetainingCapacity();
        g.pool.cap = 1;
        _ = try g.pool.offer(g.a(), .{ .node = n, .score = g.score(q, n.vec) });
        var l = (try g.links(n)).len;
        if (l != @as(usize, e.level) + 1) return error.Corrupt;
        while (l > layer + 1) {
            l -= 1;
            try g.searchLayer(q, l, 1);
        }
        return true;
    }

    /// Up to `out.len` near neighbours of the encoded vector `q`, best first. `ef` is how
    /// many candidates the bottom layer keeps: more is slower and finds more.
    pub fn search(g: *Graph, q: []const u8, ef: usize, out: []Hit) Error!usize {
        if (!try g.descend(q, 0)) return 0;
        try g.searchLayer(q, 0, @max(ef, out.len));
        const n = @min(out.len, g.pool.items.items.len);
        for (out[0..n], g.pool.items.items[0..n]) |*h, c| h.* = .{ .id = c.node.id, .score = c.score };
        return n;
    }

    // ---- changes ----------------------------------------------------------------------------

    /// The paper's heuristic (Algorithm 4): take a candidate only if it is nearer to the
    /// base than to everything taken so far, then fill up with the best of the rest.
    /// `cands` is sorted best first.
    fn select(g: *Graph, cands: []const Cand, want: usize, out: *Links) Error!void {
        out.clearRetainingCapacity();
        var taken: [2 * 32]*Node = undefined;
        var n: usize = 0;
        for (cands) |c| {
            if (n == want) break;
            const near = for (taken[0..n]) |t| {
                if (g.score(c.node.vec, t.vec) > c.score) break true;
            } else false;
            if (near) continue;
            taken[n] = c.node;
            n += 1;
        }
        for (cands) |c| {
            if (n == want) break;
            if (std.mem.indexOfScalar(*Node, taken[0..n], c.node) != null) continue;
            taken[n] = c.node;
            n += 1;
        }
        for (taken[0..n]) |t| try out.append(g.a(), t.id);
    }

    /// Choose `n`'s links on `layer` again from `ids` (duplicates and `n` itself ignored).
    fn relink(g: *Graph, n: *Node, layer: usize, ids: []const u64) Error!void {
        var p: Pool = .{ .cap = ids.len };
        g.round += 1;
        n.seen = g.round;
        for (ids) |id| {
            const x = (try g.load(id)) orelse continue;
            if (x.seen == g.round) continue;
            x.seen = g.round;
            if ((try g.links(x)).len <= layer) continue;
            _ = try p.offer(g.a(), .{ .node = x, .score = g.score(n.vec, x.vec) });
        }
        const ls = try g.links(n);
        try g.select(p.items.items, g.maxLinks(layer), &ls[layer]);
        n.dirty = true;
    }

    /// Link the vector stored for `id`, which must not be in the graph yet.
    pub fn insert(g: *Graph, id: u64) Error!void {
        const n = (try g.load(id)) orelse return error.Corrupt;
        const level = levelOf(id, g.cfg.params.m);
        const ls = try g.a().alloc(Links, level + 1);
        for (ls, 0..) |*l, layer| {
            l.* = .empty;
            try l.ensureTotalCapacity(g.a(), g.maxLinks(layer) + 1);
        }
        n.links = ls;
        n.dirty = true;
        g.inserting = n;
        defer g.inserting = null;

        if (try g.descend(n.vec, level)) {
            const top = @min(level, g.cfg.entry.?.level);
            var layer = top + 1;
            while (layer > 0) {
                layer -= 1;
                try g.searchLayer(n.vec, layer, g.cfg.params.ef_construction);
                try g.select(g.pool.items.items, g.cfg.params.m, &ls[layer]);
                if (mutation.is(.ann_no_backlinks)) continue;
                for (ls[layer].items) |nb_id| {
                    const nb = (try g.load(nb_id)).?;
                    const back = &(try g.links(nb))[layer];
                    if (std.mem.indexOfScalar(u64, back.items, id) != null) continue;
                    try back.append(g.a(), id);
                    nb.dirty = true;
                    if (back.items.len > g.maxLinks(layer)) try g.relink(nb, layer, try g.a().dupe(u64, back.items));
                }
            }
        }
        if (g.cfg.entry == null or level > g.cfg.entry.?.level) {
            g.cfg.entry = .{ .id = id, .level = @intCast(level) };
            g.cfg_dirty = true;
        }
    }

    /// Unlink `id`, whose vector is about to be deleted or replaced, and join up the
    /// neighbours it held together. Use the graph no further than `flush` afterwards.
    pub fn remove(g: *Graph, id: u64) Error!void {
        const n = (try g.load(id)) orelse return error.Corrupt;
        const ls = try g.links(n);
        if (!mutation.is(.ann_keep_links)) for (ls, 0..) |l, layer| {
            for (l.items) |nb_id| {
                const nb = (try g.load(nb_id)) orelse continue;
                const nls = try g.links(nb);
                if (nls.len <= layer) continue;
                const at = std.mem.indexOfScalar(u64, nls[layer].items, id) orelse continue;
                _ = nls[layer].swapRemove(at);
                var ids: std.ArrayList(u64) = .empty;
                try ids.appendSlice(g.a(), nls[layer].items);
                for (l.items) |other| if (other != nb_id) try ids.append(g.a(), other);
                try g.relink(nb, layer, ids.items);
            }
        };
        const entry = g.cfg.entry orelse return error.Corrupt;
        if (entry.id == id) try g.replaceEntry(n);
        n.dirty = false;
        var kb: vector.KeyBuf = undefined;
        if (!try g.txn.deleteRaw(vector.nodeKey(&kb, g.ix.name(), id))) return error.Corrupt;
    }

    /// The highest neighbour of the old entry, or, if it had none, any other node.
    fn replaceEntry(g: *Graph, old: *Node) Error!void {
        g.cfg.entry = null;
        g.cfg_dirty = true;
        for (old.links.?) |l| for (l.items) |id| try g.offerEntry(id, old.id);
        if (g.cfg.entry != null) return;
        var kb: vector.KeyBuf = undefined;
        const prefix = vector.nodePrefix(&kb, g.ix.name());
        var cur = g.txn.cursorRaw();
        defer cur.deinit();
        var e = try cur.seek(prefix);
        while (e) |kv| : (e = try cur.next()) {
            if (kv.key.len != prefix.len + 8 or !std.mem.startsWith(u8, kv.key, prefix)) return;
            try g.offerEntry(std.mem.readInt(u64, kv.key[prefix.len..][0..8], .big), old.id);
            if (g.cfg.entry != null) return;
        }
    }

    // ---- checking ---------------------------------------------------------------------------

    pub const Shape = struct {
        nodes: u64 = 0,
        links: u64 = 0,
        /// Links to vectors that are gone.
        dangling: u64 = 0,
        /// Nodes a bottom-layer walk from the entry point reaches.
        reachable: u64 = 0,
    };

    /// Read the whole graph and check it against the vectors: one node per vector and the
    /// reverse, no node linked to itself or twice to another, an entry point that exists.
    /// `error.Corrupt` if any of it is wrong.
    pub fn check(g: *Graph) Error!Shape {
        var s: Shape = .{};
        const al = g.a();
        var vecs: std.ArrayList(u64) = .empty;
        var nodes: std.ArrayList(u64) = .empty;
        // `collect` appends with the transaction's allocator.
        defer vecs.deinit(g.txn.allocator());
        defer nodes.deinit(g.txn.allocator());
        try g.ix.collect(g.txn, .vectors, &vecs);
        try g.ix.collect(g.txn, .nodes, &nodes);
        if (!std.mem.eql(u64, vecs.items, nodes.items) or vecs.items.len != try g.ix.count(g.txn)) return error.Corrupt;
        s.nodes = nodes.items.len;
        for (nodes.items) |id| {
            const n = (try g.load(id)) orelse return error.Corrupt;
            for (try g.links(n)) |l| {
                g.round += 1;
                n.seen = g.round;
                for (l.items) |x| {
                    s.links += 1;
                    const o = (try g.load(x)) orelse {
                        s.dangling += 1;
                        continue;
                    };
                    if (o.seen == g.round) return error.Corrupt;
                    o.seen = g.round;
                }
            }
        }
        const e = g.cfg.entry orelse return if (s.nodes == 0) s else error.Corrupt;
        const first = (try g.load(e.id)) orelse return error.Corrupt;
        if ((try g.links(first)).len != @as(usize, e.level) + 1) return error.Corrupt;
        g.round += 1;
        first.seen = g.round;
        var queue: std.ArrayList(*Node) = .empty;
        try queue.append(al, first);
        while (s.reachable < queue.items.len) : (s.reachable += 1) {
            for ((try g.links(queue.items[@intCast(s.reachable)]))[0].items) |x| {
                const o = (try g.load(x)) orelse continue;
                if (o.seen == g.round) continue;
                o.seen = g.round;
                try queue.append(al, o);
            }
        }
        return s;
    }

    fn offerEntry(g: *Graph, id: u64, not: u64) Error!void {
        if (id == not) return;
        const x = (try g.load(id)) orelse return;
        _ = try g.links(x);
        if (g.cfg.entry == null or x.level() > g.cfg.entry.?.level) g.cfg.entry = .{ .id = id, .level = @intCast(x.level()) };
    }
};
