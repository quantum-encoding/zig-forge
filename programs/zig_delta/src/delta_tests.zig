const std = @import("std");
const zstd = @import("zstd");
const delta = @import("root.zig");
const differences = @import("differences.zig");
const vectors = @import("vectors");
const guard = @import("guard");
const format = delta.format;
const testing = std.testing;
const Allocator = std.mem.Allocator;

/// Apply with every buffer in memory of its own, `in` and `out` bytes at a time.
fn apply(gpa: Allocator, old_: []const u8, patch: []const u8, options: delta.Applier.Options, in: usize, out: usize) ![]u8 {
    const old = try gpa.dupe(u8, old_);
    defer gpa.free(old);
    const source: []const u8 = old;
    var a: delta.Applier = try .init(gpa, .of(&source), options);
    defer a.deinit();
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    const room = try gpa.alloc(u8, out);
    defer gpa.free(room);
    var from: usize = 0;
    var done = false;
    while (true) {
        const n = @min(in, patch.len - from);
        const piece = try gpa.dupe(u8, patch[from..][0..n]);
        defer gpa.free(piece);
        const s = a.apply(piece, room) catch |e| {
            // It stays so.
            try testing.expectError(e, a.apply(piece, room));
            try testing.expectError(e, a.finish());
            return e;
        };
        try testing.expect(s.in <= n and s.out <= out);
        from += s.in;
        try all.appendSlice(testing.allocator, room[0..s.out]);
        done = s.done;
        if (s.in == 0 and s.out == 0 and from == patch.len) {
            try a.finish();
            try testing.expect(done);
            return all.toOwnedSlice(testing.allocator);
        }
    }
}

fn expectApplies(old: []const u8, patch: []const u8, new: []const u8) !void {
    const expected: delta.Expected = .{ .size = new.len, .hash = format.hashOf(new) };
    inline for (.{ testing.allocator, guard.Place.end.allocator(), guard.Place.start.allocator() }) |gpa| {
        for ([_][2]usize{ .{ 1 << 20, 1 << 20 }, .{ 100, 333 }, .{ 1 << 20, 7 }, .{ 1, 4096 } }) |p| {
            if (p[0] == 1 and patch.len > 2000) continue;
            const got = try apply(gpa, old, patch, .{ .expected = expected }, p[0], p[1]);
            defer testing.allocator.free(got);
            try testing.expectEqualSlices(u8, new, got);
        }
    }
}

test "patches of the second implementation" {
    try expectApplies(vectors.sqlite_old, vectors.sqlite_zdelta, vectors.sqlite_new);
    try expectApplies("", vectors.from_empty_zdelta, vectors.short);
    try expectApplies(vectors.short, vectors.to_empty_zdelta, "");
}

test "there and back" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{
        .{ vectors.sqlite_old, vectors.sqlite_new },
        .{ vectors.sqlite_new, vectors.sqlite_new },
        .{ "", vectors.short },
        .{ vectors.short, "" },
        .{ "", "" },
        .{ "a", "b" },
    }) |c| {
        const p = try delta.diff(gpa, c[0], c[1], .{ .level = 3 });
        defer gpa.free(p);
        try expectApplies(c[0], p, c[1]);
    }
    const same = try delta.diff(gpa, vectors.sqlite_new, vectors.sqlite_new, .{});
    defer gpa.free(same);
    try testing.expect(same.len < 200);
}

test "more than a segment holds" {
    // Extra bytes for several segments in one piece, and more pieces than fit one.
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    const old = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(old);
    r.bytes(old);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    r.bytes(try new.addManyAsSlice(gpa, (5 << 19) + 77));
    for (0..70_000) |_| {
        try new.appendSlice(gpa, old[r.uintAtMost(usize, old.len - 24)..][0..24]);
        try new.append(gpa, r.int(u8));
    }
    const p = try delta.diff(gpa, old, new.items, .{ .level = 1 });
    defer gpa.free(p);
    // Two megabytes and a half cannot be made smaller; the rest is mostly controls.
    try testing.expect(p.len < 3_400_000);
    const got = try delta.applyAlloc(gpa, old, p, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, new.items, got);
}

test "guarded: making a patch" {
    inline for (.{ guard.Place.end, guard.Place.start }) |place| {
        const gpa = comptime place.allocator();
        for ([_]usize{ 0, 1, 2, 31, 33, 5000 }) |n| {
            const old = try gpa.dupe(u8, vectors.sqlite_old[0..n]);
            defer gpa.free(old);
            const new = try gpa.dupe(u8, vectors.sqlite_new[0 .. n + n / 3]);
            defer gpa.free(new);
            const p = try delta.diff(gpa, old, new, .{ .level = 3, .window_log = 15 });
            defer gpa.free(p);
            const got = try delta.applyAlloc(testing.allocator, old, p, .{});
            defer testing.allocator.free(got);
            try testing.expectEqualSlices(u8, new, got);
        }
    }
}

test "damaged patches" {
    const gpa = testing.allocator;
    const old = vectors.sqlite_old[0..4000];
    const new = vectors.sqlite_new[100..3500];
    const p = try delta.diff(gpa, old, new, .{ .window_log = 12 });
    defer gpa.free(p);
    // Making room for a full window each time would take most of the time.
    const small: delta.Applier.Options = .{ .window_log_max = 12 };
    for (0..8 * p.len) |i| {
        // All bits of the header, and one of each byte behind it.
        if (i / 8 >= format.header_len and i % 8 != i / 8 % 8) continue;
        p[i / 8] ^= @as(u8, 1) << @intCast(i % 8);
        defer p[i / 8] ^= @as(u8, 1) << @intCast(i % 8);
        const got = apply(guard.Place.end.allocator(), old, p, small, 1 << 20, 1 << 12) catch |e| {
            try testing.expect(e == error.Corrupt or e == error.NotPatch or e == error.Truncated or e == error.Trailing or e == error.WrongResult or e == error.WindowTooLarge);
            continue;
        };
        defer gpa.free(got);
        // Not all bits of a compressed frame mean something, but none makes another file.
        try testing.expect(i / 8 >= format.header_len);
        try testing.expectEqualSlices(u8, new, got);
    }
    for (0..p.len) |n| try testing.expectError(error.Truncated, apply(gpa, old, p[0..n], small, 1 << 20, 1 << 12));
}

test "the wrong file, the wrong hash, too much" {
    const gpa = testing.allocator;
    const old = vectors.sqlite_old;
    const new = vectors.sqlite_new;
    const p = vectors.sqlite_zdelta;
    const other = try gpa.dupe(u8, old);
    defer gpa.free(other);
    other[other.len - 1] ^= 1;
    try testing.expectError(error.WrongSource, apply(gpa, other, p, .{}, 1 << 20, 1 << 20));
    try testing.expectError(error.WrongSource, apply(gpa, old[1..], p, .{}, 1 << 20, 1 << 20));
    var hash = format.hashOf(new);
    try testing.expectError(error.Unexpected, apply(gpa, old, p, .{ .expected = .{ .size = new.len + 1, .hash = hash } }, 1 << 20, 1 << 20));
    hash[31] ^= 1;
    try testing.expectError(error.Unexpected, apply(gpa, old, p, .{ .expected = .{ .size = new.len, .hash = hash } }, 1 << 20, 1 << 20));
    try testing.expectError(error.TooLarge, apply(gpa, old, p, .{ .result_max = new.len - 1 }, 1 << 20, 1 << 20));
    try testing.expectError(error.WindowTooLarge, apply(gpa, old, p, .{ .window_log_max = 12 }, 1 << 20, 1 << 20));
    const longer = try std.mem.concat(gpa, u8, &.{ p, "x" });
    defer gpa.free(longer);
    for ([_]usize{ 1 << 20, 999 }) |in| try testing.expectError(error.Trailing, apply(gpa, old, longer, .{}, in, 1 << 20));
}

test "copies from both ends, after much was learned" {
    const gpa = testing.allocator;
    const old = vectors.sqlite_old[0..3000];
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    for (0..12) |k| {
        const from = new.items.len;
        try new.appendSlice(gpa, old);
        const n = new.items[from..];
        // Near the ends, but not so that the ends are not worth copying.
        n[2] +%= 1;
        n[n.len - 3] +%= 1;
        var i: usize = 20 + k;
        while (i < n.len - 20) : (i += 40) n[i] +%= @intCast(1 + i % 3);
    }
    const p = try delta.diff(gpa, old, new.items, .{ .window_log = 15 });
    defer gpa.free(p);
    const got = try delta.applyAlloc(gpa, old, p, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, new.items, got);
}

test "nothing comes out before the source was found right" {
    const old: []const u8 = vectors.sqlite_new;
    var a: delta.Applier = try .init(testing.allocator, .of(&old), .{});
    defer a.deinit();
    var out: [100]u8 = @splat(0);
    try testing.expectError(error.WrongSource, a.apply(vectors.sqlite_zdelta, &out));
    try testing.expectEqualSlices(u8, &@as([100]u8, @splat(0)), &out);
}

/// A segment as it is in the frame. `counts` stands for the right numbers in its head.
const Body = struct {
    pieces: u32 = 1,
    controls: []const u8,
    extra: []const u8 = "",
    /// Null for two zeros, coded, for the start of `old`.
    differences: ?[]const u8 = null,
    counts: ?[3]u32 = null,

    fn write(b: Body, gpa: Allocator) ![]u8 {
        const zeros = try coded(gpa, "abcdefgh", 0, &.{ 0, 0 });
        defer gpa.free(zeros);
        const d = b.differences orelse zeros;
        const n = b.counts orelse [3]u32{ @intCast(b.controls.len), @intCast(b.extra.len), @intCast(d.len) };
        const head: format.Segment = .{ .pieces = b.pieces, .controls = n[0], .extra = n[1], .differences = n[2] };
        return std.mem.concat(gpa, u8, &.{ &head.write(), b.controls, b.extra, d });
    }
};

/// The differences `d` to the source from `at` on, as one piece at the start of the result.
fn coded(gpa: Allocator, old: []const u8, at: usize, d: []const u8) ![]u8 {
    const m: *differences.Model = try .create(gpa);
    defer m.destroy(gpa);
    var c: differences.Coder(.encode) = .{ .gpa = gpa };
    defer c.out.deinit(gpa);
    const o = try gpa.alloc(u8, d.len + 2 * differences.margin);
    defer gpa.free(o);
    differences.around(o, old, at, d.len);
    const given = try gpa.dupe(u8, d);
    defer gpa.free(given);
    m.piece(@intCast(at));
    m.code(.encode, &c, o, at, given);
    c.end();
    return c.out.toOwnedSlice(gpa);
}

/// A patch from "abcdefgh" with a right header around any body.
fn expectBody(want: ?anyerror, new: []const u8, bodies: []const Body) !void {
    const gpa = testing.allocator;
    const old = "abcdefgh";
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    for (bodies) |b| {
        const x = try b.write(gpa);
        defer gpa.free(x);
        try all.appendSlice(gpa, x);
    }
    const h: format.Header = .{ .source_size = old.len, .source_hash = format.hashOf(old), .result_size = new.len, .result_hash = format.hashOf(new) };
    const z = try zstd.compressAlloc(gpa, all.items, .{});
    defer gpa.free(z);
    const p = try std.mem.concat(gpa, u8, &.{ &h.write(), z });
    defer gpa.free(p);
    for ([_]usize{ 1 << 20, 1 }) |n| {
        const got = apply(guard.Place.end.allocator(), old, p, .{}, n, 1 << 12);
        if (want) |e| {
            try testing.expectError(e, got);
        } else {
            const x = try got;
            defer gpa.free(x);
            try testing.expectEqualSlices(u8, new, x);
        }
    }
}

test "every rule of the body" {
    const fine: Body = .{ .controls = "\x02\x00\x00" };
    const only: Body = .{ .controls = "\x00\x01\x00", .extra = "X", .differences = "" };
    try expectBody(null, "ab", &.{fine});
    try expectBody(null, "Xab", &.{ only, fine });
    try expectBody(null, "abX", &.{.{ .controls = "\x02\x01\x00", .extra = "X" }});
    // A seek to the very end and back.
    try expectBody(null, "Xab", &.{ .{ .controls = "\x00\x01\x10", .extra = "X", .differences = "" }, .{ .controls = "\x02\x00\x0f" } });

    const Rule = struct { []const u8, Body };
    for ([_]Rule{
        // No pieces; too many; more of anything than a segment has.
        .{ "ab", .{ .pieces = 0, .controls = "" } },
        .{ "ab", .{ .pieces = 65537, .controls = "\x02\x00\x00" } },
        .{ "ab", .{ .controls = "\x02\x00\x00", .counts = .{ 3, 0, 1 << 20 } } },
        .{ "ab", .{ .controls = "\x02\x00\x00", .counts = .{ 0xffffffff, 1, 5 } } },
        .{ "ab", .{ .controls = "\x02\x00\x00", .counts = .{ 3, 0xffffffff, 5 } } },
        // The controls end too early or too late.
        .{ "ab", .{ .controls = "\x02\x00" } },
        .{ "ab", .{ .controls = "\x02\x00\x00\x00" } },
        // A longer way to write a number.
        .{ "ab", .{ .controls = "\x82\x00\x00\x00" } },
        // Extra bytes that no piece has, or that are missing.
        .{ "ab", .{ .controls = "\x02\x00\x00", .extra = "X" } },
        .{ "abX", .{ .controls = "\x02\x01\x00" } },
        // A piece of nothing.
        .{ "ab", .{ .pieces = 2, .controls = "\x00\x02\x00\x00\x00\x00" } },
        // Before the source, behind it, and out of it.
        .{ "ab", .{ .controls = "\x02\x00\x01" } },
        .{ "ab", .{ .controls = "\x02\x00\x12" } },
        .{ "ab", .{ .controls = "\x02\x00\x0e" } },
        .{ "X", .{ .controls = "\x00\x01\x12", .extra = "X", .differences = "" } },
        // More than the result has, in one number and in the sum.
        .{ "ab", .{ .controls = "\x03\x00\x00" } },
        .{ "ab", .{ .controls = "\x02\x01\x00", .extra = "X" } },
        .{ "ab", .{ .pieces = 2, .controls = "\x02\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01\x00\x00\x00\x00" } },
        // Differences that are missing, that nothing copies, and too many or too few.
        .{ "ab", .{ .controls = "\x02\x00\x00", .differences = "" } },
        .{ "X", .{ .controls = "\x00\x01\x00", .extra = "X", .differences = "\x00" } },
        .{ "ab", .{ .controls = "\x02\x00\x00", .differences = "\xff\xff\xff" } },
        .{ "ab", .{ .controls = "\x02\x00\x00", .differences = "\xff\xff\xff\xff\xff\xff\xff\xff" } },
    }, 0..) |rule, i| {
        errdefer std.debug.print("rule {d}\n", .{i});
        try expectBody(error.Corrupt, rule[0], &.{rule[1]});
    }
    // The frame ends too early or too late.
    try expectBody(error.Corrupt, "ab", &.{});
    try expectBody(error.Corrupt, "abX", &.{fine});
    try expectBody(error.Corrupt, "ab", &.{ fine, only });
    // Outside of the source the model sees zeros, at both ends.
    const first = try coded(testing.allocator, "abcdefgh", 0, &.{ 1, 1, 1 });
    defer testing.allocator.free(first);
    try expectBody(null, "bcd", &.{.{ .controls = "\x03\x00\x00", .differences = first }});
    const last = try coded(testing.allocator, "abcdefgh", 5, &.{ 1, 1, 1 });
    defer testing.allocator.free(last);
    try expectBody(null, "ghi", &.{.{ .controls = "\x03\x00\x0a", .differences = last }});
    const d = try coded(testing.allocator, "abcdefgh", 0, &.{ 0, 1 });
    defer testing.allocator.free(d);
    try expectBody(error.WrongResult, "ab", &.{.{ .controls = "\x02\x00\x00", .differences = d }});
}

test "differences there and back" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const old = try gpa.alloc(u8, 5000);
    defer gpa.free(old);
    const d = try gpa.alloc(u8, old.len);
    defer gpa.free(d);
    // Of nothing, of everything, and of what the coder thinks impossible: long calm, then not.
    for ([_]u32{ 0, 1, 20, 200, 1000 }) |often| for (0..6) |_| {
        r.bytes(old);
        for (d) |*x| x.* = if (r.uintLessThan(u32, 1000) < often) r.int(u8) else 0;
        const n = r.intRangeAtMost(usize, 1, d.len);
        const at = r.uintAtMost(usize, old.len - n);
        const c = try coded(gpa, old, at, d[0..n]);
        defer gpa.free(c);
        const m: *differences.Model = try .create(gpa);
        defer m.destroy(gpa);
        const o = try gpa.alloc(u8, n + 2 * differences.margin);
        defer gpa.free(o);
        differences.around(o, old, at, n);
        const got = try gpa.alloc(u8, n);
        defer gpa.free(got);
        var dec: differences.Coder(.decode) = .init(c);
        m.piece(@intCast(at));
        m.code(.decode, &dec, o, at, got);
        try testing.expectEqualSlices(u8, d[0..n], got);
        try testing.expect(!dec.short and dec.at == c.len);
        if (often == 0) try testing.expect(c.len < 60);
    };
}
