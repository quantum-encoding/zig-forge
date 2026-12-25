const std = @import("std");
const delta = @import("root.zig");
const vectors = @import("vectors");
const guard = @import("guard");
const testing = std.testing;
const Allocator = std.mem.Allocator;

fn sumOf(name: []const u8) ![32]u8 {
    var lines = std.mem.splitScalar(u8, vectors.sums, '\n');
    while (lines.next()) |l| {
        if (l.len < 66 or !std.mem.startsWith(u8, l[66..], name)) continue;
        var h: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&h, l[0..64]);
        return h;
    }
    return error.NoSuchSum;
}

/// Decode in parts of `part` bytes; everything lies in memory of its own.
fn unpack(gpa: Allocator, data: []const u8, part: usize) !struct { size: usize, hash: [32]u8 } {
    const in = try gpa.dupe(u8, data);
    defer gpa.free(in);
    const out = try gpa.alloc(u8, part);
    defer gpa.free(out);
    const slice: []const u8 = in;
    var z: delta.Bzip2 = .init(gpa, .of(&slice), 0, in.len);
    defer z.deinit();
    var sha: delta.format.Sha256 = .init(.{});
    var size: usize = 0;
    while (true) {
        const n = try z.read(out);
        sha.update(out[0..n]);
        size += n;
        if (n < out.len) break;
    }
    var h: [32]u8 = undefined;
    sha.final(&h);
    return .{ .size = size, .hash = h };
}

test "what bzip2 packed" {
    for (vectors.bzip2) |v| {
        errdefer std.debug.print("file: {s}\n", .{v.name});
        const want = try sumOf(v.name);
        inline for (.{ testing.allocator, guard.Place.end.allocator(), guard.Place.start.allocator() }) |gpa| {
            for ([_]usize{ 1 << 20, 4099, 7 }) |part| {
                const got = try unpack(gpa, v.data, part);
                try testing.expectEqual(v.size, got.size);
                try testing.expectEqualSlices(u8, &want, &got.hash);
            }
        }
    }
}

test "damaged bzip2" {
    // Every bit of the small ones, and every length: nothing else than the right bytes
    // gets through.
    for (vectors.bzip2) |v| {
        if (v.data.len > 700) continue;
        const b = try testing.allocator.dupe(u8, v.data);
        defer testing.allocator.free(b);
        for (0..8 * b.len) |i| {
            b[i / 8] ^= @as(u8, 1) << @intCast(i % 8);
            defer b[i / 8] ^= @as(u8, 1) << @intCast(i % 8);
            const got = unpack(guard.Place.end.allocator(), b, 5000) catch continue;
            // The level says only how much memory is needed, and a text that repeats can
            // be read from several places.
            errdefer std.debug.print("{s}: bit {d}\n", .{ v.name, i });
            try testing.expectEqualSlices(u8, &(try sumOf(v.name)), &got.hash);
        }
        for (0..b.len) |n| try testing.expectError(error.Truncated, unpack(guard.Place.end.allocator(), b[0..n], 5000));
    }
}

test "each checksum of bzip2 by itself" {
    // Of the only block, and of the whole, which stand in the same place.
    for ([_][]const u8{ vectors.bzip2[0].data, vectors.bzip2[3].data }) |data| {
        const b = try testing.allocator.dupe(u8, data);
        defer testing.allocator.free(b);
        b[13] ^= 1;
        try testing.expectError(error.Corrupt, unpack(testing.allocator, b, 1 << 20));
    }
}

test "blocks that are longer than they may be" {
    for (vectors.too_long_bz2) |b| {
        try testing.expectError(error.Corrupt, unpack(guard.Place.end.allocator(), b, 5000));
        // It is only the length.
        const longer = try testing.allocator.dupe(u8, b);
        defer testing.allocator.free(longer);
        longer[3] = '2';
        try testing.expect((try unpack(testing.allocator, longer, 5000)).size > 100_000);
    }
}

fn patch(gpa: Allocator, old_: []const u8, patch_: []const u8, options: delta.Bsdiff.Options, part: usize) ![]u8 {
    const old = try gpa.dupe(u8, old_);
    defer gpa.free(old);
    const p = try gpa.dupe(u8, patch_);
    defer gpa.free(p);
    const a: []const u8 = old;
    const b: []const u8 = p;
    var x: delta.Bsdiff = try .init(gpa, .of(&a), .of(&b), options);
    defer x.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    while (true) {
        const s = try x.read(try out.addManyAsSlice(testing.allocator, part));
        out.items.len -= part - s.out;
        if (s.done) return out.toOwnedSlice(testing.allocator);
    }
}

const Case = struct { old: []const u8, patch: []const u8, new: []const u8 };
const cases = [_]Case{
    .{ .old = vectors.sqlite_old, .patch = vectors.sqlite_bsdiff, .new = vectors.sqlite_new },
    .{ .old = "x", .patch = vectors.from_tiny_bsdiff, .new = vectors.short },
    .{ .old = vectors.short, .patch = vectors.to_tiny_bsdiff, .new = "x" },
};

test "patches of bsdiff" {
    for (cases) |c| inline for (.{ testing.allocator, guard.Place.end.allocator(), guard.Place.start.allocator() }) |gpa| {
        for ([_]usize{ 1 << 17, 1000, 13 }) |part| {
            const new = try patch(gpa, c.old, c.patch, .{ .expected = .{ .size = c.new.len, .hash = delta.format.hashOf(c.new) } }, part);
            defer testing.allocator.free(new);
            try testing.expectEqualSlices(u8, c.new, new);
        }
    };
}

test "what bsdiff does not check" {
    const gpa = testing.allocator;
    const c = cases[0];
    // Another source: something comes out, and only the expected hash tells.
    const other = try gpa.dupe(u8, c.old);
    defer gpa.free(other);
    for (other) |*x| x.* +%= 1;
    const wrong = try patch(gpa, other, c.patch, .{}, 1 << 17);
    defer gpa.free(wrong);
    const expected: delta.Expected = .{ .size = c.new.len, .hash = delta.format.hashOf(c.new) };
    try testing.expectError(error.WrongResult, patch(gpa, other, c.patch, .{ .expected = expected }, 1 << 17));
    try testing.expectError(error.Unexpected, patch(gpa, c.old, c.patch, .{ .expected = .{ .size = 1, .hash = expected.hash } }, 1 << 17));
    try testing.expectError(error.TooLarge, patch(gpa, c.old, c.patch, .{ .result_max = c.new.len - 1 }, 1 << 17));
}

test "damaged patches of bsdiff" {
    const gpa = testing.allocator;
    for (cases[1..]) |c| {
        const expected: delta.Expected = .{ .size = c.new.len, .hash = delta.format.hashOf(c.new) };
        const p = try gpa.dupe(u8, c.patch);
        defer gpa.free(p);
        // Smaller blocks do as well for these, and need a ninth of the memory.
        var at: usize = 32;
        for ([_]usize{ 8, 16, 32 }) |len| {
            p[at + 3] = '1';
            if (len < 32) at += @intCast(std.mem.readInt(u64, p[len..][0..8], .little));
        }
        for (0..p.len) |i| {
            const x = ([_]u8{ 1, 0x80, 0xff })[i % 3];
            p[i] ^= x;
            defer p[i] ^= x;
            const new = patch(guard.Place.end.allocator(), c.old, p, .{ .expected = expected, .result_max = 1 << 20 }, 4096) catch continue;
            defer gpa.free(new);
            try testing.expectEqualSlices(u8, c.new, new);
        }
        for (0..p.len) |n| if (patch(guard.Place.end.allocator(), c.old, p[0..n], .{ .expected = expected }, 4096)) |new| {
            defer gpa.free(new);
            // Only the end of a stream that is not needed any more may be missing.
            try testing.expectEqualSlices(u8, c.new, new);
        } else |_| {};
    }
}

test "headers that lie" {
    const gpa = testing.allocator;
    const c = cases[1];
    const p = try gpa.dupe(u8, c.patch);
    defer gpa.free(p);
    for ([_]usize{ 8, 16, 24 }) |at| {
        const was = p[at..][0..8].*;
        for ([_]u64{ std.math.maxInt(u64), 1 << 63, (1 << 63) + 1, (1 << 63) - 1, p.len, p.len - 31 }) |v| {
            std.mem.writeInt(u64, p[at..][0..8], v, .little);
            if (patch(gpa, c.old, p, .{ .result_max = 1 << 20, .expected = .{ .size = c.new.len, .hash = delta.format.hashOf(c.new) } }, 4096)) |new| {
                gpa.free(new);
                return error.Accepted;
            } else |_| {}
        }
        p[at..][0..8].* = was;
    }
    try testing.expectError(error.NotPatch, patch(gpa, c.old, "BSDIFF4", .{}, 16));
    try testing.expectError(error.NotPatch, patch(gpa, c.old, "BSDIFN40", .{}, 16));
    try testing.expectError(error.Truncated, patch(gpa, c.old, p[0..31], .{}, 16));
}

test "controls that give nothing, or too much" {
    const old: []const u8 = "ab";
    for ([_][]const u8{ vectors.idle_bsdiff, vectors.too_idle_bsdiff, vectors.copies_more_bsdiff, vectors.adds_more_bsdiff }, 0..) |p, i| {
        var b: delta.Bsdiff = try .init(testing.allocator, .of(&old), .of(&p), .{});
        defer b.deinit();
        var out: [9]u8 = undefined;
        if (i > 0) {
            try testing.expectError(error.Corrupt, b.read(&out));
        } else {
            const s = try b.read(&out);
            try testing.expect(s.done);
            try testing.expectEqualStrings("bc", out[0..s.out]);
        }
    }
}
