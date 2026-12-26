const std = @import("std");
const bt = @import("zig_bittorrent");
const vectors = @import("vectors");
const bencode = bt.bencode;
const merkle = bt.merkle;
const metainfo = bt.metainfo;
const testing = std.testing;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// tools/make_vectors.py makes the same.
fn contents(a: std.mem.Allocator, seed: usize, len: usize) ![]u8 {
    const out = try a.alloc(u8, len + 32);
    var i: usize = 0;
    while (i * 32 < len) : (i += 1) {
        var name: [64]u8 = undefined;
        Sha256.hash(try std.fmt.bufPrint(&name, "{d}:{d}", .{ seed, i }), out[i * 32 ..][0..32], .{});
    }
    return out[0..len];
}

fn arenaFor(t: std.mem.Allocator) std.heap.ArenaAllocator {
    return .init(t);
}

// ---- bencoding ----

test "BEP 3's examples" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("spam", (try bencode.parse(a, "4:spam", .{})).string);
    try testing.expectEqual(3, (try bencode.parse(a, "i3e", .{})).int);
    try testing.expectEqual(-3, (try bencode.parse(a, "i-3e", .{})).int);
    try testing.expectEqual(0, (try bencode.parse(a, "i0e", .{})).int);
    const list = (try bencode.parse(a, "l4:spam4:eggse", .{})).list;
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("eggs", list[1].string);
    const d = (try bencode.parse(a, "d3:cow3:moo4:spam4:eggse", .{})).dict;
    try testing.expectEqualStrings("moo", d.getString("cow").?);
    try testing.expectEqualStrings("eggs", d.getString("spam").?);
    try testing.expectEqual(null, d.get("dog"));
    const e = (try bencode.parse(a, "d4:spaml1:a1:bee", .{})).dict;
    try testing.expectEqualStrings("b", e.getList("spam").?[1].string);
    for ([_][]const u8{ "i-0e", "i03e", "i-03e", "i00e" }) |bad| try testing.expectError(error.InvalidBencoding, bencode.parse(a, bad, .{}));
}

test "only one encoding is accepted" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, bencode.Error }{
        .{ "", error.Truncated },
        .{ "i", error.Truncated },
        .{ "i1", error.Truncated },
        .{ "ie", error.InvalidBencoding },
        .{ "i-e", error.InvalidBencoding },
        .{ "i--1e", error.InvalidBencoding },
        .{ "i+1e", error.InvalidBencoding },
        .{ "i 1e", error.InvalidBencoding },
        .{ "i1.0e", error.InvalidBencoding },
        .{ "i9223372036854775808e", error.IntegerTooLarge },
        .{ "i-9223372036854775809e", error.IntegerTooLarge },
        .{ "i99999999999999999999999999e", error.IntegerTooLarge },
        .{ "01:a", error.InvalidBencoding },
        .{ "-1:a", error.InvalidBencoding },
        .{ "2:a", error.Truncated },
        .{ "18446744073709551615:a", error.Truncated },
        .{ "18446744073709551616:a", error.IntegerTooLarge },
        .{ "1a", error.InvalidBencoding },
        .{ "l", error.Truncated },
        .{ "li1e", error.Truncated },
        .{ "d1:a", error.Truncated },
        .{ "d1:ae", error.InvalidBencoding },
        .{ "di1ei2ee", error.InvalidBencoding },
        .{ "d1:bi1e1:ai1ee", error.KeyOrder },
        .{ "d1:ai1e1:ai1ee", error.KeyOrder },
        .{ "d2:aai1e1:ai1ee", error.KeyOrder },
        .{ "i1ei2e", error.TrailingData },
        .{ "i1e\n", error.TrailingData },
        .{ "e", error.InvalidBencoding },
        .{ "x", error.InvalidBencoding },
    };
    for (cases) |c| {
        errdefer std.debug.print("input: {s}\n", .{c[0]});
        try testing.expectError(c[1], bencode.parse(a, c[0], .{}));
    }
    try testing.expectEqual(std.math.maxInt(i64), (try bencode.parse(a, "i9223372036854775807e", .{})).int);
    try testing.expectEqual(std.math.minInt(i64), (try bencode.parse(a, "i-9223372036854775808e", .{})).int);
    // Keys are ordered as bytes, not as signed characters or by length.
    _ = try bencode.parse(a, "d0:i1e1:ai1e2:aai1e1:bi1e1:\xffi1ee", .{});
}

test "what is read takes no more memory than it needs" {
    const Asked = struct {
        most: usize = 0,
        fn allocator(c: *@This()) std.mem.Allocator {
            return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.most += n;
            return testing.allocator.rawAlloc(n, alignment, ra);
        }
        fn free(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
            testing.allocator.rawFree(m, alignment, ra);
        }
    };
    const count = 100_000;
    for ([_][]const u8{ "i0e", "le", "de", "li0ee", "d0:0:e" }, [_]usize{ 1, 1, 1, 2, 2 }) |small, values| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.append(testing.allocator, 'l');
        for (0..count) |_| try text.appendSlice(testing.allocator, small);
        try text.append(testing.allocator, 'e');
        var asked: Asked = .{};
        var arena: std.heap.ArenaAllocator = .init(asked.allocator());
        defer arena.deinit();
        const v = try bencode.parse(arena.allocator(), text.items, .{});
        try testing.expectEqual(count, v.list.len);
        errdefer std.debug.print("{s}: {d} bytes for each value\n", .{ small, asked.most / count / values });
        try testing.expect(asked.most < count * values * 150);
    }
}

test "depth and the number of values are bounded" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep: [100_000]u8 = @splat('l');
    try testing.expectError(error.TooDeep, bencode.parse(a, &deep, .{}));
    _ = try bencode.parse(a, "lllleeee", .{ .max_depth = 4 });
    try testing.expectError(error.TooDeep, bencode.parse(a, "lllleeee", .{ .max_depth = 3 }));
    try testing.expectError(error.TooDeep, bencode.parse(a, "d1:ad1:adeee", .{ .max_depth = 2 }));
    _ = try bencode.parse(a, "li1ei2ee", .{ .max_values = 3 });
    try testing.expectError(error.TooManyValues, bencode.parse(a, "li1ei2ee", .{ .max_values = 2 }));
}

test "a prefix leaves the rest, as in BEP 9's data message" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const message = "d8:msg_typei1e5:piecei0e10:total_sizei34256eexxxxxxxx";
    const p = try bencode.parsePrefix(arena.allocator(), message, .{});
    try testing.expectEqualStrings("xxxxxxxx", message[p.len..]);
    try testing.expectEqual(34256, p.value.dict.getInt("total_size").?);
}

// ---- hash trees ----

/// The definition, written out: a full tree of 2^layers leaves.
fn plainRoot(a: std.mem.Allocator, leaves: []const merkle.Hash, layers: usize) !merkle.Hash {
    const all = try a.alloc(merkle.Hash, @as(usize, 1) << @intCast(layers));
    defer a.free(all);
    @memset(all, @splat(0));
    @memcpy(all[0..leaves.len], leaves);
    var n = all.len;
    while (n > 1) : (n /= 2) for (0..n / 2) |i| {
        var h = Sha256.init(.{});
        h.update(&all[2 * i]);
        h.update(&all[2 * i + 1]);
        all[i] = h.finalResult();
    };
    return all[0];
}

test "the accumulator's roots are the definition's" {
    var leaves: [70]merkle.Hash = undefined;
    for (&leaves, 0..) |*l, i| Sha256.hash(&.{@intCast(i)}, l, .{});
    for (1..leaves.len + 1) |n| {
        var acc: merkle.Accumulator = .{};
        for (leaves[0..n]) |l| acc.add(l);
        for (merkle.layersAbove(n)..8) |layers| {
            const want = try plainRoot(testing.allocator, leaves[0..n], layers);
            try testing.expectEqual(want, acc.root(layers));
        }
    }
}

test "uncle hashes prove a place and nothing else" {
    var leaves: [8]merkle.Hash = undefined;
    for (&leaves, 0..) |*l, i| Sha256.hash(&.{@intCast(i)}, l, .{});
    const root = try plainRoot(testing.allocator, &leaves, 3);
    for (0..8) |i| {
        var uncles: [96]u8 = undefined;
        uncles[0..32].* = leaves[i ^ 1];
        const pair = (i / 2) ^ 1;
        uncles[32..64].* = try plainRoot(testing.allocator, leaves[pair * 2 ..][0..2], 1);
        const half = (i / 4) ^ 1;
        uncles[64..96].* = try plainRoot(testing.allocator, leaves[half * 4 ..][0..4], 2);
        try testing.expect(merkle.proves(leaves[i], i, &uncles, &root));
        try testing.expect(!merkle.proves(leaves[i], i ^ 1, &uncles, &root));
        try testing.expect(!merkle.proves(leaves[i], i + 8, &uncles, &root));
        try testing.expect(!merkle.proves(leaves[i ^ 1], i, &uncles, &root));
        try testing.expect(!merkle.proves(leaves[i], i, uncles[0..64], &root));
        uncles[70] ^= 1;
        try testing.expect(!merkle.proves(leaves[i], i, &uncles, &root));
    }
}

// ---- the reference creator's torrents ----

test "BEP 52's reference creator: the same bytes out of the same files, and every piece checks" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = (try bencode.parse(a, vectors.reference, .{})).list;
    try testing.expectEqual(16, cases.len);
    for (cases) |case| {
        const c = case.dict;
        errdefer std.debug.print("case {s}, hybrid {d}\n", .{ c.getString("name").?, c.getInt("hybrid").? });
        const hybrid = c.getInt("hybrid").? == 1;
        const listed = c.getList("files").?;
        const inputs = try a.alloc(bt.create.Input, listed.len);
        for (listed, inputs) |f, *i| i.* = .{ .path = f.dict.getString("path").?, .length = @intCast(f.dict.getInt("length").?) };
        var creator = try bt.create.Creator.init(testing.allocator, inputs, .{
            .name = c.getString("name").?,
            .format = if (hybrid) .hybrid else .v2,
            .single = c.getInt("single").? == 1,
            .piece_length = @intCast(c.getInt("piece length").?),
            .trackers = &.{"http://tracker/announce"},
        });
        defer creator.deinit();
        var datas: std.StringHashMapUnmanaged([]u8) = .empty;
        for (listed, 0..) |f, i| try datas.put(a, f.dict.getString("path").?, try contents(a, i, @intCast(f.dict.getInt("length").?)));
        for (creator.inputs) |i| {
            // In uneven parts, across every kind of boundary.
            var rest: []const u8 = datas.get(i.path).?;
            while (rest.len != 0) {
                const n = @min(rest.len, 7919);
                try creator.write(rest[0..n]);
                rest = rest[n..];
            }
            try creator.endFile();
        }
        var w: std.Io.Writer.Allocating = .init(a);
        try creator.finish(&w.writer);
        const torrent = c.getString("torrent").?;
        try testing.expectEqualSlices(u8, torrent, w.written());

        const m = try metainfo.parse(a, torrent);
        try testing.expectEqualSlices(u8, c.getString("v2").?, &m.v2.?);
        try testing.expectEqual(hybrid, m.v1 != null);
        try testing.expect(m.layersComplete());
        try testing.expectEqualStrings("http://tracker/announce", m.trackers[0][0]);
        for (0..m.piece_count) |p| {
            const piece: u32 = @intCast(p);
            const data = try a.alloc(u8, m.pieceLength(piece));
            var it = m.extents(piece, 0, @intCast(data.len));
            var at: usize = 0;
            while (it.next()) |x| {
                const f = &m.files[x.file];
                try testing.expect(!f.padding);
                const key = if (std.mem.indexOfScalar(u8, f.path, '/')) |s| f.path[s + 1 ..] else "";
                @memcpy(data[at..][0..x.length], datas.get(key).?[@intCast(x.offset)..][0..x.length]);
                at += x.length;
            }
            try testing.expectEqual(data.len, at);
            try testing.expectEqual(.good, m.check(piece, data));
            data[data.len - 1] ^= 1;
            try testing.expectEqual(.bad, m.check(piece, data));
        }
    }
}

// ---- libtorrent's torrents and verdicts ----

const Verdict = struct { []const u8, metainfo.Error };

fn verdict(name: []const u8) ?metainfo.Error {
    for (stricter ++ reasons) |v| if (std.mem.eql(u8, v[0], name)) return v[1];
    return null;
}

/// Accepted by libtorrent, which repairs names, sorts keys and follows links; refused here.
const stricter = [_]Verdict{
    .{ "absolute_filename.torrent", error.UnsafePath },
    .{ "backslash_path.torrent", error.UnsafePath },
    .{ "duplicate_files.torrent", error.PathConflict },
    .{ "empty_path.torrent", error.UnsafePath },
    .{ "empty_path_multi.torrent", error.UnsafePath },
    .{ "hidden_parent_path.torrent", error.UnsafePath },
    .{ "invalid_directory_name.torrent", error.UnsafePath },
    .{ "invalid_filename.torrent", error.UnsafePath },
    .{ "invalid_filename2.torrent", error.UnsafePath },
    .{ "invalid_name2.torrent", error.UnsafePath },
    .{ "large_piece_size.torrent", error.TrailingData },
    .{ "long_name.torrent", error.PathTooLong },
    .{ "overlapping_symlinks.torrent", error.SymlinksUnsupported },
    .{ "pad_file.torrent", error.KeyOrder },
    .{ "pad_file_no_path.torrent", error.KeyOrder },
    .{ "parent_path.torrent", error.UnsafePath },
    .{ "slash_path.torrent", error.UnsafePath },
    .{ "slash_path2.torrent", error.UnsafePath },
    .{ "slash_path3.torrent", error.UnsafePath },
    .{ "symlink1.torrent", error.SymlinksUnsupported },
    .{ "symlink2.torrent", error.SymlinksUnsupported },
    .{ "symlink_hop_limit.torrent", error.SymlinksUnsupported },
    .{ "symlink_zero_size.torrent", error.SymlinksUnsupported },
    .{ "unordered.torrent", error.KeyOrder },
    .{ "v2_invalid_filename.torrent", error.UnsafePath },
    .{ "v2_invalid_filename2.torrent", error.TrailingData },
    .{ "v2_symlinks.torrent", error.SymlinksUnsupported },
};

/// Refused by both, and why here.
const reasons = [_]Verdict{
    .{ "many_pieces.torrent", error.TooManyPieces },
    .{ "negative_size.torrent", error.InvalidFiles },
    .{ "unaligned_pieces.torrent", error.InvalidPieces },
    .{ "v2_deep_recursion.torrent", error.TooDeep },
    .{ "v2_invalid_file.torrent", error.InvalidFileTree },
    .{ "v2_invalid_pad_file.torrent", error.InvalidPaddingFile },
    .{ "v2_invalid_piece_layer.torrent", error.InvalidPieceLayers },
    .{ "v2_invalid_piece_layer_size.torrent", error.InvalidPieceLayers },
    .{ "v2_large_offset.torrent", error.TooManyPieces },
    .{ "v2_no_power2_piece.torrent", error.InvalidPieceLength },
    .{ "v2_non_multiple_piece_layer.torrent", error.InvalidPieceLayers },
    .{ "v2_piece_layer_invalid_file_hash.torrent", error.InvalidPieceLayers },
    .{ "v2_piece_size.torrent", error.InvalidPieceLength },
    .{ "v2_same_root_multi_piece.torrent", error.InvalidFileTree },
    .{ "v2_same_root_single_piece.torrent", error.InvalidFileTree },
    .{ "v2_unordered_files.torrent", error.KeyOrder },
    .{ "v2_zero_root.torrent", error.InvalidFileTree },
    .{ "v2_zero_root_small.torrent", error.InvalidFileTree },
    .{ "zero.torrent", error.Empty },
};

test "libtorrent's test torrents: what is accepted means the same there" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = (try bencode.parse(a, vectors.libtorrent, .{})).list;
    try testing.expectEqual(102, cases.len);
    var accepted: usize = 0;
    var seen: usize = 0;
    for (cases) |case| {
        const c = case.dict;
        const name = c.getString("name").?;
        errdefer std.debug.print("torrent {s}\n", .{name});
        const result = metainfo.parse(a, c.getString("torrent").?);
        if (verdict(name)) |reason| {
            seen += 1;
            try testing.expectError(reason, result);
            continue;
        }
        if (c.get("error") != null) {
            if (result) |_| return error.AcceptedWhatLibtorrentRefuses else |_| continue;
        }
        const m = try result;
        accepted += 1;
        try testing.expectEqual(c.getString("v1") != null, m.v1 != null);
        try testing.expectEqual(c.getString("v2") != null, m.v2 != null);
        if (c.getString("v1")) |h| try testing.expectEqualSlices(u8, h, &m.v1.?);
        if (c.getString("v2")) |h| try testing.expectEqualSlices(u8, h, &m.v2.?);
        try testing.expectEqual(c.getInt("pieces").?, m.piece_count);
        const files = c.getList("files").?;
        var i: usize = 0;
        for (m.files) |*f| {
            if (f.padding) continue;
            try testing.expectEqualStrings(files[i].dict.getString("path").?, f.path);
            try testing.expectEqual(files[i].dict.getInt("length").?, @as(i64, @intCast(f.length)));
            i += 1;
        }
        try testing.expectEqual(files.len, i);

        // Its magnet link names the same torrent, and ours can be read back.
        const theirs = try bt.magnet.parse(a, c.getString("magnet").?);
        try testing.expectEqual(m.v1, theirs.v1);
        try testing.expectEqual(m.v2, theirs.v2);
        var w: std.Io.Writer.Allocating = .init(a);
        try bt.magnet.write(&w.writer, &m);
        const ours = try bt.magnet.parse(a, w.written());
        try testing.expectEqual(m.v1, ours.v1);
        try testing.expectEqual(m.v2, ours.v2);
        try testing.expectEqualStrings(m.name, ours.name);
        // The info dictionary alone, as a peer sends it, is the same torrent.
        const alone = try metainfo.parseInfo(a, m.info);
        try testing.expectEqual(m.v1, alone.v1);
        try testing.expectEqual(m.v2, alone.v2);
    }
    try testing.expectEqual(stricter.len + reasons.len, seen);
    try testing.expect(accepted >= 25);
}

// ---- torrents made to hurt ----

const v1_tail = "12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaae";

fn parseV1(a: std.mem.Allocator, comptime files: []const u8) metainfo.Error!metainfo.Metainfo {
    return metainfo.parse(a, "d4:infod5:filesl" ++ files ++ "e4:name1:n" ++ v1_tail ++ "e");
}

test "paths that leave the directory, or meet" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parseV1(a, "d6:lengthi1e4:pathl1:a1:bee" ++ "d6:lengthi1e4:pathl1:cee");
    try testing.expectEqualStrings("n/a/b", m.files[0].path);
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl2:..1:bee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl1:a2:..ee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl1:.ee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl4:/etcee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl3:a/bee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl3:a\\bee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl2:a\x00ee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl2:a\x1bee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl2:a\xffee"));
    // An overlong "/", and a right-to-left override.
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl2:\xc0\xafee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl4:a\u{202e}ee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathl3:a\u{61c}ee"));
    try testing.expectError(error.UnsafePath, parseV1(a, "d6:lengthi1e4:pathlee"));
    try testing.expectError(error.UnsafePath, metainfo.parse(a, "d4:infod6:lengthi1e4:name2:.." ++ v1_tail ++ "e"));
    try testing.expectError(error.PathConflict, parseV1(a, "d6:lengthi1e4:pathl1:aee" ++ "d6:lengthi1e4:pathl1:aee"));
    // "a" and "a/b", with a name between them in byte order.
    try testing.expectError(error.PathConflict, parseV1(a, "d6:lengthi1e4:pathl1:a1:bee" ++ "d6:lengthi1e4:pathl3:a-bee" ++ "d6:lengthi1e4:pathl1:aee"));
}

test "lengths are bounded and add up" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidFiles, parseV1(a, "d6:lengthi-1e4:pathl1:aee"));
    try testing.expectError(error.TooLarge, parseV1(a, "d6:lengthi9223372036854775807e4:pathl1:aee"));
    try testing.expectError(error.TooLarge, parseV1(a, "d6:lengthi1125899906842624e4:pathl1:aee" ++ "d6:lengthi1e4:pathl1:bee"));
    try testing.expectError(error.InvalidPieces, parseV1(a, "d6:lengthi16385e4:pathl1:aee"));
    try testing.expectError(error.Empty, parseV1(a, "d6:lengthi0e4:pathl1:aee"));
    // Padding alone is not a file.
    try testing.expectError(error.Empty, parseV1(a, "d4:attr1:p6:lengthi1e4:pathl1:aee"));
    try testing.expectError(error.InvalidPieceLength, metainfo.parse(a, "d4:infod6:lengthi1e4:name1:n12:piece lengthi0e6:pieces20:aaaaaaaaaaaaaaaaaaaaee"));
}

/// The reference creator's torrent with one part, which occurs once, put another way.
fn edited(a: std.mem.Allocator, name: []const u8, hybrid: bool, edits: []const [2][]const u8) ![]const u8 {
    var t: []const u8 = for ((try bencode.parse(a, vectors.reference, .{})).list) |c| {
        if (std.mem.eql(u8, c.dict.getString("name").?, name) and (c.dict.getInt("hybrid").? == 1) == hybrid) break c.dict.getString("torrent").?;
    } else unreachable;
    for (edits) |e| {
        try testing.expectEqual(1, std.mem.count(u8, t, e[0]));
        t = try std.mem.replaceOwned(u8, a, t, e[0], e[1]);
    }
    return t;
}

test "one rule of version 2 broken at a time" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version = "12:meta versioni2e";
    _ = try metainfo.parse(a, try edited(a, "one", false, &.{}));
    try testing.expectError(error.UnsupportedVersion, metainfo.parse(a, try edited(a, "one", false, &.{.{ version, "12:meta versioni3e" }})));
    try testing.expectError(error.UnsupportedVersion, metainfo.parse(a, try edited(a, "one", false, &.{.{ version, "12:meta versioni1e" }})));
    try testing.expectError(error.UnsupportedVersion, metainfo.parse(a, try edited(a, "one", true, &.{.{ version, "" }})));
    try testing.expectError(error.InvalidPieces, metainfo.parse(a, try edited(a, "one", false, &.{.{ version, "6:lengthi1e" ++ version }})));
    const layer = "12:piece layersd32:" ++ @as([32]u8, @splat('r')) ++ "0:ee";
    try testing.expectError(error.InvalidPieceLayers, metainfo.parse(a, try edited(a, "one", false, &.{.{ "12:piece layersdee", layer }})));

    const leaf = "d0:d6:lengthi1e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "e";
    const tail = version ++ "4:name1:n12:piece lengthi16384eee";
    _ = try metainfo.parse(a, "d4:infod9:file treed1:a" ++ leaf ++ "ee" ++ tail);
    try testing.expectError(error.InvalidFileTree, metainfo.parse(a, "d4:infod9:file treed1:a" ++ leaf ++ "1:b" ++ leaf ++ "eee" ++ tail));
    // The root of the tree is no file, and there are no directories without files.
    try testing.expectError(error.InvalidFileTree, metainfo.parse(a, "d4:infod9:file tree" ++ leaf ++ "e" ++ tail));
    try testing.expectError(error.InvalidFileTree, metainfo.parse(a, "d4:infod9:file treed1:ade1:b" ++ leaf ++ "ee" ++ tail));
}

test "the halves of a hybrid have to agree" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = "empty-around"; // a, c, e are empty; b has 5 bytes, d one piece of 16384
    _ = try metainfo.parse(a, try edited(a, name, true, &.{}));
    const b = "d6:lengthi5e4:pathl1:bee";
    const pad = "6:lengthi16379e4:pathl4:.pad5:16379ee";
    for ([_][]const [2][]const u8{
        &.{ .{ b, "d6:lengthi6e4:pathl1:bee" }, .{ pad, "6:lengthi16378e4:pathl4:.pad5:16378ee" } },
        &.{.{ b, "d6:lengthi5e4:pathl1:xee" }},
        &.{.{ pad, "6:lengthi16378e4:pathl4:.pad5:16378ee" }},
        &.{.{ "d6:lengthi0e4:pathl1:eee", "" }},
        &.{.{ b, "d4:attr1:x6:lengthi5e4:pathl1:bee" }},
        &.{.{ "5:filesl", "5:filesld6:lengthi0e4:pathl1:0ee" }},
        &.{.{ "5:filesl", "5:filesld4:attr1:p6:lengthi0e4:pathl1:0ee" }},
    }, 0..) |edits, i| {
        errdefer std.debug.print("edit {d}\n", .{i});
        try testing.expectError(error.InconsistentHybrid, metainfo.parse(a, try edited(a, name, true, edits)));
    }
    // Padding behind the last file: up to the end of its piece and no further.
    const last = "d6:lengthi0e4:pathl1:eee";
    for ([_][]const u8{ "", "d4:attr1:p6:lengthi16384e4:pathl4:.pad5:16384ee" }) |more| {
        const m2 = metainfo.parse(a, try edited(a, name, true, &.{.{ last, try std.mem.concat(a, u8, &.{ last, more }) }}));
        if (more.len == 0) _ = try m2 else try testing.expectError(error.InconsistentHybrid, m2);
    }
    // Contents that are right in version 2 and wrong in version 1.
    const m = try metainfo.parse(a, try edited(a, "one", true, &.{}));
    const data = try contents(a, 0, 1);
    try testing.expectEqual(.good, m.check(0, data));
    const wrong = try metainfo.parse(a, try edited(a, "one", true, &.{.{ m.pieces, &@as([20]u8, @splat('x')) }}));
    try testing.expectEqual(.bad, wrong.check(0, data));
}

test "piece layers from elsewhere are taken only if they are right" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ((try bencode.parse(a, vectors.reference, .{})).list) |case| {
        if (!std.mem.eql(u8, case.dict.getString("name").?, "eleven-pieces")) continue;
        const whole = try metainfo.parse(a, case.dict.getString("torrent").?);
        var m = try metainfo.parseInfo(a, whole.info);
        try testing.expect(!m.layersComplete());
        try testing.expectEqual(.unknown, m.check(0, try a.alloc(u8, m.pieceLength(0))));
        const layer = try a.dupe(u8, whole.files[0].layer);
        const root = m.files[0].root.?;
        layer[3] ^= 1;
        try testing.expectError(error.InvalidPieceLayers, m.setLayer(&root, layer));
        layer[3] ^= 1;
        try testing.expectError(error.InvalidPieceLayers, m.setLayer(&root, layer[0 .. layer.len - 32]));
        try testing.expectError(error.InvalidPieceLayers, m.setLayer(&root, layer[0 .. layer.len - 1]));
        try testing.expectError(error.InvalidPieceLayers, m.setLayer(&merkle.zero, layer));
        try testing.expect(!m.layersComplete());
        try m.setLayer(&root, layer);
        try testing.expect(m.layersComplete());
    }
}

test "damaged torrents: refused or consistent, whatever memory there is" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(52);
    const r = prng.random();
    var seeds: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ vectors.reference, vectors.libtorrent }) |pack| {
        for ((try bencode.parse(a, pack, .{})).list) |c| try seeds.append(a, c.dict.getString("torrent").?);
    }
    const memory = try a.alloc(u8, 4 << 20);
    var accepted: usize = 0;
    for (0..30_000) |_| {
        const seed = seeds.items[r.uintLessThan(usize, seeds.items.len)];
        const data = try testing.allocator.dupe(u8, seed);
        defer testing.allocator.free(data);
        var used = data;
        for (0..r.uintLessThan(usize, 4)) |_| {
            const at = r.uintLessThan(usize, used.len);
            switch (r.uintLessThan(u8, 13) / 4) {
                0 => used[at] = r.int(u8),
                1 => used[at] = "0123456789dlei:-./p"[r.uintLessThan(usize, 19)],
                2 => used[at] ^= @as(u8, 1) << r.int(u3),
                else => used = used[0 .. at + 1],
            }
        }
        // Now and then too little memory.
        var fixed: std.heap.FixedBufferAllocator = .init(if (r.uintLessThan(u8, 8) == 0) memory[0..r.uintLessThan(usize, 5000)] else memory);
        const m = metainfo.parse(fixed.allocator(), used) catch continue;
        accepted += 1;
        try consistent(&m, r);
    }
    try testing.expect(accepted > 3000);
}

fn consistent(m: *const metainfo.Metainfo, r: std.Random) !void {
    try testing.expect(m.piece_count > 0);
    for (m.files) |*f| if (!f.padding) try bt.path.check(f.path);
    for (0..20) |_| {
        const piece = r.uintLessThan(u32, m.piece_count);
        const length = m.pieceLength(piece);
        try testing.expect(length > 0 and length <= m.piece_length);
        const begin = r.uintLessThan(u32, length);
        const n = @min(length - begin, 1 + r.uintLessThan(u32, 40_000));
        var sum: u64 = 0;
        var it = m.extents(piece, begin, n);
        while (it.next()) |x| {
            try testing.expect(x.offset + x.length <= m.files[x.file].length);
            sum += x.length;
        }
        try testing.expectEqual(n, sum);
        if (m.v2 != null) _ = m.pieceRoot(piece);
    }
}

// ---- magnet links ----

test "magnet links" {
    var arena = arenaFor(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "magnet:?xt=urn:btih:<40 hex or 32 base32>": both spellings of the bytes 0..19.
    const hex = try bt.magnet.parse(a, "magnet:?xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213&dn=a%20b+c&tr=http%3A%2F%2Ft%2Fa&tr.1=http://u/a&x.pe=[::1]:5&unknown=1");
    var want: [20]u8 = undefined;
    for (&want, 0..) |*b, i| b.* = @intCast(i);
    try testing.expectEqual(want, hex.v1.?);
    try testing.expectEqualStrings("a b c", hex.name);
    try testing.expectEqual(2, hex.trackers.len);
    try testing.expectEqualStrings("http://t/a", hex.trackers[0]);
    try testing.expectEqualStrings("[::1]:5", hex.peers[0]);
    // base64.b32encode(bytes(range(20))) in Python.
    const b32 = try bt.magnet.parse(a, "magnet:?xt=urn:btih:AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT");
    try testing.expectEqual(want, b32.v1.?);
    for ([_][]const u8{
        "",
        "http://x",
        "magnet:?",
        "magnet:?dn=x",
        "magnet:?xt=urn:btih:00",
        "magnet:?xt=urn:btih:00010203040506070809 a0b0c0d0e0f10111213",
        "magnet:?xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213&xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213",
        "magnet:?xt=urn:btmh:1220000102030405060708090a0b0c0d0e0f10111213",
        "magnet:?xt=urn:btmh:1114000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
        "magnet:?xt=urn:btih:AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQ1",
        "magnet:?xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213&dn=%4",
        "magnet:?xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213&dn=%zz",
        "magnet:?xt=urn:btih:000102030405060708090a0b0c0d0e0f10111213&tr=http://a%0d%0ab",
    }) |bad| {
        errdefer std.debug.print("link: {s}\n", .{bad});
        try testing.expectError(error.InvalidMagnet, bt.magnet.parse(a, bad));
    }
}

test "what cannot become a torrent" {
    const a = testing.allocator;
    const Input = bt.create.Input;
    const Case = struct { bt.create.Error, []const Input, bt.create.Options };
    for ([_]Case{
        .{ error.Empty, &.{.{ .path = "a", .length = 0 }}, .{ .name = "n" } },
        .{ error.Empty, &.{}, .{ .name = "n" } },
        .{ error.UnsafePath, &.{.{ .path = "../a", .length = 1 }}, .{ .name = "n" } },
        .{ error.UnsafePath, &.{.{ .path = "a", .length = 1 }}, .{ .name = "a/b" } },
        .{ error.PathConflict, &.{ .{ .path = "a/b", .length = 1 }, .{ .path = "a", .length = 1 } }, .{ .name = "n" } },
        .{ error.InvalidPieceLength, &.{.{ .path = "a", .length = 1 }}, .{ .name = "n", .piece_length = 8192 } },
        .{ error.InvalidPieceLength, &.{.{ .path = "a", .length = 1 }}, .{ .name = "n", .piece_length = 49152 } },
        .{ error.TooManyPieces, &.{.{ .path = "a", .length = 1 << 40 }}, .{ .name = "n", .piece_length = 16384 } },
        .{ error.TooLarge, &.{.{ .path = "a", .length = std.math.maxInt(u64) }}, .{ .name = "n" } },
        .{ error.InvalidTrackers, &.{.{ .path = "a", .length = 1 }}, .{ .name = "n", .trackers = &.{"http://a b"} } },
    }) |c| {
        var inputs: [2]Input = undefined;
        @memcpy(inputs[0..c[1].len], c[1]);
        try testing.expectError(c[0], bt.create.Creator.init(a, inputs[0..c[1].len], c[2]));
    }
    // A file that changes while it is read.
    var one = [_]Input{.{ .path = "a", .length = 5 }};
    var c = try bt.create.Creator.init(a, &one, .{ .name = "n" });
    defer c.deinit();
    try c.write("1234");
    try testing.expectError(error.LengthChanged, c.endFile());
    try testing.expectError(error.LengthChanged, c.write("56"));
}
