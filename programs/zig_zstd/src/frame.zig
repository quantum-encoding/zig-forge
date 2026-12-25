//! Frame headers, RFC 8878 section 3.1.1.1, and skippable frames, 3.1.2.

const std = @import("std");
const tables = @import("tables.zig");

pub const Error = error{
    /// Neither a Zstandard frame nor a skippable one.
    NotZstd,
    Corrupt,
};

pub const Header = union(enum) {
    /// So many bytes from the start of the frame are needed.
    needs: usize,
    skippable: struct { bytes: usize, kind: u4, size: u32 },
    zstd: Zstd,

    pub const Zstd = struct {
        /// Of the header.
        bytes: usize,
        window: u64,
        /// The whole content is one window, and says its size.
        single: bool,
        content: ?u64,
        dictionary: u32,
        checksum: bool,

        pub fn blockMax(h: *const Zstd) usize {
            return @intCast(@min(h.window, tables.block_max));
        }
    };

    pub const max = 18;

    pub fn parse(b: []const u8) Error!Header {
        // What cannot become a magic number any more is refused at once.
        var m: [4]u8 = undefined;
        const n = @min(b.len, 4);
        std.mem.writeInt(u32, &m, tables.magic, .little);
        if (!std.mem.eql(u8, b[0..n], m[0..n])) {
            std.mem.writeInt(u32, &m, tables.skippable_magic, .little);
            if (n > 0 and b[0] & 0xf0 != m[0]) return error.NotZstd;
            if (n > 1 and !std.mem.eql(u8, b[1..n], m[1..n])) return error.NotZstd;
            if (b.len < 8) return .{ .needs = 8 };
            return .{ .skippable = .{ .bytes = 8, .kind = @truncate(b[0]), .size = std.mem.readInt(u32, b[4..8], .little) } };
        }
        if (b.len < 5) return .{ .needs = 5 };
        const flags = b[4];
        if (flags & 8 != 0) return error.Corrupt;
        const single = flags & 32 != 0;
        const id_len = ([4]usize{ 0, 1, 2, 4 })[flags & 3];
        const content_len: usize = switch (flags >> 6) {
            0 => @intFromBool(single),
            1 => 2,
            2 => 4,
            else => 8,
        };
        const bytes = 5 + @as(usize, @intFromBool(!single)) + id_len + content_len;
        if (b.len < bytes) return .{ .needs = bytes };
        var at: usize = 5;
        var window: u64 = 0;
        if (!single) {
            const base = @as(u64, tables.window_min) << @intCast(b[at] >> 3);
            window = base + base / 8 * (b[at] & 7);
            at += 1;
        }
        const id: u32 = @intCast(little(b[at..][0..id_len]));
        at += id_len;
        const content: ?u64 = if (content_len == 0) null else little(b[at..][0..content_len]) + @as(u64, if (content_len == 2) 256 else 0);
        return .{ .zstd = .{
            .bytes = bytes,
            .window = if (single) content.? else window,
            .single = single,
            .content = content,
            .dictionary = id,
            .checksum = flags & 4 != 0,
        } };
    }
};

fn little(b: []const u8) u64 {
    var v: u64 = 0;
    for (b, 0..) |x, i| v |= @as(u64, x) << @intCast(i * 8);
    return v;
}

pub const BlockHeader = struct {
    last: bool,
    kind: enum(u2) { raw, rle, compressed, reserved },
    size: usize,

    pub fn parse(b: *const [3]u8) BlockHeader {
        const v = std.mem.readInt(u24, b, .little);
        return .{ .last = v & 1 != 0, .kind = @enumFromInt(v >> 1 & 3), .size = v >> 3 };
    }

    /// Bytes that follow the header.
    pub fn body(h: BlockHeader) usize {
        return if (h.kind == .rle) 1 else h.size;
    }
};
