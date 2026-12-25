//! Split block Bloom filters (BloomFilter.md): whether a column chunk may have a value.

const std = @import("std");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const Source = @import("Source.zig");
const Bloom = @This();

pub const Error = Source.Error || error{
    InvalidBloomFilter,
    /// Another algorithm, hash or compression than the only ones there are.
    UnsupportedBloomFilter,
};

source: *const Source,
/// Where the blocks are.
offset: u64,
blocks: u32,

const block_size = 32;
const salt: @Vector(8, u32) = .{ 0x47b6137b, 0x44974d91, 0x8824ad5b, 0xa2b7289d, 0x705495c7, 0x2df1424b, 0x9efc4947, 0x5c6bfb31 };

/// Read the header of the filter that begins at `offset`, and has to be over before `end`.
pub fn open(source: *const Source, offset: u64, end: u64) Error!Bloom {
    if (end > source.size or offset >= end) return error.InvalidBloomFilter;
    // Its fields take less than half of that.
    var buffer: [64]u8 = undefined;
    const part = buffer[0..@intCast(@min(buffer.len, end - offset))];
    try source.read(offset, part);
    var r: thrift.Reader = .{ .b = part, .budget = 0 };
    var none: [0]u8 = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&none);
    const h = r.decode(format.BloomFilterHeader, fixed.allocator()) catch return error.InvalidBloomFilter;
    if (h.algorithm != .block or h.hash != .xxhash or h.compression != .uncompressed) return error.UnsupportedBloomFilter;
    if (h.num_bytes <= 0 or @rem(h.num_bytes, block_size) != 0) return error.InvalidBloomFilter;
    const at = offset + r.at;
    const size: u64 = @intCast(h.num_bytes);
    if (size > end - at) return error.InvalidBloomFilter;
    return .{ .source = source, .offset = at, .blocks = @intCast(size / block_size) };
}

/// The hash of a value: its bytes as PLAIN has them, but strings without their length.
pub fn hash(v: []const u8) u64 {
    return std.hash.XxHash64.hash(0, v);
}

/// False if the value is certainly not there. Reads one block of 32 bytes.
pub fn mayHold(b: *const Bloom, h: u64) Source.Error!bool {
    const i = (h >> 32) * b.blocks >> 32;
    var block: [block_size]u8 = undefined;
    try b.source.read(b.offset + i * block_size, &block);
    const words: @Vector(8, u32) = @bitCast(block);
    return @reduce(.And, words & mask(h) == mask(h));
}

/// An empty filter for `n` different values, of which one of a hundred others will seem to be
/// there. Its size is a power of two, because Arrow C++ wants that.
pub fn create(gpa: std.mem.Allocator, n: u32) error{OutOfMemory}![]align(16) u8 {
    // 10.5 bits for each, by the table of BloomFilter.md.
    const size = std.math.clamp(@as(u64, n) * 21 / 16, block_size, 128 << 20);
    const b = try gpa.alignedAlloc(u8, .@"16", std.math.ceilPowerOfTwoAssert(usize, @intCast(size)));
    @memset(b, 0);
    return b;
}

pub fn insert(filter: []align(16) u8, h: u64) void {
    const i: usize = @intCast((h >> 32) * (filter.len / block_size) >> 32);
    const words: *[8]u32 = @ptrCast(@alignCast(filter[i * block_size ..][0..block_size]));
    for (words, @as([8]u32, mask(h))) |*x, m| x.* |= m;
}

fn mask(h: u64) @Vector(8, u32) {
    const low: @Vector(8, u32) = @splat(@truncate(h));
    const shift: @Vector(8, u5) = @intCast(low *% salt >> @splat(27));
    return @as(@Vector(8, u32), @splat(1)) << shift;
}

test "a filter made by parquet-mr" {
    // data/README.md of apache/parquet-testing: made by inserting these strings.
    const in = @embedFile("bloom_filter");
    const source: Source = .memory(in);
    const b: Bloom = try .open(&source, 0, in.len);
    try std.testing.expectEqual(1024 / 32, b.blocks);
    for ([_][]const u8{ "hello", "parquet", "bloom", "filter" }) |v| try std.testing.expect(try b.mayHold(hash(v)));
    // Four values set 32 bits, in at most four blocks: hardly any other value finds its own.
    var found: usize = 0;
    for (0..10000) |i| found += @intFromBool(try b.mayHold(hash(std.mem.asBytes(&std.mem.nativeToLittle(u64, i)))));
    try std.testing.expectEqual(0, found);

    // The same values give the same bits.
    const gpa = std.testing.allocator;
    const own = try create(gpa, 780);
    defer gpa.free(own);
    for ([_][]const u8{ "hello", "parquet", "bloom", "filter" }) |v| insert(own, hash(v));
    try std.testing.expectEqualSlices(u8, in[in.len - 1024 ..], own);
}

test "headers that are none" {
    // num_bytes = 32, and three unions with an empty struct each.
    const good = [_]u8{ 0x15, 64, 0x1c, 0x1c, 0, 0, 0x1c, 0x1c, 0, 0, 0x1c, 0x1c, 0, 0, 0 } ++ @as([32]u8, @splat(0xff));
    var source: Source = .memory(&good);
    try std.testing.expect(try (try Bloom.open(&source, 0, good.len)).mayHold(123));
    try std.testing.expectError(error.InvalidBloomFilter, Bloom.open(&source, 0, good.len - 1));
    try std.testing.expectError(error.InvalidBloomFilter, Bloom.open(&source, good.len, good.len));
    try std.testing.expectError(error.InvalidBloomFilter, Bloom.open(&source, 0, good.len + 1));
    for ([_]struct { usize, u8, Error }{
        .{ 1, 0, error.InvalidBloomFilter },
        .{ 1, 62, error.InvalidBloomFilter },
        .{ 1, 63, error.InvalidBloomFilter },
        .{ 3, 0x2c, error.UnsupportedBloomFilter },
        .{ 7, 0x2c, error.UnsupportedBloomFilter },
        .{ 11, 0x2c, error.UnsupportedBloomFilter },
    }) |x| {
        var b = good;
        b[x[0]] = x[1];
        source = .memory(&b);
        try std.testing.expectError(x[2], Bloom.open(&source, 0, b.len));
    }
}
