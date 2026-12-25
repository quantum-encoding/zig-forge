pub const exhaustive = @embedFile("re2/re2-exhaustive.txt.zst");
pub const search = @embedFile("re2/re2-search.txt");
pub const parse = @embedFile("re2/parse.txt");
pub const fowler = [_][2][]const u8{
    .{ "basic", @embedFile("fowler/basic.dat") },
    .{ "nullsubexpr", @embedFile("fowler/nullsubexpr.dat") },
    .{ "repetition", @embedFile("fowler/repetition.dat") },
};
const names = [_][]const u8{
    "anchored",  "bytes",      "crazy",       "crlf",          "earliest",              "empty",
    "expensive", "flags",      "iter",        "leftmost-all",  "line-terminator",       "misc",
    "multiline", "no-unicode", "overlapping", "regex-lite",    "regression",            "set",
    "substring", "unicode",    "utf8",        "word-boundary", "word-boundary-special",
};
pub const rust = blk: {
    var all: [names.len][2][]const u8 = undefined;
    for (names, &all) |n, *a| a.* = .{ n, @embedFile("rust/" ++ n ++ ".toml") };
    break :blk all;
};
