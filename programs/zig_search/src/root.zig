//! zig_search: search by words, by vectors and by both, in a zig_db database.
const std = @import("std");
const zdb = @import("zig_db");

pub const index = @import("index.zig");
pub const query = @import("query.zig");
pub const search = @import("search.zig");
pub const analyzer = @import("analyzer.zig");
pub const vectors = @import("vectors.zig");
pub const hybrid = @import("hybrid.zig");
pub const codec = @import("codec.zig");
pub const unicode = @import("unicode.zig");

pub const Index = index.Index;
pub const Config = index.Config;
pub const Writer = index.Writer;
pub const Stats = index.Stats;
pub const Hit = search.Hit;
pub const Options = search.Options;
pub const Search = search.Search;
pub const check = index.check;
pub const Vectors = vectors.Vectors;
pub const Error = hybrid.Error;

/// The best `out.len` documents for `text`, best first; returns how many there are.
pub fn find(ix: *const Index, txn: *zdb.Txn, gpa: std.mem.Allocator, text: []const u8, options: Options, out: []Hit) Error!usize {
    var s: Search = undefined;
    try s.init(ix, txn, gpa, text, options);
    defer s.deinit();
    return s.top(out);
}

test {
    _ = codec;
}
