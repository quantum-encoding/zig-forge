//! Every buffer, of the caller's and of the library's own, between pages that may not be
//! touched: no byte outside is read or written, and the results are the same.

const std = @import("std");
const zstd = @import("root.zig");
const vectors = @import("vectors");
const guard = @import("guard");
const testing = std.testing;

const Outcome = struct {
    bytes: usize = 0,
    hash: u64 = 0,
    failure: ?anyerror = null,

    fn expectSame(a: Outcome, b: Outcome) !void {
        try testing.expectEqual(a.bytes, b.bytes);
        try testing.expectEqual(a.hash, b.hash);
        try testing.expectEqualStrings(if (a.failure) |e| @errorName(e) else "", if (b.failure) |e| @errorName(e) else "");
    }
};

/// Pieces of at most `most` bytes, each in memory of its own; 0 for all at once.
fn drive(gpa: std.mem.Allocator, d: anytype, data: []const u8, most: usize) !Outcome {
    var hash: std.hash.XxHash64 = .init(0);
    var x: Outcome = .{};
    var from: usize = 0;
    const out = try gpa.alloc(u8, if (most == 0) 1 << 18 else most);
    defer gpa.free(out);
    while (true) {
        const n = if (most == 0) data.len - from else @min(most, data.len - from);
        const in = try gpa.dupe(u8, data[from..][0..n]);
        defer gpa.free(in);
        const s = d.decode(in, out) catch |e| {
            x.failure = e;
            break;
        };
        hash.update(out[0..s.out]);
        x.bytes += s.out;
        from += s.in;
        if (from == data.len and s.in == 0 and s.out == 0 and !s.frame_end) {
            d.finish() catch |e| {
                x.failure = e;
            };
            break;
        }
    }
    x.hash = hash.final();
    return x;
}

const Dict = union(enum) { none, trained: []const u8, raw: []const u8 };

fn decodeZstd(gpa: std.mem.Allocator, data: []const u8, most: usize, room: ?usize, dict: Dict) !Outcome {
    const db: []u8 = switch (dict) {
        .none => &.{},
        inline else => |b| try gpa.dupe(u8, b),
    };
    defer gpa.free(db);
    var x: zstd.Dictionary = if (dict == .trained) try .init(gpa, db) else .raw(db);
    defer if (dict == .trained) x.deinit(gpa);
    var d: zstd.Decoder = try .init(gpa, .{ .checksum = .ignore, .window_max = 1 << 24, .dictionaries = if (dict == .none) &.{} else &.{&x} });
    defer d.deinit();
    const n = room orelse return drive(gpa, &d, data, most);
    const in = try gpa.dupe(u8, data);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, n);
    defer gpa.free(out);
    const got = d.decodeAll(in, out) catch |e| return .{ .failure = e };
    return .{ .bytes = got, .hash = std.hash.XxHash64.hash(0, out[0..got]) };
}

fn expectGuardedZstd(name: []const u8, data: []const u8, dict: Dict) !void {
    errdefer std.debug.print("file: {s}\n", .{name});
    const want = try decodeZstd(testing.allocator, data, 0, null, dict);
    inline for (.{ guard.Place.end, guard.Place.start }) |p| {
        const gpa = comptime p.allocator();
        try want.expectSame(try decodeZstd(gpa, data, 0, null, dict));
        // The order of errors may differ in pieces, and the bytes given out before one.
        const pieces = try decodeZstd(gpa, data, 1000, null, dict);
        try testing.expectEqual(want.failure == null, pieces.failure == null);
        // Exactly the room that is needed, and what is left when there is much.
        for ([_]usize{ want.bytes, want.bytes + 7, 1 << 18 }) |room| {
            const x = try decodeZstd(gpa, data, 0, room, dict);
            if (want.failure == null and room >= want.bytes) try want.expectSame(x);
            if (want.failure != null) try testing.expect(x.failure != null);
        }
    }
}

test "a sequence without literals at the end of the input" {
    if (!guard.supported) return error.SkipZigTest;
    const v = vectors.crafted[0];
    const x = try zstd.decompressAlloc(testing.allocator, v.data, 64, .{});
    defer testing.allocator.free(x);
    try testing.expectEqualStrings("abcdefghijklmnopmno", x);
    try expectGuardedZstd(v.name, v.data, .none);
}

test "guarded: frames" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ vectors.golden, vectors.golden_errors, vectors.corpus }) |all| for (all) |v| try expectGuardedZstd(v.name, v.data, .none);
}

test "guarded: damaged frames" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ vectors.damaged_zstd, vectors.strict_zstd }) |all| for (all) |v| try expectGuardedZstd(v.name, v.data, .none);
}

test "guarded: dictionaries" {
    if (!guard.supported) return error.SkipZigTest;
    const a = vectors.dictionary;
    const b = vectors.raw_dictionary;
    try expectGuardedZstd("trained", a.data, .{ .trained = a.dictionary });
    try expectGuardedZstd("raw", b.data, .{ .raw = b.dictionary });
    // Frames that never asked for one reach into it when they are damaged.
    for (vectors.damaged_zstd) |v| try expectGuardedZstd(v.name, v.data, .{ .raw = b.dictionary });
}

fn decodeXz(gpa: std.mem.Allocator, data: []const u8, most: usize) !Outcome {
    var d: zstd.Xz = try .init(gpa, .{ .checksum = .ignore });
    defer d.deinit();
    return drive(gpa, &d, data, most);
}

test "guarded: .xz" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ vectors.xz, vectors.xz_filters, vectors.damaged_xz }) |all| for (all) |v| {
        errdefer std.debug.print("file: {s}\n", .{v.name});
        const want = try decodeXz(testing.allocator, v.data, 0);
        inline for (.{ guard.Place.end, guard.Place.start }) |p| {
            const gpa = comptime p.allocator();
            try want.expectSame(try decodeXz(gpa, v.data, 0));
            const pieces = try decodeXz(gpa, v.data, 1000);
            try testing.expectEqual(want.failure == null, pieces.failure == null);
        }
    };
}

/// The frame of `plain`, given in pieces that have memory of their own.
fn encode(gpa: std.mem.Allocator, plain: []const u8, most: usize, dict: []const u8, options: zstd.Encoder.Options) ![]u8 {
    const db = try gpa.dupe(u8, dict);
    defer gpa.free(db);
    var x: zstd.Dictionary = .raw(db);
    var o = options;
    if (dict.len > 0) o.dictionary = &x;
    var e: zstd.Encoder = try .init(gpa, o);
    defer e.deinit();
    const out = try gpa.alloc(u8, 1000);
    defer gpa.free(out);
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(testing.allocator);
    var from: usize = 0;
    while (true) {
        const n = @min(most, plain.len - from);
        const in = try gpa.dupe(u8, plain[from..][0..n]);
        defer gpa.free(in);
        const last = from + n == plain.len;
        const s = try e.encode(in, out, if (last) .end else .run);
        from += s.in;
        try all.appendSlice(testing.allocator, out[0..s.out]);
        if (last and s.done) return all.toOwnedSlice(testing.allocator);
    }
}

test "guarded: the encoder" {
    if (!guard.supported) return error.SkipZigTest;
    const text = vectors.dictionary.want;
    const mixed = try std.mem.concat(testing.allocator, u8, &.{ text, vectors.corpus[0].data, text, &@as([300]u8, @splat(0)), text[0..999] });
    defer testing.allocator.free(mixed);
    for ([_]i32{ -5, 1, 2, 3, 4, 5, 6, 7, 9, 12, 13, 15, 16, 18, 19, 22 }) |level| {
        for ([_]usize{ 0, 1, 3, 4, 7, 8, 9, 15, 16, 17, 31, 33, 200, mixed.len }) |n| {
            for ([_][]const u8{ "", text[0..9], text }) |dict| {
                errdefer std.debug.print("level {d}, {d} bytes, dictionary of {d}\n", .{ level, n, dict.len });
                const plain = mixed[mixed.len - n ..];
                const long = n == mixed.len and dict.len != 9;
                const options: zstd.Encoder.Options = .{ .level = level, .content_size = n, .window_log = if (n > 200) 12 else null, .long = long };
                const want = try encode(testing.allocator, plain, 1700, dict, options);
                defer testing.allocator.free(want);
                inline for (.{ guard.Place.end, guard.Place.start }) |p| {
                    const got = try encode(comptime p.allocator(), plain, 1700, dict, options);
                    defer testing.allocator.free(got);
                    try testing.expect(std.mem.eql(u8, want, got));
                }
                const back = try decodeZstd(testing.allocator, want, 0, n, if (dict.len > 0) .{ .raw = dict } else .none);
                try testing.expectEqual(null, back.failure);
                try testing.expectEqual(std.hash.XxHash64.hash(0, plain), back.hash);
            }
        }
    }
}
