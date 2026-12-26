//! The .xz decoder against the test files of XZ Utils: see vectors/README.md.

const std = @import("std");
const zstd = @import("root.zig");
const vectors = @import("vectors");
const testing = std.testing;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Xz = zstd.Xz;

/// Decode in pieces of `n` bytes in and `m` out.
fn decode(data: []const u8, n: usize, m: usize, options: Xz.Options) ![]u8 {
    const gpa = testing.allocator;
    var d: Xz = try .init(gpa, options);
    defer d.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var from: usize = 0;
    while (true) {
        const s = try d.decode(data[from..][0..@min(n, data.len - from)], try out.addManyAsSlice(gpa, m));
        out.items.len -= m - s.out;
        from += s.in;
        if (s.in == 0 and s.out == 0 and !s.frame_end and from == data.len) break;
    }
    try d.finish();
    return out.toOwnedSlice(gpa);
}

const pieces = [_][2]usize{ .{ 1 << 20, 1 << 20 }, .{ 1, 1 << 16 }, .{ 977, 13 } };

fn expectDecodes(v: vectors.File, options: Xz.Options) !void {
    errdefer std.debug.print("file: {s}\n", .{v.name});
    for (pieces) |p| {
        const out = try decode(v.data, p[0], p[1], options);
        defer testing.allocator.free(out);
        var hash: [32]u8 = undefined;
        Sha256.hash(out, &hash, .{});
        try testing.expectEqualStrings(v.sha256, &std.fmt.bytesToHex(hash, .lower));
    }
}

fn expectFails(want: anyerror, name: []const u8, data: []const u8, options: Xz.Options) !void {
    errdefer std.debug.print("file: {s}\n", .{name});
    for (pieces) |p| try testing.expectError(want, decode(data, p[0], p[1], options));
}

test "files of XZ Utils: good, bad and unsupported" {
    var good: usize = 0;
    for (vectors.xz) |v| {
        const name = v.name["xz/".len..];
        if (std.mem.startsWith(u8, name, "good-")) {
            try expectDecodes(v, .{});
            good += 1;
            continue;
        }
        try expectFails(if (std.mem.startsWith(u8, name, "unsupported-"))
            error.Unsupported
        else if (std.mem.startsWith(u8, name, "bad-1-check-"))
            error.ChecksumMismatch
        else if (std.mem.eql(u8, name, "bad-0-header_magic.xz"))
            error.NotXz
        else if (std.mem.eql(u8, name, "bad-0-empty-truncated.xz") or std.mem.eql(u8, name, "bad-0pad-empty.xz"))
            error.Truncated
        else
            error.Corrupt, v.name, v.data, .{});
    }
    try testing.expectEqual(22, good);
}

test "every branch filter, with Delta and a start offset" {
    try testing.expectEqual(8, vectors.xz_filters.len);
    for (vectors.xz_filters) |v| try expectDecodes(v, .{});
}

test "damaged files that xz refuses, for each check here" {
    try testing.expect(vectors.damaged_xz.len >= 80);
    for (vectors.damaged_xz) |v| {
        for (pieces) |p| {
            const x = decode(v.data, p[0], p[1], .{ .checksum = .ignore }) catch continue;
            testing.allocator.free(x);
            std.debug.print("file: {s}\n", .{v.name});
            return error.Accepted;
        }
    }
}

test "a check of an unknown kind can be ignored" {
    for (vectors.xz) |v| if (std.mem.eql(u8, v.name, "xz/unsupported-check.xz")) {
        const out = try decode(v.data, 100, 100, .{ .checksum = .ignore });
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("Hello\nWorld!\n", out);
    };
}

test "the memory limit holds, and tells what is needed" {
    const v = for (vectors.xz) |v| {
        if (std.mem.eql(u8, v.name, "xz/good-1-check-crc32.xz")) break v;
    } else unreachable;
    var d: Xz = try .init(testing.allocator, .{ .memory_max = Xz.memory_fixed + 4096 });
    defer d.deinit();
    var out: [100]u8 = undefined;
    try testing.expectError(error.MemoryLimit, d.decode(v.data, &out));
    // `xz -lvv` says "--lzma2=dict=64KiB".
    try testing.expectEqual(Xz.memory_fixed + (64 << 10), d.needed);
    d.options.memory_max = d.needed;
    d.reset();
    const s = try d.decode(v.data, &out);
    try testing.expectEqualStrings("Hello\nWorld!\n", out[0..s.out]);

    // One that tells its size needs no more than that.
    const small = for (vectors.xz) |x| {
        if (std.mem.eql(u8, x.name, "xz/good-1-block_header-3.xz")) break x;
    } else unreachable;
    const got = try decode(small.data, 100, 100, .{ .memory_max = Xz.memory_fixed + 13 });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Hello\nWorld!\n", got);
}

/// Adds up all that was ever asked for.
const Counted = struct {
    total: usize = 0,

    fn allocator(c: *Counted) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counted = @ptrCast(@alignCast(p));
        c.total += n;
        return testing.allocator.rawAlloc(n, a, ra);
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, a, ra);
    }
};

test "memory for dictionaries is kept from one block to the next" {
    const chunk = "\x01\x00\x04hello\x00";
    // 1.5 MiB and 1 MiB by turns; then the size of each block, one more than that before.
    const turns = [2][]const u8{ blockOf("\x00\x21\x01\x11", chunk), blockOf("\x00\x21\x01\x10", chunk) };
    const sizes = comptime blk: {
        var s: [100][]const u8 = undefined;
        for (&s, 0..) |*x, i| x.* = blockOf("\x80" ++ [2]u8{ 0x80 | i, 8 } ++ "\x21\x01\x28", chunk);
        break :blk s;
    };
    for ([_][]const []const u8{ &turns, &sizes }, [_]usize{ 3 << 19, 1 << 12 }) |blocks, most| {
        var counted: Counted = .{};
        var d: Xz = try .init(counted.allocator(), .{});
        defer d.deinit();
        const before = counted.total;
        for (0..100) |i| {
            var out: [64]u8 = undefined;
            const s = try d.decode(blocks[i % blocks.len][0 .. 12 + 12 + 8], &out);
            try testing.expectEqualStrings("hello", out[0..s.out]);
            d.reset();
        }
        try testing.expect(counted.total - before <= most);
    }
}

test "every cut is noticed" {
    for (vectors.xz) |v| {
        if (!std.mem.eql(u8, v.name, "xz/good-2-lzma2.xz")) continue;
        for (1..v.data.len) |n| try testing.expectError(error.Truncated, decode(v.data[0..n], 1000, 1000, .{}));
    }
}

test "the first byte of LZMA data is 0" {
    const v = vectors.xz_filters[0];
    const b = try testing.allocator.dupe(u8, v.data);
    defer testing.allocator.free(b);
    // After the stream header, the block header, and six bytes of the first chunk.
    const at = 12 + (@as(usize, b[12]) + 1) * 4 + 6;
    try testing.expectEqual(0xe0, b[at - 6] & 0xe0);
    try testing.expectEqual(0, b[at]);
    b[at] = 1;
    try testing.expectError(error.Corrupt, decode(b, 1 << 20, 1 << 20, .{}));
}

/// A stream without a check, up to the data of its first block.
fn blockOf(comptime header: []const u8, comptime data: []const u8) []const u8 {
    const whole = comptime blk: {
        @setEvalBranchQuota(100_000);
        const pad = (4 - (header.len + 1) % 4) % 4;
        const b = [_]u8{(header.len + 1 + pad) / 4} ++ header ++ @as([pad]u8, @splat(0));
        break :blk "\xfd7zXZ\x00\x00\x00" ++ crc("\x00\x00") ++ b ++ crc(b) ++ data;
    };
    return whole;
}

fn crc(comptime b: []const u8) [4]u8 {
    var x: [4]u8 = undefined;
    std.mem.writeInt(u32, &x, std.hash.Crc32.hash(b), .little);
    return x;
}

test "a block larger than its header says" {
    const lzma2_4k = "\x21\x01\x00";
    const chunk = "\x01\x00\x04hello";
    // 8 + 8 + 1 bytes that become 10: right so far, and only cut off.
    try expectFails(error.Truncated, "sound", blockOf("\xc0\x11\x0a" ++ lzma2_4k, chunk ++ chunk ++ "\x00"), .{});
    try expectFails(error.Corrupt, "plain", blockOf("\xc0\x11\x04" ++ lzma2_4k, chunk ++ chunk ++ "\x00"), .{});
    try expectFails(error.Corrupt, "packed", blockOf("\xc0\x05\x0a" ++ lzma2_4k, chunk ++ chunk ++ "\x00"), .{});
    // Nor is anything given out beyond that size.
    var d: Xz = try .init(testing.allocator, .{});
    defer d.deinit();
    var given: usize = 0;
    for (blockOf("\xc0\x11\x04" ++ lzma2_4k, chunk ++ chunk ++ "\x00")) |x| {
        var out: [64]u8 = undefined;
        given += (d.decode(&.{x}, &out) catch break).out;
    }
    try testing.expect(given <= 4);
    // Sizes that no block has are refused with the header.
    try expectFails(error.Corrupt, "nothing", blockOf("\x40\x00" ++ lzma2_4k, ""), .{});
    try expectFails(error.Corrupt, "2^63 - 1", blockOf("\x40\xff\xff\xff\xff\xff\xff\xff\xff\x7f" ++ lzma2_4k, ""), .{});
}

test "LZMA data that needs more than its chunk has" {
    const lzma2 = @import("lzma2.zig");
    const gpa = testing.allocator;
    const in = try gpa.create([lzma2.chunk_max + lzma2.slack]u8);
    defer gpa.destroy(in);
    // Only zeros are literals 0, of which a full chunk has about 2.6 million.
    @memset(in, 0);
    const d = try gpa.create(lzma2.Decoder);
    defer gpa.destroy(d);
    d.* = .{ .range = undefined };
    d.reset();
    try d.begin(in, lzma2.chunk_max, 1 << 23);
    const buf = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(buf);
    var ring: lzma2.Ring = .{ .buf = buf };
    const e = while (true) {
        ring.wrap();
        d.run(&ring, buf.len) catch |e| break e;
        if (d.left == 0) return error.Accepted;
    };
    try testing.expectEqual(error.Corrupt, e);
    try testing.expect(ring.len > 2 << 20);
}
