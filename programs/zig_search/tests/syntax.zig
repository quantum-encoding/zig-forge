const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const a = std.testing.allocator;

const Bench = struct {
    mem: *zdb.MemStorage,
    db: *zdb.Db,
    txn: zdb.Txn,
    ix: zs.Index,

    fn init(b: *Bench, config: zs.Config, docs: []const []const []const u8) !void {
        b.mem = try a.create(zdb.MemStorage);
        b.mem.* = zdb.MemStorage.init(a);
        b.db = try zdb.Db.open(a, b.mem.storage(), .{});
        b.txn = try b.db.beginWrite();
        b.ix = try zs.Index.create(&b.txn, "x", config);
        var w = try zs.Writer.init(b.ix, &b.txn, a, .{});
        defer w.deinit();
        for (docs, 0..) |d, i| _ = try w.put(&.{'a' + @as(u8, @intCast(i))}, d);
        try w.finish();
    }

    fn deinit(b: *Bench) void {
        b.txn.abort();
        b.db.close();
        b.mem.deinit();
        a.destroy(b.mem);
    }

    /// `want`: the keys, in order of number.
    fn expect(b: *Bench, q: []const u8, o: zs.Options, want: []const u8) !void {
        var hits: [26]zs.Hit = undefined;
        const n = try zs.find(&b.ix, &b.txn, a, q, o, &hits);
        var got: [26]u8 = undefined;
        for (hits[0..n], got[0..n]) |h, *g| g.* = 'a' + @as(u8, @intCast(h.doc));
        std.sort.pdq(u8, got[0..n], {}, std.sort.asc(u8));
        try std.testing.expectEqualStrings(want, got[0..n]);
    }
};

test "syntax: operators, precedence, fields and defaults" {
    var b: Bench = undefined;
    try b.init(.{ .fields = &.{ "title", "body" } }, &.{
        &.{ "red apple", "a fruit" }, // a
        &.{ "green apple", "sour fruit" }, // b
        &.{ "red car", "fast apple logo" }, // c
        &.{ "blue sky", "no fruit here: wi-fi" }, // d
        &.{ "", "the year is 3.14 don't AND" }, // e
    });
    defer b.deinit();
    for ([_][2][]const u8{
        .{ "apple", "abc" },
        .{ "title:apple", "ab" },
        .{ "body:apple", "c" },
        .{ "red green", "abc" },
        .{ "+red green", "ac" },
        .{ "apple -red", "b" },
        .{ "apple NOT red", "b" },
        .{ "red AND apple", "ac" },
        .{ "blue OR red AND apple", "acd" },
        .{ "blue red AND apple", "acd" },
        .{ "(blue OR red) AND apple", "ac" },
        .{ "apple AND NOT (red OR sour)", "" },
        .{ "-apple", "de" },
        .{ "NOT apple NOT fruit", "e" },
        .{ "*", "abcde" },
        .{ "* -fruit", "ce" },
        .{ "\"apple red\"", "" },
        .{ "\"red apple\"", "a" },
        .{ "title:\"red apple\"", "a" },
        .{ "wi-fi", "d" },
        .{ "\"fi wi\"", "" },
        .{ "fr*", "abd" },
        .{ "\"sour f\"*", "b" },
        .{ "APPLE", "abc" },
        .{ "3.14", "e" },
        .{ "don't", "e" },
        .{ "http://red", "" }, // not a field: the phrase "http red"
        .{ "((((apple))))", "abc" },
        .{ "apple^0", "abc" },
        .{ "", "" },
        .{ "  ", "" },
        .{ "...", "" },
        .{ "- apple", "abc" },
        .{ "()", "" },
        .{ "apple AND ...", "abc" },
        .{ "missing AND apple", "" },
        .{ "ORange", "" },
    }) |c| {
        errdefer std.debug.print("query: {s}\n", .{c[0]});
        try b.expect(c[0], .{}, c[1]);
    }
    try b.expect("red apple", .{ .default = .all }, "ac");
    try b.expect("red apple OR sky", .{ .default = .all }, "acd");
    try b.expect("red \"( AND -apple", .{ .plain = true }, "abce");
    try b.expect("red apple", .{ .plain = true, .default = .all }, "ac");

    for ([_]struct { []const u8, anyerror }{
        .{ "apple AND", error.MissingOperand },
        .{ "OR apple", error.MissingOperand },
        .{ "apple OR", error.MissingOperand },
        .{ "NOT", error.MissingOperand },
        .{ "title: apple", error.MissingOperand },
        .{ "title:(apple)", error.MissingOperand },
        .{ "(apple", error.UnbalancedParenthesis },
        .{ "apple)", error.UnbalancedParenthesis },
        .{ "\"apple", error.UnbalancedQuote },
        .{ "apple^", error.InvalidBoost },
        .{ "apple^1.2.3", error.InvalidBoost },
        .{ "apple^9999", error.InvalidBoost },
        .{ &@as([40]u8, @splat('(')), error.QueryTooDeep },
    }) |c| {
        errdefer std.debug.print("query: {s}\n", .{c[0]});
        try std.testing.expectError(c[1], b.expect(c[0], .{}, ""));
    }
    try std.testing.expectError(error.TooManyClauses, b.expect(&@as([4096]u8, @bitCast(@as([2048][2]u8, @splat("a ".*)))), .{}, ""));
    try std.testing.expectError(error.PrefixTooBroad, b.expect("a*", .{ .max_expansions = 1 }, ""));
    try std.testing.expectError(error.TooManyMatches, b.expect("a*", .{ .max_matches = 1 }, ""));
    try std.testing.expectError(error.InvalidOptions, b.expect("a", .{ .k1 = std.math.nan(f64) }, ""));
    try std.testing.expectError(error.InvalidOptions, b.expect("a", .{ .weights = &.{1} }, ""));
}

test "syntax: limits hold for the whole query" {
    var b: Bench = undefined;
    try b.init(.{ .fields = &.{ "t", "u" } }, &.{&.{ "aa ab", "aa" }});
    defer b.deinit();
    // Prefixes stand for so many terms, and prefixes and phrases match so often: a term in one
    // document is a match, and so is each place where the prefix behind a phrase may stand.
    for ([_]struct { []const u8, u32, u32 }{
        .{ "aa ab", 0, 0 },
        .{ "t:a*", 2, 2 },
        .{ "a*", 3, 3 },
        .{ "a* a*", 6, 6 },
        .{ "+a* +(a* t:a*)", 8, 8 },
        .{ "\"aa ab\"", 0, 1 },
        .{ "\"aa ab\" \"aa ab\"", 0, 2 },
        .{ "\"aa a\"*", 3, 4 },
        .{ "a* \"aa a\"* \"aa ab\"", 6, 8 },
        .{ "aa -a*", 3, 3 },
    }) |c| {
        errdefer std.debug.print("query: {s}\n", .{c[0]});
        const want: []const u8 = if (std.mem.indexOf(u8, c[0], " -") != null) "" else "a";
        try b.expect(c[0], .{ .max_expansions = c[1], .max_matches = c[2] }, want);
        if (c[1] > 0) try std.testing.expectError(error.PrefixTooBroad, b.expect(c[0], .{ .max_expansions = c[1] - 1 }, ""));
        if (c[2] > 0) try std.testing.expectError(error.TooManyMatches, b.expect(c[0], .{ .max_matches = c[2] - 1 }, ""));
    }
}

test "syntax: any bytes are a query or an error" {
    var b: Bench = undefined;
    try b.init(.{ .fields = &.{ "t", "u" } }, &.{ &.{ "a b c", "b" }, &.{ "a", "c a b" } });
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const parts = [_][]const u8{ "a", "b ", " ", "(", ")", "\"", "*", "^", "2", ".", ":", "t:", "+", "-", " AND ", " OR ", " NOT ", "\xff", "é", "\x00", "\n" };
    var good: usize = 0;
    for (0..60_000) |_| {
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        for (0..rnd.uintLessThan(usize, 13)) |_| {
            const p = parts[rnd.uintLessThan(usize, parts.len)];
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
        }
        var x: [4]zs.Hit = undefined;
        var y: [4]zs.Hit = undefined;
        const q = try a.dupe(u8, buf[0..n]);
        defer a.free(q);
        const k = zs.find(&b.ix, &b.txn, a, q, .{}, &x) catch |e| switch (e) {
            error.OutOfMemory, error.Corrupt => return e,
            else => continue,
        };
        good += 1;
        try std.testing.expectEqual(k, try zs.find(&b.ix, &b.txn, a, q, .{ .exhaustive = true }, &y));
        try std.testing.expectEqualSlices(zs.Hit, y[0..k], x[0..k]);
    }
    try std.testing.expect(good > 10_000);
}

test "syntax: accents fold only when asked" {
    for ([_]bool{ false, true }) |strip| {
        var b: Bench = undefined;
        try b.init(.{ .analyzer = .{ .strip_marks = strip } }, &.{ &.{"un café"}, &.{"cafe"}, &.{"हिन्दी"} });
        defer b.deinit();
        try b.expect("cafe", .{}, if (strip) "ab" else "b");
        try b.expect("CAFE\u{301}", .{}, if (strip) "ab" else "a");
        try b.expect("हिन्दी", .{}, "c");
        try b.expect("हनद", .{}, "");
    }
}

test "syntax: settings and names are checked" {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const I = zs.Index;
    try std.testing.expectEqual(null, try I.open(&txn, "x"));
    try std.testing.expectError(error.InvalidName, I.create(&txn, "", .{}));
    try std.testing.expectError(error.InvalidConfig, I.create(&txn, "x", .{ .fields = &.{} }));
    try std.testing.expectError(error.InvalidConfig, I.create(&txn, "x", .{ .fields = &.{ "a", "a" } }));
    try std.testing.expectError(error.InvalidConfig, I.create(&txn, "x", .{ .fields = &.{"a b"} }));
    const ix = try I.create(&txn, "x", .{});
    _ = try I.create(&txn, "x", .{});
    try std.testing.expectError(error.ConfigMismatch, I.create(&txn, "x", .{ .analyzer = .{ .strip_marks = true } }));
    try std.testing.expectError(error.ConfigMismatch, I.create(&txn, "x", .{ .fields = &.{"other"} }));
    var w = try zs.Writer.init(ix, &txn, a, .{});
    defer w.deinit();
    try std.testing.expectError(error.WrongFieldCount, w.put("k", &.{ "a", "b" }));
    try std.testing.expectError(error.InvalidKey, w.put("", &.{"a"}));
    try std.testing.expectError(error.InvalidKey, w.put(&@as([256]u8, @splat('k')), &.{"a"}));
    try std.testing.expectEqual(false, try w.delete("k"));
    _ = try w.put(&@as([255]u8, @splat('k')), &.{&@as([5000]u8, @splat('w'))});
    // An index beside it does not see any of this.
    const other = try I.create(&txn, "xx", .{});
    try w.finish();
    var hits: [2]zs.Hit = undefined;
    try std.testing.expectEqual(0, try zs.find(&other, &txn, a, "*", .{}, &hits));
    try std.testing.expectEqual(1, try zs.find(&ix, &txn, a, "*", .{}, &hits));
    // A long word is found by its beginning, 128 bytes, however long the query's is.
    try std.testing.expectEqual(1, try zs.find(&ix, &txn, a, &@as([200]u8, @splat('w')), .{}, &hits));
    _ = try zs.check(&ix, &txn, a);
}
