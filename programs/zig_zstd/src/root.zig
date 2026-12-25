//! Zstandard, RFC 8878. The core has no input or output, clock or operating system of
//! its own; memory comes from the caller's allocator.

const std = @import("std");

pub const Decoder = @import("Decoder.zig");
pub const Encoder = @import("Encoder.zig");
pub const Dictionary = @import("dictionary.zig").Dictionary;
/// Decoding of .xz files.
pub const Xz = @import("Xz.zig");
pub const frame = @import("frame.zig");
pub const tables = @import("tables.zig");
/// RFC 9659: the largest window that the "zstd" content coding of HTTP may ask for.
pub const http_window_max = tables.http_window_max;

/// Encode `in` as one frame.
pub fn compressAlloc(gpa: std.mem.Allocator, in: []const u8, options: Encoder.Options) Encoder.Error![]u8 {
    var e: Encoder = try .init(gpa, options);
    defer e.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try e.encodeAll(in, &out);
    return out.toOwnedSlice(gpa);
}

/// Decode all of `in`, whose frames follow each other, to at most `max` bytes.
pub fn decompressAlloc(gpa: std.mem.Allocator, in: []const u8, max: usize, options: Decoder.Options) (Decoder.Error || error{StreamTooLong})![]u8 {
    var d: Decoder = try .init(gpa, options);
    defer d.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var from: usize = 0;
    while (true) {
        try out.ensureUnusedCapacity(gpa, 1);
        const s = try d.decode(in[from..], out.unusedCapacitySlice());
        from += s.in;
        out.items.len += s.out;
        if (out.items.len > max) return error.StreamTooLong;
        if (s.in == 0 and s.out == 0 and !s.frame_end and from == in.len) break;
    }
    try d.finish();
    return out.toOwnedSlice(gpa);
}

test {
    _ = tables;
    _ = @import("bits.zig");
    _ = @import("huffman.zig");
    _ = @import("Xz.zig");
    _ = @import("fse_encode.zig");
    _ = @import("huffman_encode.zig");
    _ = @import("decode_tests.zig");
    _ = @import("encode_tests.zig");
    _ = @import("guard_tests.zig");
    _ = @import("crc64.zig");
    _ = @import("xz_tests.zig");
}
