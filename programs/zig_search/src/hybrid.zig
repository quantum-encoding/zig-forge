//! One ranking from two: by the words of a query and by its vector.
const std = @import("std");
const zdb = @import("zig_db");
const index = @import("index.zig");
const search = @import("search.zig");
const vectors = @import("vectors.zig");

pub const Error = search.Error || vectors.Error;

pub const Fusion = union(enum) {
    /// Reciprocal rank fusion (Cormack, Clarke and Büttcher, SIGIR 2009): the sum of
    /// weight / (k + rank). Looks at ranks only, so the two kinds of score need not compare.
    ranks: struct { k: f64 = 60 },
    /// The sum of weight * score, each list's scores stretched to reach from 0 to 1.
    scores,
};

pub const Options = struct {
    text: search.Options = .{},
    vector: vectors.Options = .{},
    fusion: Fusion = .{ .ranks = .{} },
    text_weight: f64 = 1,
    vector_weight: f64 = 1,
    /// How many of the best of each kind to join; raised to the number of results.
    depth: u32 = 100,
};

pub const Hit = struct {
    doc: u32,
    score: f64,
    /// Null if the document is not among the best of that kind.
    text: ?f64 = null,
    vector: ?f64 = null,
};

/// The best `out.len` documents for `text` and `vector` together, best first, equal scores in order
/// of number; returns how many there are.
pub fn find(ix: *const index.Index, vs: *const vectors.Vectors, txn: *zdb.Txn, gpa: std.mem.Allocator, text: []const u8, vector: []const f32, options: Options, out: []Hit) Error!usize {
    const depth = @max(options.depth, out.len);
    const lists = try gpa.alloc(search.Hit, 2 * depth);
    defer gpa.free(lists);
    var s: search.Search = undefined;
    try s.init(ix, txn, gpa, text, options.text);
    defer s.deinit();
    const words = lists[0..try s.top(lists[0..depth])];
    const near = lists[depth..][0..try vs.top(txn, gpa, vector, options.vector, lists[depth..])];
    return join(gpa, words, near, options, out);
}

/// Join two rankings, each best first and without repetition.
pub fn join(gpa: std.mem.Allocator, words: []const search.Hit, near: []const search.Hit, options: Options, out: []Hit) error{ OutOfMemory, InvalidOptions }!usize {
    for ([_]f64{ options.text_weight, options.vector_weight }) |w| if (!(w >= 0 and w <= 1e6)) return error.InvalidOptions;
    if (options.fusion == .ranks) {
        const k = options.fusion.ranks.k;
        if (!(k >= 0 and k <= 1e9)) return error.InvalidOptions;
    }
    var all: std.ArrayList(Hit) = .empty;
    defer all.deinit(gpa);
    try all.ensureTotalCapacity(gpa, words.len + near.len);
    for (words, 0..) |h, i| try all.append(gpa, .{ .doc = h.doc, .score = options.text_weight * part(options.fusion, words, i), .text = h.score });
    for (near, 0..) |h, i| try all.append(gpa, .{ .doc = h.doc, .score = options.vector_weight * part(options.fusion, near, i), .vector = h.score });
    std.sort.block(Hit, all.items, {}, struct {
        fn less(_: void, a: Hit, b: Hit) bool {
            return a.doc < b.doc;
        }
    }.less);
    var n: usize = 0;
    for (all.items) |h| {
        if (n > 0 and all.items[n - 1].doc == h.doc) {
            const x = &all.items[n - 1];
            x.score += h.score;
            x.text = x.text orelse h.text;
            x.vector = x.vector orelse h.vector;
        } else {
            all.items[n] = h;
            n += 1;
        }
    }
    std.sort.pdq(Hit, all.items[0..n], {}, struct {
        fn less(_: void, a: Hit, b: Hit) bool {
            return a.score > b.score or (a.score == b.score and a.doc < b.doc);
        }
    }.less);
    n = @min(n, out.len);
    @memcpy(out[0..n], all.items[0..n]);
    return n;
}

fn part(fusion: Fusion, list: []const search.Hit, i: usize) f64 {
    switch (fusion) {
        .ranks => |r| return 1 / (r.k + @as(f64, @floatFromInt(i + 1))),
        .scores => {
            const low = list[list.len - 1].score;
            const span = list[0].score - low;
            // All alike: all the best.
            return if (span > 0) (list[i].score - low) / span else 1;
        },
    }
}
