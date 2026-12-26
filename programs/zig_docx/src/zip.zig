// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! ZIP archive reader for XLSX files
//!
//! Reads entire file into memory, parses the central directory,
//! and extracts entries using raw copy (STORED) or std.compress.flate (DEFLATED).

const std = @import("std");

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
    /// H5 — the archive uses ZIP64 extensions (0xFFFFFFFF/0xFFFF sentinels in
    /// the central directory). This reader has no ZIP64 extra-field parser, so
    /// the sentinels are rejected rather than treated as literal sizes/offsets.
    Zip64Unsupported,
    /// H6 — the CRC-32 of the extracted bytes did not match the value recorded
    /// in the central directory.
    ChecksumMismatch,
    /// H4 — two central-directory entries declare the same filename. Which one
    /// `findEntry` returns is producer-dependent, so ambiguous archives (the
    /// classic OOXML/"zip confusion" parser-differential trick) are refused.
    DuplicateEntry,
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
    allocator: std.mem.Allocator,
    filenames: [][]const u8, // owned copies of filenames
    bytes_decompressed: usize = 0,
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
    // Hard ceilings independent of the central-directory uncompressed_size
    // field, which is attacker-controlled. Defeats DEFLATE bombs (CWE-409).
    const MAX_DECOMPRESSED_PER_ENTRY: usize = 256 * 1024 * 1024; // 256 MB
    const MAX_DECOMPRESSED_TOTAL: usize = 1024 * 1024 * 1024; // 1 GB

    pub fn open(allocator: std.mem.Allocator, path: []const u8) ZipError!ZipArchive {
        // Read entire file into memory
        const data = readFile(allocator, path) orelse return ZipError.ReadFailed;
        errdefer allocator.free(data);

        return openFromMemory(allocator, data);
    }

    /// Takes ownership of `data`: close() frees it with `allocator`. A caller
    /// holding bytes it does not own (a host's buffer) opens a copy, or uses
    /// an arena allocator and never calls close().
    pub fn openFromMemory(allocator: std.mem.Allocator, data: []const u8) ZipError!ZipArchive {
        if (data.len < 22) return ZipError.NotAZipFile;

        // Find End of Central Directory
        const eocd_offset = findEOCD(data) orelse return ZipError.NotAZipFile;

        // Parse EOCD
        const cd_entries = readU16(data, eocd_offset + 10);
        const cd_size = readU32(data, eocd_offset + 12);
        const cd_offset = readU32(data, eocd_offset + 16);

        // H5 — ZIP64 sentinels in the EOCD. Without a ZIP64 end-of-central-
        // directory locator parser these would be read as literal sizes.
        if (cd_entries == 0xFFFF or cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF)
            return ZipError.Zip64Unsupported;

        // M6 — the central directory must lie wholly inside the archive and end
        // at or before the EOCD record it is described by.
        if (cd_offset >= data.len) return ZipError.CorruptArchive;
        const cd_end = std.math.add(usize, cd_offset, cd_size) catch
            return ZipError.CorruptArchive;
        if (cd_end > data.len or cd_end > eocd_offset) return ZipError.CorruptArchive;

        // Parse Central Directory entries
        var entries = allocator.alloc(Entry, cd_entries) catch return ZipError.OutOfMemory;
        errdefer allocator.free(entries);

        var filenames = allocator.alloc([]const u8, cd_entries) catch return ZipError.OutOfMemory;
        var parsed: usize = 0;
        errdefer {
            // Free only the names actually duped so far — freeing `[0..0]` (the
            // previous shape) leaked every name on a mid-loop failure.
            for (filenames[0..parsed]) |f| allocator.free(f);
            allocator.free(filenames);
        }

        // H4 — which of two entries with one name counts differs from reader
        // to reader, so the names are indexed as they are read.
        var index: Index = .empty;
        errdefer index.deinit(allocator);

        var offset: usize = cd_offset;
        while (parsed < cd_entries) {
            if (offset + 46 > cd_end) return ZipError.CorruptArchive;
            if (readU32(data, offset) != CD_SIGNATURE) return ZipError.CorruptArchive;

            const method = readU16(data, offset + 10);
            const crc = readU32(data, offset + 16);
            const comp_size = readU32(data, offset + 20);
            const uncomp_size = readU32(data, offset + 24);
            const name_len = readU16(data, offset + 28);
            const extra_len = readU16(data, offset + 30);
            const comment_len = readU16(data, offset + 32);
            const local_offset = readU32(data, offset + 42);

            // H5 — per-entry ZIP64 sentinels: the real value lives in a 0x0001
            // extra field this reader does not parse.
            if (comp_size == 0xFFFFFFFF or uncomp_size == 0xFFFFFFFF or
                local_offset == 0xFFFFFFFF) return ZipError.Zip64Unsupported;

            // H4 — the whole record (name + extra + comment) must fit inside the
            // central directory, not merely the name.
            const record_end = 46 + @as(usize, name_len) + @as(usize, extra_len) +
                @as(usize, comment_len);
            const next_offset = std.math.add(usize, offset, record_end) catch
                return ZipError.CorruptArchive;
            if (next_offset > cd_end) return ZipError.CorruptArchive;

            const name_src = data[offset + 46 .. offset + 46 + name_len];
            const name_copy = allocator.dupe(u8, name_src) catch return ZipError.OutOfMemory;
            filenames[parsed] = name_copy;
            parsed += 1;

            const slot = try index.getOrPut(allocator, name_copy);
            if (slot.found_existing) return ZipError.DuplicateEntry;
            slot.value_ptr.* = @intCast(parsed - 1);

            entries[parsed - 1] = .{
                .filename = name_copy,
                .compressed_size = comp_size,
                .uncompressed_size = uncomp_size,
                .compression_method = method,
                .local_header_offset = local_offset,
                .crc32 = crc,
            };

            offset = next_offset;
        }

        return .{
            .entries = entries,
            .data = data,
            .allocator = allocator,
            .filenames = filenames,
            .index = index,
        };
    }

    pub fn findEntry(self: *const ZipArchive, name: []const u8) ?*const Entry {
        return &self.entries[self.index.get(name) orelse return null];
    }

    pub fn extract(self: *ZipArchive, entry: *const Entry) ZipError![]u8 {
        // Read local file header to find data start. The offsets are added in
        // u64: they come from the file, and usize has 32 bits on wasm32.
        const lh_offset: u64 = entry.local_header_offset;
        if (lh_offset + 30 > self.data.len) return ZipError.CorruptArchive;
        const lh: usize = @intCast(lh_offset);
        if (readU32(self.data, lh) != LOCAL_SIGNATURE) return ZipError.CorruptArchive;

        const local_name_len = readU16(self.data, lh + 26);
        const local_extra_len = readU16(self.data, lh + 28);
        const data_start: u64 = lh_offset + 30 + @as(u64, local_name_len) + @as(u64, local_extra_len);
        const data_end: u64 = data_start + @as(u64, entry.compressed_size);
        if (data_end > self.data.len) return ZipError.CorruptArchive;
        // Readers that go through the file from its start see this name.
        if (!std.mem.eql(u8, self.data[lh + 30 ..][0..local_name_len], entry.filename)) return ZipError.CorruptArchive;

        const compressed = self.data[@as(usize, @intCast(data_start))..@as(usize, @intCast(data_end))];

        // Per-entry cap: hard ceiling, ignoring the attacker-controlled
        // uncompressed_size hint. Cumulative cap protects against
        // amplification across many small entries.
        const remaining_total = std.math.sub(
            usize,
            MAX_DECOMPRESSED_TOTAL,
            self.bytes_decompressed,
        ) catch return ZipError.DecompressionFailed;
        const cap = @min(MAX_DECOMPRESSED_PER_ENTRY, remaining_total);
        if (cap == 0) return ZipError.DecompressionFailed;

        const result = if (entry.compression_method == 0) blk: {
            // STORED: just copy
            if (compressed.len > cap) return ZipError.DecompressionFailed;
            break :blk self.allocator.dupe(u8, compressed) catch return ZipError.OutOfMemory;
        } else if (entry.compression_method == 8) blk: {
            // DEFLATED: decompress using std.compress.flate, capped.
            break :blk try inflate(self.allocator, compressed, cap);
        } else {
            return ZipError.UnsupportedCompression;
        };
        errdefer self.allocator.free(result);

        // H6 — verify the extracted bytes against the CRC-32 recorded in the
        // central directory, and their number against its uncompressed_size.
        if (result.len != entry.uncompressed_size) return ZipError.ChecksumMismatch;
        if (std.hash.Crc32.hash(result) != entry.crc32) return ZipError.ChecksumMismatch;

        self.bytes_decompressed = std.math.add(usize, self.bytes_decompressed, result.len) catch
            return ZipError.DecompressionFailed;
        return result;
    }

    pub fn close(self: *ZipArchive) void {
        for (self.filenames) |f| {
            self.allocator.free(f);
        }
        self.index.deinit(self.allocator);
        self.allocator.free(self.filenames);
        self.allocator.free(self.entries);
        self.allocator.free(self.data);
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

    fn inflate(allocator: std.mem.Allocator, compressed: []const u8, cap: usize) ZipError![]u8 {
        // Create an Io.Reader from compressed data
        var input_reader = std.Io.Reader.fixed(compressed);

        // Window buffer for decompressor
        const window_buf = allocator.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
        defer allocator.free(window_buf);

        // Create raw deflate decompressor
        var decompressor = std.compress.flate.Decompress.init(&input_reader, .raw, window_buf);

        // Read decompressed data with a hard cap. allocRemaining returns
        // error.StreamTooLong if the limit would be exceeded — we treat that
        // as DecompressionFailed (the entry is, by policy, a bomb). Running
        // out of memory stays OutOfMemory.
        const limit: std.Io.Limit = .limited(cap);
        return decompressor.reader.allocRemaining(allocator, limit) catch |err| switch (err) {
            error.OutOfMemory => return ZipError.OutOfMemory,
            else => return ZipError.DecompressionFailed,
        };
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
