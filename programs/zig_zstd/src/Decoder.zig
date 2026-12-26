//! Decoding of a stream of frames, a piece at a time and without any input or output of
//! its own. Memory is the window of the frame, which `Options.window_max` limits, and
//! about 300 KiB.

const std = @import("std");
const block = @import("block.zig");
const frame = @import("frame.zig");
const tables = @import("tables.zig");
const Dictionary = @import("dictionary.zig").Dictionary;
const Blocks = block.Blocks;

const Decoder = @This();

pub const Error = error{
    /// Neither a Zstandard frame nor a skippable one, where one had to begin.
    NotZstd,
    Corrupt,
    ChecksumMismatch,
    /// The input ended in the middle of a frame.
    Truncated,
    /// The frame needs a larger window than `window_max`.
    WindowTooLarge,
    /// The frame names a dictionary that is not there.
    DictionaryMissing,
    OutOfMemory,
};

pub const Options = struct {
    /// As zstd without --long or --memory. RFC 8878 asks for 8 MiB at least, and RFC
    /// 9659 makes that the most for HTTP (`http_window_max`).
    window_max: u64 = 1 << 27,
    /// The most that a frame may hold, if the caller knows it. A frame with more is
    /// `error.Corrupt`, and no more memory is taken for its window.
    content_max: ?u64 = null,
    /// A frame that names a dictionary gets that one. One that names none is decoded
    /// with the first of these, as zstd does.
    dictionaries: []const *const Dictionary = &.{},
    checksum: enum { verify, ignore } = .verify,
};

pub const Step = struct {
    /// Bytes taken from the input and put into the output.
    in: usize,
    out: usize,
    /// A frame ended here: the next byte belongs to another one.
    frame_end: bool = false,
};

const State = union(enum) {
    header,
    skip: u32,
    block_header,
    body: frame.BlockHeader,
    checksum,
    failed: Error,
};

gpa: std.mem.Allocator,
options: Options,
blocks: *Blocks,
state: State = .header,
/// Input that did not suffice: a header or a block in parts.
part: []u8,
part_len: usize = 0,
memory: []u8 = &.{},
window: block.Window = undefined,
/// Decoded, but not yet given out: `memory[given..window.at]`.
given: usize = 0,
/// Bytes that the window takes in `memory`.
keep: usize = 0,
head: frame.Header.Zstd = undefined,
total: u64 = 0,
hash: std.hash.XxHash64 = undefined,

pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Decoder {
    const blocks = try gpa.create(Blocks);
    errdefer gpa.destroy(blocks);
    blocks.* = .{};
    const part = try gpa.alloc(u8, tables.block_max);
    return .{ .gpa = gpa, .options = options, .blocks = blocks, .part = part };
}

pub fn deinit(d: *Decoder) void {
    d.gpa.free(d.memory);
    d.gpa.free(d.part);
    d.gpa.destroy(d.blocks);
    d.* = undefined;
}

/// For another stream. Keeps the memory.
pub fn reset(d: *Decoder) void {
    d.state = .header;
    d.part_len = 0;
    d.window.at = 0;
    d.given = 0;
}

/// Between two frames, or before the first.
pub fn idle(d: *const Decoder) bool {
    return d.state == .header and d.part_len == 0;
}

/// To be called when the input ends. Data that was given out before may have come from a
/// frame that this shows to be cut off.
pub fn finish(d: *const Decoder) Error!void {
    if (d.state == .failed) return d.state.failed;
    if (!d.idle()) return error.Truncated;
}

/// Decode until `in` is used up, `out` is full or a frame ends. Nothing happens only if
/// there is no input and nothing left to give out. After an error there is only that.
pub fn decode(d: *Decoder, in: []const u8, out: []u8) Error!Step {
    if (d.state == .failed) return d.state.failed;
    var s: Step = .{ .in = 0, .out = 0 };
    while (true) {
        s.out += d.give(out[s.out..]);
        if (d.given != d.window_at()) return s;
        const more = d.advance(in, &s) catch |e| {
            d.state = .{ .failed = e };
            return e;
        };
        if (!more or s.frame_end) return s;
    }
}

fn window_at(d: *const Decoder) usize {
    return switch (d.state) {
        .header, .skip => d.given,
        else => d.window.at,
    };
}

fn give(d: *Decoder, out: []u8) usize {
    const n = @min(out.len, d.window_at() - d.given);
    if (n == 0) return 0;
    @memcpy(out[0..n], d.memory[d.given..][0..n]);
    d.given += n;
    return n;
}

/// `n` bytes in one piece, from the input or gathered over several calls. The parts
/// are released by the caller's next `take` only.
fn take(d: *Decoder, in: []const u8, s: *Step, n: usize) ?[]const u8 {
    if (d.part_len == 0 and in.len - s.in >= n) {
        defer s.in += n;
        return in[s.in..][0..n];
    }
    const k = @min(n - d.part_len, in.len - s.in);
    @memcpy(d.part[d.part_len..][0..k], in[s.in..][0..k]);
    s.in += k;
    d.part_len += k;
    if (d.part_len < n) return null;
    d.part_len = 0;
    return d.part[0..n];
}

/// One step. False if there is not enough input for it.
fn advance(d: *Decoder, in: []const u8, s: *Step) Error!bool {
    switch (d.state) {
        .failed => unreachable,
        .header => {
            // The size of a header depends on its beginning.
            const h = while (true) {
                const have = d.part_len;
                switch (try frame.Header.parse(d.part[0..have])) {
                    .needs => |n| {
                        const k = @min(n - have, in.len - s.in);
                        if (k == 0) return false;
                        @memcpy(d.part[have..][0..k], in[s.in..][0..k]);
                        s.in += k;
                        d.part_len += k;
                    },
                    else => |h| break h,
                }
            };
            d.part_len = 0;
            switch (h) {
                .needs => unreachable,
                .skippable => |x| {
                    if (x.size == 0) s.frame_end = true else d.state = .{ .skip = x.size };
                },
                .zstd => |x| {
                    try d.begin(x);
                    d.state = .block_header;
                },
            }
        },
        .skip => |*left| {
            const k = @min(left.*, in.len - s.in);
            if (k == 0) return false;
            s.in += k;
            left.* -= @intCast(k);
            if (left.* == 0) {
                d.state = .header;
                s.frame_end = true;
            }
        },
        .block_header => {
            const b = d.take(in, s, 3) orelse return false;
            const h: frame.BlockHeader = .parse(b[0..3]);
            if (h.kind == .reserved or h.size > d.head.blockMax()) return error.Corrupt;
            d.state = .{ .body = h };
        },
        .body => |h| {
            const b = d.take(in, s, h.body()) orelse return false;
            try d.decodeBlock(h, b);
            if (!h.last) {
                d.state = .block_header;
            } else {
                if (d.head.content) |n| if (n != d.total) return error.Corrupt;
                d.state = .checksum;
            }
        },
        // The state after the last block, with or without a checksum.
        .checksum => {
            if (d.head.checksum) {
                const b = d.take(in, s, 4) orelse return false;
                const want = std.mem.readInt(u32, b[0..4], .little);
                if (d.options.checksum == .verify and want != @as(u32, @truncate(d.hash.final()))) return error.ChecksumMismatch;
            }
            d.state = .header;
            s.frame_end = true;
        },
    }
    return true;
}

fn begin(d: *Decoder, h: frame.Header.Zstd) Error!void {
    d.head = h;
    if (h.window > d.options.window_max) return error.WindowTooLarge;
    const dictionary = try choose(d.options.dictionaries, h.dictionary);
    // A frame that is smaller than its window never needs all of it.
    const most = @min(h.content orelse h.window, d.options.content_max orelse h.window);
    const keep = std.math.cast(usize, @min(h.window, most)) orelse return error.OutOfMemory;
    const need = std.math.add(usize, keep, tables.block_max + 2 * block.slack) catch return error.OutOfMemory;
    if (d.memory.len < need) {
        d.gpa.free(d.memory);
        d.memory = &.{};
        d.memory = try d.gpa.alloc(u8, need);
    }
    d.head = h;
    d.keep = keep;
    d.total = 0;
    d.hash = .init(0);
    d.given = 0;
    d.window = .{ .out = d.memory, .at = 0, .start = 0, .size = h.window };
    if (dictionary) |x| d.window.old = x.content;
    d.blocks.reset(if (dictionary) |x| x.entropy() else .{});
}

fn decodeBlock(d: *Decoder, h: frame.BlockHeader, b: []const u8) Error!void {
    const w = &d.window;
    // Everything was given out. Go back to the beginning when a block might not fit;
    // the window is then the end of this run, and all of it stays ahead of what is
    // written, by `slack` at least.
    if (w.at > d.keep + block.slack) {
        w.passed += w.at - w.start;
        w.old = d.memory[0..w.at];
        w.at = 0;
        w.start = 0;
        d.given = 0;
    }
    const at = w.at;
    var limit = d.head.blockMax();
    for ([_]?u64{ d.head.content, d.options.content_max }) |max| if (max) |n| {
        limit = @intCast(@min(limit, n -| d.total));
    };
    try writeBlock(d.blocks, w, h, b, limit);
    const n = w.at - at;
    d.total += n;
    if (d.head.checksum and d.options.checksum == .verify) d.hash.update(w.out[at..][0..n]);
}

fn writeBlock(blocks: *Blocks, w: *block.Window, h: frame.BlockHeader, b: []const u8, limit: usize) error{Corrupt}!void {
    switch (h.kind) {
        .reserved => return error.Corrupt,
        .raw, .rle => {
            if (h.size > limit) return error.Corrupt;
            const to = w.out[w.at..][0..h.size];
            if (h.kind == .raw) @memcpy(to, b) else @memset(to, b[0]);
            w.at += h.size;
        },
        .compressed => _ = try blocks.decode(b, w, limit),
    }
}

fn choose(all: []const *const Dictionary, id: u32) error{DictionaryMissing}!?*const Dictionary {
    if (id == 0) return if (all.len > 0) all[0] else null;
    for (all) |x| if (x.id == id) return x;
    return error.DictionaryMissing;
}

/// Decode all frames of `in` straight into `out`, without a window beside it. Returns
/// the bytes decoded.
pub fn decodeAll(d: *Decoder, in: []const u8, out: []u8) (Error || error{NoSpaceLeft})!usize {
    var from: usize = 0;
    var at: usize = 0;
    while (from < in.len) {
        const h = switch (try frame.Header.parse(in[from..])) {
            .needs => return error.Truncated,
            .skippable => |x| {
                if (in.len - from - x.bytes < x.size) return error.Truncated;
                from += x.bytes + x.size;
                continue;
            },
            .zstd => |x| x,
        };
        if (h.window > d.options.window_max and !h.single) return error.WindowTooLarge;
        if (h.content) |n| if (n > out.len - at) return error.NoSpaceLeft;
        const dictionary = try choose(d.options.dictionaries, h.dictionary);
        from += h.bytes;
        d.blocks.reset(if (dictionary) |x| x.entropy() else .{});
        var w: block.Window = .{ .out = out, .at = at, .start = at, .size = h.window };
        if (dictionary) |x| w.old = x.content;
        while (true) {
            if (in.len - from < 3) return error.Truncated;
            const x: frame.BlockHeader = .parse(in[from..][0..3]);
            from += 3;
            if (x.kind == .reserved or x.size > h.blockMax()) return error.Corrupt;
            if (in.len - from < x.body()) return error.Truncated;
            var limit = h.blockMax();
            if (h.content) |n| limit = @intCast(@min(limit, n - (w.at - at)));
            const short = out.len - w.at < limit;
            if (short) limit = out.len - w.at;
            // Without room for a whole block the data may be sound and only too long.
            writeBlock(d.blocks, &w, x, in[from..][0..x.body()], limit) catch |e|
                return if (short) error.NoSpaceLeft else e;
            from += x.body();
            if (x.last) break;
        }
        const got = out[at..w.at];
        if (h.content) |n| if (n != got.len) return error.Corrupt;
        at = w.at;
        if (h.checksum) {
            if (in.len - from < 4) return error.Truncated;
            const want = std.mem.readInt(u32, in[from..][0..4], .little);
            from += 4;
            if (d.options.checksum == .verify and want != @as(u32, @truncate(std.hash.XxHash64.hash(0, got)))) return error.ChecksumMismatch;
        }
    }
    return at;
}
