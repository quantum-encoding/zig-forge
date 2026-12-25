//! Full-text search: an inverted index in the B+tree with BM25 ranking, transactional
//! with everything else.
//!
//! Tokeniser (`Tokenizer`): UTF-8 in. A token is a maximal run of word characters:
//! ASCII letters and digits, and every non-ASCII code point except separators
//! (Latin-1 punctuation, General and Supplemental Punctuation, arrows through
//! dingbats, CJK and fullwidth punctuation, emoji, invalid UTF-8). Han ideographs
//! and kana are one token per character. Case folding: ASCII, Latin-1, Latin
//! Extended-A, Greek, Cyrillic. No stemming, no stop words, no diacritic stripping.
//! Tokens longer than 64 bytes keep their first 64 bytes (on a code point boundary).
//!
//! Layout (namespace 0x02): `02 | len | name | 00` → `docs u64 | tokens u64`;
//! `02 | len | name | 01 | term | 00 | doc u64 BE` → `tf u32 | doc length u32`;
//! `02 | len | name | 02 | doc u64 BE` → `length u32 | terms u32 | (len u8, term, tf u32)*`.
//!
//! Ranking: BM25, k1 = 1.2, b = 0.75, idf = ln(1 + (N - n + 0.5) / (n + 0.5)) (Lucene's);
//! a query matches documents containing any of its distinct terms.

const std = @import("std");
const db = @import("db.zig");
const Txn = db.Txn;
const vector = @import("vector.zig");
const sort = @import("sort.zig");

pub const Hit = vector.Hit;
pub const max_name = 64;
pub const max_token = 64;

pub const Error = db.Error || error{InvalidName};

pub const Idf = enum {
    /// ln(1 + (N - n + 0.5) / (n + 0.5)): Lucene, Elasticsearch, Tantivy. Never negative.
    lucene,
    /// ln((N - n + 0.5) / (n + 0.5)) floored at 1e-6: SQLite FTS5 (the external anchor).
    fts5,
};

pub const Params = struct {
    k1: f64 = 1.2,
    b: f64 = 0.75,
    idf: Idf = .lucene,
};

const sub_stats: u8 = 0;
const sub_post: u8 = 1;
const sub_doc: u8 = 2;
const key_cap = 3 + max_name + max_token + 1 + 8;

// ---- tokeniser ----------------------------------------------------------------------

const Class = enum { sep, word, single };

fn classify(cp: u21) Class {
    if (cp < 0x80) {
        return if ((cp >= '0' and cp <= '9') or (cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z')) .word else .sep;
    }
    return switch (cp) {
        0xAA, 0xB5, 0xBA => .word,
        0x80...0xA9, 0xAB...0xB4, 0xB6...0xB9, 0xBB...0xBF, 0xD7, 0xF7 => .sep,
        0x2000...0x206F, 0x2E00...0x2E7F, 0x2190...0x2BFF, 0x3000...0x303F => .sep,
        0xFE00...0xFE0F, 0xFE30...0xFE4F, 0xFFF0...0xFFFF => .sep,
        0xFF00...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => .sep,
        0x1F000...0x1FAFF => .sep,
        0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FFFF => .single,
        else => .word,
    };
}

fn fold(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x0100...0x012F, 0x0132...0x0137, 0x014A...0x0177 => cp | 1,
        0x0139...0x0148, 0x0179...0x017E => if (cp & 1 == 1) cp + 1 else cp,
        0x0178 => 0xFF,
        0x0391...0x03A1, 0x03A3...0x03AB => cp + 32,
        0x0410...0x042F => cp + 32,
        0x0400...0x040F => cp + 80,
        else => cp,
    };
}

const Decoded = struct { cp: u21, len: u3 };

/// One code point; invalid or truncated sequences decode as U+FFFD over one byte.
fn decode(s: []const u8, i: usize) Decoded {
    const bad: Decoded = .{ .cp = 0xFFFD, .len = 1 };
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const n: u3 = if (b0 & 0xE0 == 0xC0) 2 else if (b0 & 0xF0 == 0xE0) 3 else if (b0 & 0xF8 == 0xF0) 4 else return bad;
    if (i + n > s.len) return bad;
    var cp: u21 = switch (n) {
        2 => b0 & 0x1F,
        3 => b0 & 0x0F,
        else => b0 & 0x07,
    };
    var k: usize = 1;
    while (k < n) : (k += 1) {
        const c = s[i + k];
        if (c & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (c & 0x3F);
    }
    // Overlong forms, surrogates and out-of-range values are invalid.
    const min: u21 = switch (n) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return bad;
    return .{ .cp = cp, .len = n };
}

fn encode(cp: u21, out: []u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

pub const Tokenizer = struct {
    text: []const u8,
    i: usize = 0,
    buf: [max_token]u8 = undefined,

    pub fn init(text: []const u8) Tokenizer {
        return .{ .text = text };
    }

    /// The next folded token, valid until the next call.
    pub fn next(t: *Tokenizer) ?[]const u8 {
        // Skip separators.
        while (t.i < t.text.len) {
            const d = decode(t.text, t.i);
            if (classify(d.cp) != .sep) break;
            t.i += d.len;
        }
        if (t.i >= t.text.len) return null;
        var len: usize = 0;
        const first = decode(t.text, t.i);
        if (classify(first.cp) == .single) {
            t.i += first.len;
            len = encode(fold(first.cp), &t.buf);
            return t.buf[0..len];
        }
        while (t.i < t.text.len) {
            const d = decode(t.text, t.i);
            if (classify(d.cp) != .word) break;
            t.i += d.len;
            var tmp: [4]u8 = undefined;
            const n = encode(fold(d.cp), &tmp);
            if (len + n <= max_token) {
                @memcpy(t.buf[len..][0..n], tmp[0..n]);
                len += n;
            }
        }
        return t.buf[0..len];
    }
};

// ---- index --------------------------------------------------------------------------

fn prefixKey(buf: *[key_cap]u8, name: []const u8, sub: u8) []u8 {
    buf[0] = db.ns_text;
    buf[1] = @intCast(name.len);
    @memcpy(buf[2..][0..name.len], name);
    buf[2 + name.len] = sub;
    return buf[0 .. 3 + name.len];
}

fn postingPrefix(buf: *[key_cap]u8, name: []const u8, term: []const u8) []u8 {
    const p = prefixKey(buf, name, sub_post);
    @memcpy(buf[p.len..][0..term.len], term);
    buf[p.len + term.len] = 0;
    return buf[0 .. p.len + term.len + 1];
}

fn postingKey(buf: *[key_cap]u8, name: []const u8, term: []const u8, doc: u64) []u8 {
    const p = postingPrefix(buf, name, term);
    std.mem.writeInt(u64, buf[p.len..][0..8], doc, .big);
    return buf[0 .. p.len + 8];
}

fn docKey(buf: *[key_cap]u8, name: []const u8, doc: u64) []u8 {
    const p = prefixKey(buf, name, sub_doc);
    std.mem.writeInt(u64, buf[p.len..][0..8], doc, .big);
    return buf[0 .. p.len + 8];
}

const Stats = struct { docs: u64 = 0, tokens: u64 = 0 };

pub const Index = struct {
    name_buf: [max_name]u8 = undefined,
    name_len: usize = 0,
    params: Params = .{},

    pub fn init(n: []const u8) Error!Index {
        if (n.len == 0 or n.len > max_name) return error.InvalidName;
        var ix: Index = .{ .name_len = n.len };
        @memcpy(ix.name_buf[0..n.len], n);
        return ix;
    }

    pub fn name(self: *const Index) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn stats(self: *const Index, txn: *Txn) Error!Stats {
        var kb: [key_cap]u8 = undefined;
        const v = (try txn.getRaw(prefixKey(&kb, self.name(), sub_stats))) orelse return .{};
        if (v.len != 16) return error.Corrupt;
        return .{ .docs = std.mem.readInt(u64, v[0..8], .little), .tokens = std.mem.readInt(u64, v[8..16], .little) };
    }

    fn putStats(self: *const Index, txn: *Txn, s: Stats) Error!void {
        var kb: [key_cap]u8 = undefined;
        var v: [16]u8 = undefined;
        std.mem.writeInt(u64, v[0..8], s.docs, .little);
        std.mem.writeInt(u64, v[8..16], s.tokens, .little);
        try txn.putRaw(prefixKey(&kb, self.name(), sub_stats), &v);
    }

    pub fn docCount(self: *const Index, txn: *Txn) Error!u64 {
        return (try self.stats(txn)).docs;
    }

    /// Index `text` as document `doc`, replacing any earlier version of it.
    pub fn add(self: *const Index, txn: *Txn, doc: u64, text: []const u8) Error!void {
        try txn.checkWrite();
        // Postings, record and counts change together or not at all.
        errdefer txn.failed = true;
        _ = try self.remove(txn, doc);
        const a = txn.allocator();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        // Collect, sort and count: each distinct term once, with its frequency.
        var toks: std.ArrayList([]const u8) = .empty;
        var tok = Tokenizer.init(text);
        while (tok.next()) |t| try toks.append(aa, try aa.dupe(u8, t));
        sort.heapSort([]const u8, toks.items, {}, termLess);
        const length: u32 = @intCast(@min(toks.items.len, std.math.maxInt(u32)));

        var record: std.ArrayList(u8) = .empty;
        try record.appendNTimes(aa, 0, 8);
        var nterms: u32 = 0;
        var kb: [key_cap]u8 = undefined;
        var i: usize = 0;
        while (i < toks.items.len) {
            const term = toks.items[i];
            var j = i + 1;
            while (j < toks.items.len and std.mem.eql(u8, toks.items[j], term)) j += 1;
            const tf: u32 = @intCast(@min(j - i, std.math.maxInt(u32)));
            var pv: [8]u8 = undefined;
            std.mem.writeInt(u32, pv[0..4], tf, .little);
            std.mem.writeInt(u32, pv[4..8], length, .little);
            try txn.putRaw(postingKey(&kb, self.name(), term, doc), &pv);
            try record.append(aa, @intCast(term.len));
            try record.appendSlice(aa, term);
            try record.appendSlice(aa, pv[0..4]);
            nterms += 1;
            i = j;
        }
        std.mem.writeInt(u32, record.items[0..4], length, .little);
        std.mem.writeInt(u32, record.items[4..8], nterms, .little);
        try txn.putRaw(docKey(&kb, self.name(), doc), record.items);
        var s = try self.stats(txn);
        s.docs +|= 1;
        s.tokens +|= length;
        try self.putStats(txn, s);
    }

    /// Remove document `doc`; false if it was not indexed.
    pub fn remove(self: *const Index, txn: *Txn, doc: u64) Error!bool {
        try txn.checkWrite();
        var kb: [key_cap]u8 = undefined;
        const a = txn.allocator();
        const rec = try a.dupe(u8, (try txn.getRaw(docKey(&kb, self.name(), doc))) orelse return false);
        defer a.free(rec);
        errdefer txn.failed = true;
        if (rec.len < 8) return error.Corrupt;
        const length = std.mem.readInt(u32, rec[0..4], .little);
        const nterms = std.mem.readInt(u32, rec[4..8], .little);
        var i: usize = 8;
        var k: u32 = 0;
        while (k < nterms) : (k += 1) {
            if (i >= rec.len) return error.Corrupt;
            const tl = rec[i];
            if (tl > max_token or i + 1 + tl + 4 > rec.len) return error.Corrupt;
            const term = rec[i + 1 ..][0..tl];
            if (!try txn.deleteRaw(postingKey(&kb, self.name(), term, doc))) return error.Corrupt;
            i += 1 + tl + 4;
        }
        _ = try txn.deleteRaw(docKey(&kb, self.name(), doc));
        var s = try self.stats(txn);
        if (s.docs == 0 or s.tokens < length) return error.Corrupt;
        s.docs -= 1;
        s.tokens -= length;
        try self.putStats(txn, s);
        return true;
    }

    /// The best `out.len` documents for `query`, best first; returns how many.
    pub fn search(self: *const Index, txn: *Txn, query: []const u8, out: []Hit) Error!usize {
        if (out.len == 0) return 0;
        const s = try self.stats(txn);
        if (s.docs == 0) return 0;
        const a = txn.allocator();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();

        var terms: std.ArrayList([]const u8) = .empty;
        var tok = Tokenizer.init(query);
        while (tok.next()) |t| try terms.append(aa, try aa.dupe(u8, t));
        sort.heapSort([]const u8, terms.items, {}, termLess);
        const n_docs: f64 = @floatFromInt(s.docs);
        const avgdl: f64 = @as(f64, @floatFromInt(s.tokens)) / n_docs;
        const p = self.params;

        // Every (doc, weight) contribution, then summed per doc.
        var contrib: std.ArrayList(Scored) = .empty;
        var kb: [key_cap]u8 = undefined;
        var cur = txn.cursorRaw();
        defer cur.deinit();
        for (terms.items, 0..) |term, ti| {
            if (ti > 0 and std.mem.eql(u8, terms.items[ti - 1], term)) continue;
            const first = contrib.items.len;
            const prefix = postingPrefix(&kb, self.name(), term);
            var e = try cur.seek(prefix);
            while (e) |kv| : (e = try cur.next()) {
                if (kv.key.len != prefix.len + 8 or !std.mem.startsWith(u8, kv.key, prefix)) break;
                if (kv.value.len != 8) return error.Corrupt;
                const tf: f64 = @floatFromInt(std.mem.readInt(u32, kv.value[0..4], .little));
                const dl: f64 = @floatFromInt(std.mem.readInt(u32, kv.value[4..8], .little));
                // Weight without idf for now; idf needs the count of postings first.
                try contrib.append(aa, .{
                    .doc = std.mem.readInt(u64, kv.key[prefix.len..][0..8], .big),
                    .score = (tf * (p.k1 + 1)) / (tf + p.k1 * (1 - p.b + p.b * dl / avgdl)),
                });
            }
            const df: f64 = @floatFromInt(contrib.items.len - first);
            if (df == 0) continue;
            const ratio = (n_docs - df + 0.5) / (df + 0.5);
            const idf = switch (p.idf) {
                .lucene => @log(1 + ratio),
                .fts5 => blk: {
                    const v = @log(ratio);
                    break :blk if (v <= 0) 1e-6 else v;
                },
            };
            for (contrib.items[first..]) |*c| c.score *= idf;
        }
        sort.heapSort(Scored, contrib.items, {}, docLess);
        var merged: usize = 0;
        for (contrib.items) |c| {
            if (merged > 0 and contrib.items[merged - 1].doc == c.doc) {
                contrib.items[merged - 1].score += c.score;
            } else {
                contrib.items[merged] = c;
                merged += 1;
            }
        }
        // Rank: best score first, ties by smaller doc id.
        const ranked = contrib.items[0..merged];
        sort.heapSort(Scored, ranked, {}, betterLess);
        const n = @min(out.len, ranked.len);
        for (ranked[0..n], out[0..n]) |r, *o| o.* = .{ .id = r.doc, .score = @floatCast(r.score) };
        return n;
    }
};

const Scored = struct { doc: u64, score: f64 };

fn termLess(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn docLess(_: void, x: Scored, y: Scored) bool {
    return x.doc < y.doc;
}

/// "Less" for a max-first ranking: x sorts before y when it is better.
fn betterLess(_: void, x: Scored, y: Scored) bool {
    if (x.score != y.score) return x.score > y.score;
    return x.doc < y.doc;
}

// ---- tests --------------------------------------------------------------------------

const MemStorage = @import("storage.zig").MemStorage;

fn tokens(text: []const u8, out: [][]const u8, store: [][max_token]u8) usize {
    var t = Tokenizer.init(text);
    var n: usize = 0;
    while (t.next()) |tok| : (n += 1) {
        @memcpy(store[n][0..tok.len], tok);
        out[n] = store[n][0..tok.len];
    }
    return n;
}

test "text: tokeniser splits, folds case and handles Unicode" {
    var out: [16][]const u8 = undefined;
    var store: [16][max_token]u8 = undefined;
    const cases = .{
        .{ "Hello, World! B+tree_v2", &[_][]const u8{ "hello", "world", "b", "tree", "v2" } },
        .{ "ÉCOLE Straße ÆON", &[_][]const u8{ "école", "straße", "æon" } },
        .{ "ΑΘΗΝΑ Москва", &[_][]const u8{ "αθηνα", "москва" } },
        .{ "日本語テキスト", &[_][]const u8{ "日", "本", "語", "テ", "キ", "ス", "ト" } },
        .{ "naïve—café…“quoted”", &[_][]const u8{ "naïve", "café", "quoted" } },
        .{ "a\xffb\xc0\xafc", &[_][]const u8{ "a", "b", "c" } },
        .{ "emoji🙂split", &[_][]const u8{ "emoji", "split" } },
    };
    inline for (cases) |c| {
        const n = tokens(c[0], &out, &store);
        try std.testing.expectEqual(c[1].len, n);
        for (c[1], out[0..n]) |want, got| try std.testing.expectEqualStrings(want, got);
    }
    // Long tokens are cut at 64 bytes on a code point boundary.
    const long_word: [100]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 1), tokens(&long_word, &out, &store));
    try std.testing.expectEqual(@as(usize, 64), out[0].len);
    const long_greek: [70]u8 = blk: {
        var x: [70]u8 = undefined;
        for (0..35) |i| {
            x[2 * i] = 0xCE;
            x[2 * i + 1] = 0xB1;
        }
        break :blk x;
    };
    _ = tokens(&long_greek, &out, &store);
    try std.testing.expectEqual(@as(usize, 64), out[0].len);
}

const Golden = struct { query: []const u8, hits: []const struct { id: u64, score: f64 } };

// External anchor: SQLite FTS5 bm25() over the same corpus (tools/gen_bm25_goldens.py,
// sqlite 3.54.1, OR queries, ranked by score then rowid).
const fts5_corpus = [_]struct { id: u64, text: []const u8 }{
    .{ .id = 1, .text = "The quick brown fox jumps over the lazy dog" },
    .{ .id = 2, .text = "A quick brown dog outpaces a quick red fox" },
    .{ .id = 3, .text = "Lazy afternoons: the dog sleeps, the fox waits" },
    .{ .id = 4, .text = "Databases store pages; a B+tree keeps keys in order" },
    .{ .id = 5, .text = "Copy-on-write pages make crash recovery simple for the database" },
    .{ .id = 6, .text = "The fox, the fox, the fox: three times the fox" },
    .{ .id = 7, .text = "Write-ahead logs are one way; shadow paging is another way to commit pages" },
    .{ .id = 8, .text = "Order matters: keys in a tree are kept in key order" },
};

const fts5_goldens = [_]Golden{
    .{ .query = "fox", .hits = &.{ .{ .id = 6, .score = 1.6994818653e-06 }, .{ .id = 3, .score = 1.0986601705e-06 }, .{ .id = 1, .score = 1.0525087515e-06 }, .{ .id = 2, .score = 1.0525087515e-06 } } },
    .{ .query = "quick dog", .hits = &.{ .{ .id = 2, .score = 1.8362097322e+00 }, .{ .id = 1, .score = 1.4814024563e+00 }, .{ .id = 3, .score = 4.9657805313e-01 } } },
    .{ .query = "pages database", .hits = &.{ .{ .id = 5, .score = 2.0015108489e+00 }, .{ .id = 4, .score = 4.5654040495e-01 }, .{ .id = 7, .score = 3.9314424457e-01 } } },
    .{ .query = "order keys tree", .hits = &.{ .{ .id = 8, .score = 3.1428176667e+00 }, .{ .id = 4, .score = 2.8954243788e+00 } } },
    .{ .query = "the", .hits = &.{ .{ .id = 6, .score = 1.6994818653e-06 }, .{ .id = 3, .score = 1.4654752234e-06 }, .{ .id = 1, .score = 1.4238358327e-06 }, .{ .id = 5, .score = 9.7093649085e-07 } } },
    .{ .query = "crash", .hits = &.{.{ .id = 5, .score = 1.5626619989e+00 }} },
    .{ .query = "lazy fox dog", .hits = &.{ .{ .id = 3, .score = 1.5463615189e+00 }, .{ .id = 1, .score = 1.4814035088e+00 }, .{ .id = 2, .score = 4.7571935078e-01 }, .{ .id = 6, .score = 1.6994818653e-06 } } },
    .{ .query = "zebra", .hits = &.{} },
};

fn loadCorpus(txn: *Txn, ix: *const Index) !void {
    for (fts5_corpus) |d| try ix.add(txn, d.id, d.text);
}

test "text: BM25 matches SQLite FTS5 bm25() on the anchor corpus" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const d = try db.Db.open(a, mem.storage(), .{});
    defer d.close();
    var w = try d.beginWrite();
    var ix = try Index.init("docs");
    ix.params.idf = .fts5;
    try loadCorpus(&w, &ix);
    try w.commit();
    var r = try d.beginRead();
    defer r.end();
    for (fts5_goldens) |g| {
        var hits: [10]Hit = undefined;
        const n = try ix.search(&r, g.query, &hits);
        try std.testing.expectEqual(g.hits.len, n);
        for (g.hits, hits[0..n]) |want, got| {
            try std.testing.expectEqual(want.id, got.id);
            try std.testing.expectApproxEqRel(want.score, @as(f64, got.score), 1e-6);
        }
    }
}

test "text: replace, remove and abort keep postings and stats consistent" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const d = try db.Db.open(a, mem.storage(), .{});
    defer d.close();
    const ix = try Index.init("t");
    var w = try d.beginWrite();
    try loadCorpus(&w, &ix);
    try ix.add(&w, 6, "replaced entirely: no more animals"); // replaces doc 6
    try std.testing.expect(try ix.remove(&w, 1));
    try std.testing.expect(!try ix.remove(&w, 1));
    try std.testing.expectEqual(@as(u64, 7), try ix.docCount(&w));
    try w.commit();

    var r = try d.beginRead();
    defer r.end();
    var hits: [10]Hit = undefined;
    const n = try ix.search(&r, "fox", &hits);
    try std.testing.expectEqual(@as(usize, 2), n); // docs 2 and 3
    try std.testing.expectEqual(@as(usize, 1), try ix.search(&r, "animals", &hits));
    try std.testing.expectEqual(@as(u64, 6), hits[0].id);
    // Lucene idf is positive even for a term in most documents.
    try std.testing.expect(hits[0].score > 0);

    var w2 = try d.beginWrite();
    try ix.add(&w2, 99, "fox fox fox");
    w2.abort();
    var r2 = try d.beginRead();
    defer r2.end();
    try std.testing.expectEqual(@as(usize, 2), try ix.search(&r2, "fox", &hits));
}

test "text: each rule of the stored records, one at a time" {
    const T = std.testing;
    var mem = @import("storage.zig").MemStorage.init(T.allocator);
    defer mem.deinit();
    const store = try db.Db.open(T.allocator, mem.storage(), .{});
    defer store.close();
    const ix = try Index.init("t");
    // Document 1 is "ab": length 1, one term, then the term and how often it occurs.
    const sound = [_]u8{ 1, 0, 0, 0, 1, 0, 0, 0, 2, 'a', 'b', 1, 0, 0, 0 };
    const long = [_]u8{ 1, 0, 0, 0, 1, 0, 0, 0, max_token } ++ @as([max_token]u8, @splat('t')) ++ .{ 1, 0, 0, 0 };
    const What = enum { record, posting, counts };
    const cases = [_]struct { what: What, v: []const u8, sane: bool = false }{
        .{ .what = .record, .v = &sound, .sane = true },
        .{ .what = .record, .v = sound[0..0] },
        .{ .what = .record, .v = sound[0..7] },
        .{ .what = .record, .v = sound[0..8] },
        .{ .what = .record, .v = sound[0..9] },
        .{ .what = .record, .v = sound[0..14] },
        .{ .what = .record, .v = &([_]u8{ 1, 0, 0, 0, 2 } ++ sound[5..].*) },
        .{ .what = .record, .v = &([_]u8{ 2, 0, 0, 0 } ++ sound[4..].*) },
        .{ .what = .record, .v = &(sound[0..10].* ++ .{ 'c', 1, 0, 0, 0 }) },
        .{ .what = .counts, .v = &([_]u8{1} ++ @as([7]u8, @splat(0)) ++ .{1} ++ @as([7]u8, @splat(0))), .sane = true },
        .{ .what = .counts, .v = &(@as([8]u8, @splat(0)) ++ .{1} ++ @as([7]u8, @splat(0))) },
        .{ .what = .counts, .v = &([_]u8{1} ++ @as([15]u8, @splat(0))) },
        .{ .what = .counts, .v = &([_]u8{1} ++ @as([14]u8, @splat(0))) },
        .{ .what = .counts, .v = &([_]u8{1} ++ @as([7]u8, @splat(0)) ++ .{1} ++ @as([8]u8, @splat(0))) },
        .{ .what = .posting, .v = &.{ 1, 0, 0, 0, 1, 0, 0, 0 }, .sane = true },
        .{ .what = .posting, .v = &.{ 1, 0, 0, 0, 1, 0, 0 } },
        .{ .what = .posting, .v = &.{ 1, 0, 0, 0, 1, 0, 0, 0, 0 } },
    };
    for (cases) |c| {
        var w = try store.beginWrite();
        defer w.abort();
        try ix.add(&w, 1, "ab");
        var kb: [key_cap]u8 = undefined;
        try T.expectEqualSlices(u8, &sound, (try w.getRaw(docKey(&kb, "t", 1))).?);
        try w.putRaw(switch (c.what) {
            .record => docKey(&kb, "t", 1),
            .posting => postingKey(&kb, "t", "ab", 1),
            .counts => prefixKey(&kb, "t", sub_stats),
        }, c.v);
        errdefer std.debug.print("{t} {any}\n", .{ c.what, c.v });
        var hits: [2]Hit = undefined;
        const got: Error!usize = if (c.what == .posting) ix.search(&w, "ab", &hits) else if (ix.remove(&w, 1)) |there| @intFromBool(there) else |e| e;
        if (c.sane) try T.expectEqual(@as(usize, 1), try got) else try T.expectError(error.Corrupt, got);
    }
    // A document without words, and the longest term there is.
    var w = try store.beginWrite();
    defer w.abort();
    try ix.add(&w, 1, " ");
    try T.expect(try ix.remove(&w, 1));
    try ix.add(&w, 1, long[9..][0..max_token]);
    var kb: [key_cap]u8 = undefined;
    try T.expectEqualSlices(u8, &long, (try w.getRaw(docKey(&kb, "t", 1))).?);
    try T.expect(try ix.remove(&w, 1));
}
