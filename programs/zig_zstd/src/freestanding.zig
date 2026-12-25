//! All of the core behind three functions, to compile it where there is no operating
//! system. They take the memory that they may use.

const std = @import("std");
const zstd = @import("root.zig");

pub const panic = std.debug.no_panic;

export fn zstd_compress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize, level: i32, long: bool) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const b = zstd.compressAlloc(fixed.allocator(), in[0..in_len], .{ .level = level, .long = long }) catch return 0;
    if (b.len > out_len) return 0;
    @memcpy(out[0..b.len], b);
    return b.len;
}

export fn zstd_decompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize, dictionary: [*]const u8, dictionary_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    var dict = zstd.Dictionary.init(gpa, dictionary[0..dictionary_len]) catch return 0;
    defer dict.deinit(gpa);
    var d: zstd.Decoder = zstd.Decoder.init(gpa, .{ .dictionaries = &.{&dict} }) catch return 0;
    defer d.deinit();
    const s = d.decode(in[0..in_len], out[0..out_len]) catch return 0;
    d.finish() catch return 0;
    return s.out;
}

export fn xz_decompress(in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, memory: [*]u8, memory_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    var d: zstd.Xz = zstd.Xz.init(fixed.allocator(), .{}) catch return 0;
    defer d.deinit();
    const s = d.decode(in[0..in_len], out[0..out_len]) catch return 0;
    d.finish() catch return 0;
    return s.out;
}
