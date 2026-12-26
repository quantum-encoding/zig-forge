//! Decoding of .xz files ("The .xz File Format" 1.2.1), a piece at a time and without any
//! input or output of its own. Everything that the format lets a decoder verify is
//! verified: the check of each block, all CRCs and paddings, and the sizes in block
//! headers, index and footer. Memory is the dictionary and about 100 KiB.

const std = @import("std");
const lzma2 = @import("lzma2.zig");
const filters = @import("filters.zig");
const Filter = filters.Filter;
const Step = @import("Decoder.zig").Step;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Xz = @This();

pub const Error = error{
    /// The input does not begin as .xz files do.
    NotXz,
    Corrupt,
    ChecksumMismatch,
    /// The input ended in the middle of a stream.
    Truncated,
    /// A filter, a check or a flag that is unknown.
    Unsupported,
    /// The block needs more memory than `memory_max`; `needed` tells how much.
    MemoryLimit,
    OutOfMemory,
};

pub const Options = struct {
    /// For everything that is allocated. The highest preset of xz, -9, has a dictionary
    /// of 64 MiB; the format allows 4 GiB.
    memory_max: u64 = 1 << 27,
    /// Without it a check of an unknown kind is accepted too.
    checksum: enum { verify, ignore } = .verify,
};

/// What is allocated besides the dictionary.
pub const memory_fixed = @sizeOf(Core);

const magic = "\xfd7zXZ\x00";
const vli_max = std.math.maxInt(u63);

const State = union(enum) {
    stream_header,
    block_header,
    control,
    chunk_header: u8,
    lzma_data: struct { size: usize, plain: usize },
    lzma,
    plain: usize,
    /// All of the block is decoded; the filters may still hold some of it.
    tail,
    block_padding,
    check,
    index: enum { count, unpadded, size, padding },
    index_crc,
    footer,
    stream_padding: u2,
    failed: Error,
};

const Core = struct {
    lzma: lzma2.Decoder,
    /// Input that has to be in one piece.
    part: [lzma2.chunk_max + lzma2.slack]u8,
    filters: [3]Filter,
    ready: [512]u8,
};

const Sizes = struct {
    count: u64 = 0,
    hash: Sha256 = .init(.{}),

    fn add(s: *Sizes, v: u64) void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        s.hash.update(&b);
    }
};

const Check = union(enum) {
    none,
    unknown,
    crc32: std.hash.Crc32,
    crc64: @import("crc64.zig"),
    sha256: Sha256,

    fn of(id: u8) Check {
        return switch (id) {
            0 => .none,
            1 => .{ .crc32 = .init() },
            4 => .{ .crc64 = .init() },
            10 => .{ .sha256 = .init(.{}) },
            else => .unknown,
        };
    }

    fn update(c: *Check, b: []const u8) void {
        switch (c.*) {
            .none, .unknown => {},
            inline else => |*h| h.update(b),
        }
    }

    fn matches(c: *Check, stored: []const u8) bool {
        switch (c.*) {
            .none, .unknown => return true,
            .crc32 => |*h| return h.final() == std.mem.readInt(u32, stored[0..4], .little),
            .crc64 => |*h| return h.final() == std.mem.readInt(u64, stored[0..8], .little),
            .sha256 => |*h| return std.mem.eql(u8, &h.finalResult(), stored),
        }
    }
};

gpa: std.mem.Allocator,
options: Options,
core: *Core,
state: State = .stream_header,
/// Whether a stream was seen, after which bad magic bytes are damage.
again: bool = false,
part_len: usize = 0,
/// Memory for `ring`, which takes as much of it as the block's dictionary needs.
memory: []u8 = &.{},
ring: lzma2.Ring = .{ .buf = &.{} },
/// Up to where the ring was given on.
given: usize = 0,
filter_count: usize = 0,
/// `core.ready[ready_at..ready_end]` comes out of the filters.
ready_at: usize = 0,
ready_end: usize = 0,
/// Of the last block, for `Error.MemoryLimit`.
needed: u64 = 0,

check_id: u8 = 0,
check: Check = .none,
need_dictionary: bool = true,
need_properties: bool = true,
// Of the block:
header_size: u64 = 0,
packed_size: u64 = 0,
packed_max: u64 = 0,
packed_known: bool = false,
plain_size: u64 = 0,
plain_known: ?u64 = null,
// Of the index:
blocks: Sizes = .{},
records: Sizes = .{},
index_size: u64 = 0,
index_crc: std.hash.Crc32 = .init(),
vli: Vli = .{},

pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Xz {
    return .{ .gpa = gpa, .options = options, .core = try gpa.create(Core) };
}

pub fn deinit(d: *Xz) void {
    d.gpa.free(d.memory);
    d.gpa.destroy(d.core);
    d.* = undefined;
}

/// For another file. Keeps the memory.
pub fn reset(d: *Xz) void {
    d.* = .{ .gpa = d.gpa, .options = d.options, .core = d.core, .memory = d.memory };
}

/// Between two streams, or before the first.
pub fn idle(d: *const Xz) bool {
    return switch (d.state) {
        .stream_header => d.part_len == 0,
        .stream_padding => |n| n == 0,
        else => false,
    };
}

/// To be called when the input ends. Data that was given out before may have come from a
/// stream that this shows to be cut off.
pub fn finish(d: *const Xz) Error!void {
    if (d.state == .failed) return d.state.failed;
    if (!d.idle()) return error.Truncated;
}

/// Decode until `in` is used up, `out` is full or a stream ends. Nothing happens only if
/// there is no input and nothing left to give out. After an error there is only that.
pub fn decode(d: *Xz, in: []const u8, out: []u8) Error!Step {
    if (d.state == .failed) return d.state.failed;
    var s: Step = .{ .in = 0, .out = 0 };
    while (true) {
        s.out += d.give(out[s.out..]);
        if (d.given != d.ring.pos or d.ready_at != d.ready_end) return s;
        const more = d.advance(in, &s) catch |e| {
            d.state = .{ .failed = e };
            return e;
        };
        if (!more or s.frame_end) return s;
    }
}

fn give(d: *Xz, out: []u8) usize {
    var n: usize = 0;
    while (n < out.len) {
        const from = if (d.filter_count == 0) d.ring.buf[d.given..d.ring.pos] else blk: {
            if (d.ready_at == d.ready_end and d.given != d.ring.pos) {
                const k = @min(d.ring.pos - d.given, 512 - 3 * (filters.rest_max + 1));
                d.filter(d.ring.buf[d.given..][0..k], false);
                d.given += k;
            }
            break :blk d.core.ready[d.ready_at..d.ready_end];
        };
        const k = @min(from.len, out.len - n);
        if (k == 0) {
            if (d.given == d.ring.pos) break;
            continue;
        }
        @memcpy(out[n..][0..k], from[0..k]);
        d.check.update(from[0..k]);
        n += k;
        if (d.filter_count == 0) d.given += k else d.ready_at += k;
    }
    return n;
}

/// Send `b` through the filters, the last of the list first.
fn filter(d: *Xz, b: []const u8, end: bool) void {
    var buf: [2][512]u8 = undefined;
    var from = b;
    var i = d.filter_count;
    while (i > 0) {
        i -= 1;
        from = d.core.filters[i].push(from, end, if (i == 0) &d.core.ready else &buf[i - 1]);
    }
    d.ready_at = 0;
    d.ready_end = from.len;
}

/// `n` bytes in one piece at the start of `core.part`, or null if the input ends before.
fn take(d: *Xz, in: []const u8, s: *Step, n: usize) ?[]u8 {
    const k = @min(n - d.part_len, in.len - s.in);
    @memcpy(d.core.part[d.part_len..][0..k], in[s.in..][0..k]);
    s.in += k;
    d.part_len += k;
    if (d.part_len < n) return null;
    d.part_len = 0;
    return d.core.part[0..n];
}

/// The same from the compressed data of the block, whose size may be known.
fn takePacked(d: *Xz, in: []const u8, s: *Step, n: usize) Error!?[]u8 {
    if (n > d.packed_max - d.packed_size) return error.Corrupt;
    const b = d.take(in, s, n) orelse return null;
    d.packed_size += n;
    return b;
}

/// One step on. False if there is not enough input for it.
fn advance(d: *Xz, in: []const u8, s: *Step) Error!bool {
    switch (d.state) {
        .failed => unreachable,
        .stream_header => {
            const seen = @min(magic.len, d.part_len);
            const b = d.take(in, s, 12) orelse {
                // What cannot become one is refused at once.
                const n = @min(magic.len, d.part_len);
                if (!std.mem.eql(u8, d.core.part[seen..n], magic[seen..n])) return d.notXz();
                return false;
            };
            if (!std.mem.eql(u8, b[0..6], magic)) return d.notXz();
            if (crc32(b[6..8]) != std.mem.readInt(u32, b[8..12], .little)) return error.Corrupt;
            if (b[6] != 0 or b[7] > 15) return error.Unsupported;
            d.check_id = b[7];
            if (Check.of(b[7]) == .unknown and d.options.checksum == .verify) return error.Unsupported;
            d.blocks = .{};
            d.state = .block_header;
        },
        .block_header => {
            if (d.part_len == 0) {
                if (in.len == s.in) return false;
                if (in[s.in] == 0) {
                    s.in += 1;
                    d.records = .{};
                    d.index_size = 1;
                    d.index_crc = .init();
                    d.index_crc.update(&.{0});
                    d.vli = .{};
                    d.state = .{ .index = .count };
                    return true;
                }
            }
            const size = (@as(usize, if (d.part_len > 0) d.core.part[0] else in[s.in]) + 1) * 4;
            const b = d.take(in, s, size) orelse return false;
            if (crc32(b[0 .. size - 4]) != std.mem.readInt(u32, b[size - 4 ..][0..4], .little)) return error.Corrupt;
            try d.beginBlock(b[0 .. size - 4]);
            d.state = .control;
        },
        .control => {
            const c = (try d.takePacked(in, s, 1) orelse return false)[0];
            if (c == 0) {
                if (d.packed_known and d.packed_size != d.packed_max) return error.Corrupt;
                if (d.plain_known) |n| if (n != d.plain_size) return error.Corrupt;
                d.state = .tail;
                return true;
            }
            if (c >= 0xe0 or c == 1) {
                d.need_dictionary = false;
                d.need_properties = true;
                d.ring.len = 0;
            } else if (d.need_dictionary) return error.Corrupt;
            if (c >= 0xc0) {
                d.need_properties = false;
            } else if (c >= 0x80) {
                if (d.need_properties) return error.Corrupt;
            } else if (c > 2) return error.Corrupt;
            d.state = .{ .chunk_header = c };
        },
        .chunk_header => |c| {
            const b = try d.takePacked(in, s, if (c < 0x80) 2 else if (c < 0xc0) 4 else 5) orelse return false;
            var plain = @as(usize, std.mem.readInt(u16, b[0..2], .big)) + 1;
            if (c >= 0x80) plain += @as(usize, c & 31) << 16;
            if (plain > (d.plain_known orelse vli_max) - d.plain_size) return error.Corrupt;
            d.plain_size += plain;
            if (c < 0x80) {
                d.state = .{ .plain = plain };
                return true;
            }
            const size = @as(usize, std.mem.readInt(u16, b[2..4], .big)) + 1;
            if (c >= 0xa0) d.core.lzma.reset();
            if (c >= 0xc0 and !d.core.lzma.setProperties(b[4])) return error.Corrupt;
            d.state = .{ .lzma_data = .{ .size = size, .plain = plain } };
        },
        .lzma_data => |c| {
            _ = try d.takePacked(in, s, c.size) orelse return false;
            @memset(d.core.part[c.size..][0..lzma2.slack], 0);
            try d.core.lzma.begin(&d.core.part, c.size, c.plain);
            d.state = .lzma;
        },
        .lzma => {
            d.wrap();
            try d.core.lzma.run(&d.ring, @min(d.ring.buf.len, d.ring.pos + (1 << 16)));
            if (d.core.lzma.left == 0) d.state = .control;
        },
        .plain => |left| {
            d.wrap();
            const n = @min(left, in.len - s.in, d.ring.buf.len - d.ring.pos);
            if (n == 0) return false;
            if (n > d.packed_max - d.packed_size) return error.Corrupt;
            d.packed_size += n;
            d.ring.put(in[s.in..][0..n]);
            s.in += n;
            d.state = if (n == left) .control else .{ .plain = left - n };
        },
        .tail => {
            if (d.filter_count > 0) d.filter(&.{}, true);
            d.state = .block_padding;
        },
        .block_padding => {
            const b = d.take(in, s, @intCast((0 -% d.packed_size) & 3)) orelse return false;
            for (b) |x| if (x != 0) return error.Corrupt;
            d.state = .check;
        },
        .check => {
            const n = checkSize(d.check_id);
            const b = d.take(in, s, n) orelse return false;
            if (d.options.checksum == .verify and !d.check.matches(b)) return error.ChecksumMismatch;
            d.blocks.count += 1;
            d.blocks.add(d.header_size + d.packed_size + n);
            d.blocks.add(d.plain_size);
            d.state = .block_header;
        },
        .index => |at| {
            if (at == .padding) {
                const n: usize = @intCast((0 -% d.index_size) & 3);
                const b = d.take(in, s, n) orelse return false;
                for (b) |x| if (x != 0) return error.Corrupt;
                d.index_crc.update(b);
                d.index_size += n;
                d.state = .index_crc;
                return true;
            }
            if (in.len == s.in) return false;
            const b = in[s.in..][0..1];
            s.in += 1;
            d.index_crc.update(b);
            d.index_size += 1;
            const v = try d.vli.add(b[0]) orelse return true;
            d.vli = .{};
            switch (at) {
                .count => {
                    if (v != d.blocks.count) return error.Corrupt;
                    d.state = .{ .index = if (v == 0) .padding else .unpadded };
                },
                .unpadded => {
                    d.records.add(v);
                    d.state = .{ .index = .size };
                },
                .size => {
                    d.records.add(v);
                    d.records.count += 1;
                    d.state = .{ .index = if (d.records.count == d.blocks.count) .padding else .unpadded };
                },
                .padding => unreachable,
            }
        },
        .index_crc => {
            const b = d.take(in, s, 4) orelse return false;
            if (d.index_crc.final() != std.mem.readInt(u32, b[0..4], .little)) return error.Corrupt;
            if (!std.mem.eql(u8, &d.records.hash.finalResult(), &d.blocks.hash.finalResult())) return error.Corrupt;
            d.index_size += 4;
            d.state = .footer;
        },
        .footer => {
            const b = d.take(in, s, 12) orelse return false;
            if (!std.mem.eql(u8, b[10..12], "YZ") or
                crc32(b[4..10]) != std.mem.readInt(u32, b[0..4], .little) or
                (@as(u64, std.mem.readInt(u32, b[4..8], .little)) + 1) * 4 != d.index_size or
                b[8] != 0 or b[9] != d.check_id) return error.Corrupt;
            d.again = true;
            d.state = .{ .stream_padding = 0 };
            s.frame_end = true;
        },
        .stream_padding => |n| {
            if (in.len == s.in) return false;
            if (in[s.in] == 0) {
                s.in += 1;
                d.state = .{ .stream_padding = n +% 1 };
            } else {
                if (n != 0) return error.Corrupt;
                d.state = .stream_header;
            }
        },
    }
    return true;
}

fn notXz(d: *const Xz) Error {
    return if (d.again) error.Corrupt else error.NotXz;
}

fn wrap(d: *Xz) void {
    d.ring.wrap();
    d.given = d.ring.pos;
}

/// `b` is the header without its CRC, four bytes at least.
fn beginBlock(d: *Xz, b: []const u8) Error!void {
    var r: Reader = .{ .b = b, .at = 2 };
    const flags = b[1];
    if (flags & 0x3c != 0) return error.Unsupported;
    d.header_size = b.len + 4;
    // The whole block has to stay below 2^63 bytes, rounded up to four.
    d.packed_max = (vli_max & ~@as(u64, 3)) - d.header_size - checkSize(d.check_id);
    d.packed_known = flags & 0x40 != 0;
    if (d.packed_known) {
        const n = try r.vli();
        if (n == 0 or n > d.packed_max) return error.Corrupt;
        d.packed_max = n;
    }
    d.plain_known = if (flags & 0x80 != 0) try r.vli() else null;

    d.filter_count = flags & 3;
    var dictionary: u64 = 0;
    for (0..d.filter_count + 1) |i| {
        const id = try r.vli();
        const size = try r.vli();
        if (size > b.len - r.at) return error.Corrupt;
        const p = b[r.at..][0..@intCast(size)];
        r.at += p.len;
        if (i == d.filter_count) {
            if (id != 0x21 or p.len != 1 or p[0] > 40) return error.Unsupported;
            dictionary = if (p[0] == 40) std.math.maxInt(u32) else @as(u64, 2 | (p[0] & 1)) << @intCast(p[0] / 2 + 11);
            continue;
        }
        const kind: filters.Kind = switch (id) {
            3...11 => @enumFromInt(id),
            else => return error.Unsupported,
        };
        const f = &d.core.filters[i];
        f.* = .{ .kind = kind };
        if (kind == .delta) {
            if (p.len != 1) return error.Unsupported;
            f.distance = @as(usize, p[0]) + 1;
        } else if (p.len != 0) {
            if (p.len != 4) return error.Unsupported;
            f.pos = std.mem.readInt(u32, p[0..4], .little);
            if (f.pos % Filter.alignment(kind) != 0) return error.Unsupported;
        }
    }
    for (b[r.at..]) |x| if (x != 0) return error.Unsupported;

    // A block smaller than its dictionary needs only its own size.
    if (d.plain_known) |n| dictionary = @min(dictionary, @max(n, 1));
    d.needed = dictionary + memory_fixed;
    if (d.needed > d.options.memory_max) return error.MemoryLimit;
    const n = std.math.cast(usize, dictionary) orelse return error.OutOfMemory;
    if (n > d.memory.len) {
        // Doubled, as each block may ask for a little more, and safe builds fill new memory.
        const room = @min(d.options.memory_max - memory_fixed, @as(u64, d.memory.len) * 2);
        d.gpa.free(d.memory);
        d.memory = &.{};
        d.ring.buf = &.{};
        d.memory = try d.gpa.alloc(u8, @max(n, std.math.cast(usize, room) orelse n));
    }
    d.ring.buf = d.memory[0..n];
    d.ring.pos = 0;
    d.ring.len = 0;
    d.given = 0;
    d.packed_size = 0;
    d.plain_size = 0;
    d.need_dictionary = true;
    d.need_properties = true;
    d.check = .of(d.check_id);
}

fn checkSize(id: u8) usize {
    return if (id == 0) 0 else @as(usize, 4) << @intCast((id - 1) / 3);
}

fn crc32(b: []const u8) u32 {
    return std.hash.Crc32.hash(b);
}

/// The numbers of the format: seven bits a byte, the lowest first, nine bytes at most.
const Vli = struct {
    v: u64 = 0,
    n: u4 = 0,

    fn add(x: *Vli, b: u8) error{Corrupt}!?u64 {
        if (b == 0 and x.n > 0) return error.Corrupt;
        x.v |= @as(u64, b & 0x7f) << (@as(u6, x.n) * 7);
        if (b < 0x80) return x.v;
        x.n += 1;
        if (x.n == 9) return error.Corrupt;
        return null;
    }
};

const Reader = struct {
    b: []const u8,
    at: usize,

    fn vli(r: *Reader) error{Corrupt}!u64 {
        var x: Vli = .{};
        while (r.at < r.b.len) {
            r.at += 1;
            if (try x.add(r.b[r.at - 1])) |v| return v;
        }
        return error.Corrupt;
    }
};

test "a number has nine bytes at most, and no more than it needs" {
    var ten: Reader = .{ .b = "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x01", .at = 0 };
    try std.testing.expectError(error.Corrupt, ten.vli());
    try std.testing.expectEqual(9, ten.at);
    var most: Reader = .{ .b = "\xff\xff\xff\xff\xff\xff\xff\xff\x7f", .at = 0 };
    try std.testing.expectEqual(vli_max, try most.vli());
    var long: Reader = .{ .b = "\x81\x00", .at = 0 };
    try std.testing.expectError(error.Corrupt, long.vli());
}
