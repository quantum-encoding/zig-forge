// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! ZIP archive reader for XLSX files
//!
//! Reads entire file into memory, parses the central directory,
//! and extracts entries using raw copy (STORED) or std.compress.flate (DEFLATED).

const std = @import("std");
const zig_inflate = @import("zig_inflate");

// C file I/O (not all available in std.c on Zig 0.16)
extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
const SEEK_END: c_int = 2;
const SEEK_SET: c_int = 0;

pub const ZipError = error{
    NotAZipFile,
    CorruptArchive,
    UnsupportedCompression,
    DecompressionFailed,
    FileNotFound,
    FileTooLarge,
    OutOfMemory,
    ReadFailed,
};

pub const Entry = struct {
    filename: []const u8,
    compressed_size: u32,
    uncompressed_size: u32,
    compression_method: u16,
    local_header_offset: u32,
    crc32: u32,
};

pub const ZipArchive = struct {
    entries: []Entry,
    data: []const u8,
    /// `data` was read from disk by `open` and is freed by `close`. An
    /// archive from `openFromMemory` borrows the caller's bytes, which must
    /// outlive it and which the caller frees.
    owns_data: bool,
    allocator: std.mem.Allocator,
    filenames: [][]const u8, // owned copies of filenames
    index: Index,

    /// Part names are equal if they differ only in ASCII case (ECMA-376
    /// Part 2, 6.2.2.3).
    const Index = std.HashMapUnmanaged([]const u8, u32, struct {
        pub fn hash(_: @This(), name: []const u8) u64 {
            var h = std.hash.Wyhash.init(0);
            for (name) |c| h.update(&.{std.ascii.toLower(c)});
            return h.final();
        }
        pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    }, 80);

    const EOCD_SIGNATURE: u32 = 0x06054b50;
    const CD_SIGNATURE: u32 = 0x02014b50;
    const LOCAL_SIGNATURE: u32 = 0x04034b50;
    const MAX_FILE_SIZE: usize = 256 * 1024 * 1024; // 256 MB
    // Absolute per-entry decompressed-output ceiling (decompression-bomb guard).
    // A forged central-directory header cannot authorize an allocation above
    // this, regardless of the declared uncompressed_size.
    const MAX_UNCOMPRESSED_ENTRY: u32 = 512 * 1024 * 1024; // 512 MB

    pub fn open(allocator: std.mem.Allocator, path: []const u8) ZipError!ZipArchive {
        // Read entire file into memory
        const data = readFile(allocator, path) orelse return ZipError.ReadFailed;
        errdefer allocator.free(data);

        var archive = try openFromMemory(allocator, data);
        archive.owns_data = true;
        return archive;
    }

    pub fn openFromMemory(allocator: std.mem.Allocator, data: []const u8) ZipError!ZipArchive {
        if (data.len < 22) return ZipError.NotAZipFile;

        // Find End of Central Directory
        const eocd_offset = findEOCD(data) orelse return ZipError.NotAZipFile;

        // Parse EOCD
        const cd_entries = readU16(data, eocd_offset + 10);
        const cd_offset = readU32(data, eocd_offset + 16);

        if (cd_offset >= data.len) return ZipError.CorruptArchive;

        // Parse Central Directory entries
        var entries = allocator.alloc(Entry, cd_entries) catch return ZipError.OutOfMemory;
        errdefer allocator.free(entries);

        var filenames = allocator.alloc([]const u8, cd_entries) catch return ZipError.OutOfMemory;
        var i: usize = 0;
        errdefer {
            for (filenames[0..i]) |f| allocator.free(f);
            allocator.free(filenames);
        }

        var index: Index = .empty;
        errdefer index.deinit(allocator);

        var offset: usize = cd_offset;
        while (i < cd_entries) : (i += 1) {
            if (offset + 46 > data.len) return ZipError.CorruptArchive;
            if (readU32(data, offset) != CD_SIGNATURE) return ZipError.CorruptArchive;

            const method = readU16(data, offset + 10);
            const crc = readU32(data, offset + 16);
            const comp_size = readU32(data, offset + 20);
            const uncomp_size = readU32(data, offset + 24);
            const name_len = readU16(data, offset + 28);
            const extra_len = readU16(data, offset + 30);
            const comment_len = readU16(data, offset + 32);
            const local_offset = readU32(data, offset + 42);

            if (offset + 46 + name_len > data.len) return ZipError.CorruptArchive;

            const name_src = data[offset + 46 .. offset + 46 + name_len];
            const name_copy = allocator.dupe(u8, name_src) catch return ZipError.OutOfMemory;
            filenames[i] = name_copy;
            // Which of two entries counts differs from reader to reader.
            const slot = index.getOrPut(allocator, name_copy) catch |err| {
                allocator.free(name_copy);
                return err;
            };
            if (slot.found_existing) {
                allocator.free(name_copy);
                return ZipError.CorruptArchive;
            }
            slot.value_ptr.* = @intCast(i);

            entries[i] = .{
                .filename = name_copy,
                .compressed_size = comp_size,
                .uncompressed_size = uncomp_size,
                .compression_method = method,
                .local_header_offset = local_offset,
                .crc32 = crc,
            };

            offset += @as(usize, 46) + name_len + extra_len + comment_len;
        }

        return .{
            .entries = entries,
            .data = data,
            .owns_data = false,
            .allocator = allocator,
            .filenames = filenames,
            .index = index,
        };
    }

    pub fn findEntry(self: *const ZipArchive, name: []const u8) ?*const Entry {
        return &self.entries[self.index.get(name) orelse return null];
    }

    pub fn extract(self: *const ZipArchive, entry: *const Entry) ZipError![]u8 {
        // Read local file header to find data start.
        //
        // `local_header_offset` and `compressed_size` are attacker-controlled
        // u32s taken verbatim from the central directory. Do every offset
        // computation in u64 so a forged value near 0xFFFFFFFF cannot wrap a
        // 32-bit `usize` on wasm32 (the shipped wasm is ReleaseSmall with
        // safety checks off) and slip a wrapped slice past the bound checks.
        const lh_offset: u64 = entry.local_header_offset;
        if (lh_offset + 30 > self.data.len) return ZipError.CorruptArchive;
        // Bounds above guarantee lh_offset < data.len, so this cast is in range.
        const lh: usize = @intCast(lh_offset);
        if (readU32(self.data, lh) != LOCAL_SIGNATURE) return ZipError.CorruptArchive;

        const local_name_len = readU16(self.data, lh + 26);
        const local_extra_len = readU16(self.data, lh + 28);
        const data_start: u64 = lh_offset + 30 + @as(u64, local_name_len) + @as(u64, local_extra_len);
        const data_end: u64 = data_start + @as(u64, entry.compressed_size);

        if (data_end > self.data.len) return ZipError.CorruptArchive;
        if (!std.mem.eql(u8, self.data[lh + 30 ..][0..local_name_len], entry.filename)) return ZipError.CorruptArchive;

        // data_end <= data.len (a usize), so both casts are in range.
        const compressed = self.data[@as(usize, @intCast(data_start))..@as(usize, @intCast(data_end))];

        const result = switch (entry.compression_method) {
            // STORED: just copy
            0 => self.allocator.dupe(u8, compressed) catch return ZipError.OutOfMemory,
            // DEFLATED: decompress using std.compress.flate
            8 => try inflate(self.allocator, compressed, entry.uncompressed_size),
            else => return ZipError.UnsupportedCompression,
        };
        errdefer self.allocator.free(result);
        // The directory's size and CRC-32 cover the uncompressed data.
        if (result.len != entry.uncompressed_size or std.hash.Crc32.hash(result) != entry.crc32)
            return ZipError.CorruptArchive;
        return result;
    }

    pub fn close(self: *ZipArchive) void {
        self.index.deinit(self.allocator);
        for (self.filenames) |f| {
            self.allocator.free(f);
        }
        self.allocator.free(self.filenames);
        self.allocator.free(self.entries);
        if (self.owns_data) self.allocator.free(self.data);
    }

    // ========================================================================
    // Internal helpers
    // ========================================================================

    fn findEOCD(data: []const u8) ?usize {
        // EOCD is at least 22 bytes; scan backwards from end
        const min_offset: usize = if (data.len >= 22) data.len - 22 else return null;
        const max_search: usize = if (data.len > 65557) data.len - 65557 else 0;

        // The archive's comment may hold the signature too. The record whose
        // comment ends with the file is the one, and two of them are none;
        // without such a record it is the last.
        var exact: ?usize = null;
        var last: ?usize = null;
        var offset: usize = min_offset;
        while (offset >= max_search) {
            if (readU32(data, offset) == EOCD_SIGNATURE) {
                if (offset + 22 + readU16(data, offset + 20) == data.len) {
                    if (exact != null) return null;
                    exact = offset;
                }
                if (last == null) last = offset;
            }
            if (offset == 0) break;
            offset -= 1;
        }
        return exact orelse last;
    }

    fn inflate(allocator: std.mem.Allocator, compressed: []const u8, uncompressed_size: u32) ZipError![]u8 {
        // Decompression-bomb guard. Two layers:
        //  1) Reject a declared size above an absolute per-entry ceiling before
        //     allocating anything, so a forged central-directory header cannot
        //     authorize a huge allocation.
        //  2) Cap the actual decompressed output at the declared size and
        //     require an exact match. A crafted stream that expands past its
        //     declared `uncompressed_size` is refused instead of inflated
        //     unbounded (raw deflate can exceed 1000:1).
        if (uncompressed_size > MAX_UNCOMPRESSED_ENTRY) return ZipError.CorruptArchive;

        // Create an Io.Reader from compressed data
        var input_reader = std.Io.Reader.fixed(compressed);

        // Window buffer for decompressor
        var window_buf: [std.compress.flate.max_window_len]u8 = undefined;

        // Create raw deflate decompressor
        var decompressor = zig_inflate.Decoder.init(&input_reader, .raw, &window_buf);

        // Read the decompressed data with a hard cap of `uncompressed_size`.
        // `allocRemaining` returns `error.StreamTooLong` once the limit is
        // fully consumed without reaching end-of-stream, so we pass
        // `uncompressed_size + 1` as the read limit: a well-formed entry (whose
        // output is exactly `uncompressed_size`) succeeds and hits EOF on the
        // extra byte, while an over-long (bomb) stream is caught. The `+ 1`
        // cannot overflow: the ceiling check above bounds `uncompressed_size`
        // well below `usize` max on both 32- and 64-bit targets.
        const read_limit: usize = @as(usize, uncompressed_size) + 1;
        const output = decompressor.reader.allocRemaining(allocator, .limited(read_limit)) catch |err| switch (err) {
            error.OutOfMemory => return ZipError.OutOfMemory,
            else => return ZipError.DecompressionFailed,
        };

        // A well-formed DEFLATE entry decompresses to exactly the declared
        // size; anything else means a corrupt or malicious header.
        if (output.len != uncompressed_size) {
            allocator.free(output);
            return ZipError.CorruptArchive;
        }
        return output;
    }

    fn readFile(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
        const path_z = allocator.allocSentinel(u8, path.len, 0) catch return null;
        defer allocator.free(path_z);
        @memcpy(path_z, path);

        const file = std.c.fopen(path_z.ptr, "rb") orelse return null;
        defer _ = std.c.fclose(file);

        // Get file size
        _ = fseek(file, 0, SEEK_END);
        const size_long = ftell(file);
        if (size_long <= 0) return null;
        const size: usize = @intCast(size_long);
        if (size > MAX_FILE_SIZE) return null;

        _ = fseek(file, 0, SEEK_SET);

        const buf = allocator.alloc(u8, size) catch return null;
        const read = std.c.fread(buf.ptr, 1, size, file);
        if (read != size) {
            allocator.free(buf);
            return null;
        }

        return buf;
    }
};

fn readU16(data: []const u8, offset: usize) u16 {
    return @as(u16, data[offset]) | (@as(u16, data[offset + 1]) << 8);
}

fn readU32(data: []const u8, offset: usize) u32 {
    return @as(u32, data[offset]) |
        (@as(u32, data[offset + 1]) << 8) |
        (@as(u32, data[offset + 2]) << 16) |
        (@as(u32, data[offset + 3]) << 24);
}

test "readU16 and readU32" {
    const data = [_]u8{ 0x50, 0x4B, 0x03, 0x04 };
    try std.testing.expectEqual(@as(u16, 0x4B50), readU16(&data, 0));
    try std.testing.expectEqual(@as(u32, 0x04034B50), readU32(&data, 0));
}

test "openFromMemory borrows the caller's buffer: close leaves it to the caller" {
    // The wasm host allocates the input with wasm_alloc and frees it with
    // wasm_free after xlsx_to_json returns, so the archive must not free it.
    const a = std.testing.allocator;
    const bytes = try @import("test_zip.zig").build(a, &.{.{ .name = "a.txt", .data = "hello" }});
    defer a.free(bytes);

    var archive = try ZipArchive.openFromMemory(a, bytes);
    const got = try archive.extract(archive.findEntry("a.txt").?);
    defer a.free(got);
    try std.testing.expectEqualStrings("hello", got);
    archive.close();
}

test "a central directory that breaks off partway frees the names read so far" {
    const a = std.testing.allocator;
    const bytes = try @import("test_zip.zig").build(a, &.{
        .{ .name = "one.xml", .data = "1" },
        .{ .name = "two.xml", .data = "2" },
    });
    defer a.free(bytes);
    // Corrupt the second central-directory signature.
    const eocd = bytes.len - 22;
    const cd = readU32(bytes, eocd + 16);
    const second = cd + 46 + "one.xml".len;
    bytes[second] = 0;
    try std.testing.expectError(ZipError.CorruptArchive, ZipArchive.openFromMemory(a, bytes));
}

test "one flipped bit in an entry's data or recorded CRC is CorruptArchive" {
    const a = std.testing.allocator;
    const bytes = try @import("test_zip.zig").build(a, &.{.{ .name = "a.txt", .data = "total 100" }});
    defer a.free(bytes);
    const cd = readU32(bytes, bytes.len - 22 + 16);
    for ([_]usize{ std.mem.indexOf(u8, bytes, "100").?, cd + 16 }) |at| {
        bytes[at] ^= 0x08;
        defer bytes[at] ^= 0x08;
        var archive = try ZipArchive.openFromMemory(a, bytes);
        defer archive.close();
        try std.testing.expectError(ZipError.CorruptArchive, archive.extract(archive.findEntry("a.txt").?));
    }
}

test "an entry whose stream lacks its last bytes is an error" {
    const a = std.testing.allocator;
    for (0..zig_inflate.testing.samples) |n| for (0..41) |cut| {
        const bytes = try zig_inflate.testing.cutZip(a, n, cut);
        defer a.free(bytes);
        var zip = try ZipArchive.openFromMemory(a, bytes);
        defer zip.close();
        const entry = zip.findEntry("a.txt").?;
        if (cut == 0) a.free(try zip.extract(entry)) else try std.testing.expectError(error.DecompressionFailed, zip.extract(entry));
    };
}
