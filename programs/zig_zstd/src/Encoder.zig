//! Encoding of one frame after another, a piece at a time and without any input or
//! output of its own.

const std = @import("std");
const bits = @import("bits.zig");
const block_encode = @import("block_encode.zig");
const long_match = @import("long.zig");
const match = @import("match.zig");
const optimal = @import("optimal.zig");
const params = @import("params.zig");
const tables = @import("tables.zig");
const Dictionary = @import("dictionary.zig").Dictionary;

const Encoder = @This();

pub const Params = params.Params;
pub const Strategy = params.Strategy;

pub const Options = struct {
    /// 1 to 22, from fast to small; negative ones are faster still.
    level: i32 = Params.level_default,
    /// The logarithm of the window, 10 to 31, instead of the level's. A decoder needs as
    /// much memory, and may refuse more than 23 (RFC 9659) or 27 (zstd).
    window_log: ?u5 = null,
    /// Look for long matches in all of the window, which is then 27 if not given.
    long: bool = false,
    checksum: bool = true,
    /// Of the frame. It is written to the header and has to be right.
    content_size: ?u64 = null,
    /// Has to live as long as the encoder. The decoder needs the same.
    dictionary: ?*const Dictionary = null,
    /// Write the dictionary's number to the header.
    dictionary_id: bool = true,
};

pub const Error = error{
    OutOfMemory,
    /// `window_log` is less than 10 or more than 31.
    WindowInvalid,
    /// There was more or less data than `content_size`.
    SizeMismatch,
};

pub const Mode = enum {
    /// Take input, and give out what is ready.
    run,
    /// Give out everything, so that a decoder gets all of the data up to here.
    flush,
    /// This is the end of the frame.
    end,
};

pub const Step = struct {
    /// Bytes taken from the input and put into the output.
    in: usize,
    out: usize,
    /// All input was taken and all that the mode asks for was given out.
    done: bool = false,
};

const block_max = tables.block_max;
const pending_max = block_max + 4096;

/// Everything large that does not depend on the level.
const Work = struct {
    blocks: block_encode.Blocks = .{},
    seqs: [block_encode.sequences_max]block_encode.Sequence = undefined,
    literals: [block_max + 32]u8 = undefined,
    pending: [pending_max]u8 = undefined,
    longs: [block_max / 32 + 1]long_match.Long = undefined,
};

gpa: std.mem.Allocator,
options: Options,
work: *Work,
finder: ?match.Finder = null,
parser: ?*optimal.Parser = null,
long: ?long_match.Finder = null,
/// What is remembered and what is still to be encoded: `buffer[at..end]`.
buffer: []u8 = &.{},
at: usize = 0,
end: usize = 0,
/// Where the frame begins in the buffer, after a dictionary; 0 when that is gone.
origin: usize = 0,
/// Bytes of the frame that were encoded.
total: u64 = 0,
size: ?u64 = null,
hash: std.hash.XxHash64 = .init(0),
started: bool = false,
ended: bool = false,
ready: usize = 0,
given: usize = 0,

pub fn init(gpa: std.mem.Allocator, options: Options) Error!Encoder {
    if (options.window_log) |w| if (w < 10) return error.WindowInvalid;
    const work = try gpa.create(Work);
    work.blocks = .{};
    return .{ .gpa = gpa, .options = options, .work = work };
}

pub fn deinit(e: *Encoder) void {
    e.release();
    e.gpa.free(e.buffer);
    if (e.parser) |p| e.gpa.destroy(p);
    e.gpa.destroy(e.work);
    e.* = undefined;
}

fn release(e: *Encoder) void {
    if (e.finder) |*f| f.deinit();
    e.finder = null;
    if (e.long) |*f| f.deinit();
    e.long = null;
}

/// For another frame, also after an error. `content_size` is the next one's.
pub fn reset(e: *Encoder, content_size: ?u64) void {
    e.options.content_size = content_size;
    e.at = 0;
    e.end = 0;
    e.started = false;
    e.ended = false;
    e.ready = 0;
    e.given = 0;
}

/// Encode until `in` is used up and what the mode asks for is given out (`done`), or
/// `out` is full. After the end of a frame, `reset` begins another.
pub fn encode(e: *Encoder, in: []const u8, out: []u8, mode: Mode) Error!Step {
    var s: Step = .{ .in = 0, .out = 0 };
    while (true) {
        const n = @min(out.len - s.out, e.ready - e.given);
        @memcpy(out[s.out..][0..n], e.work.pending[e.given..][0..n]);
        s.out += n;
        e.given += n;
        if (e.given < e.ready) return s;
        e.ready = 0;
        e.given = 0;
        if (e.ended) {
            s.done = s.in == in.len;
            return s;
        }
        s.in += try e.take(in[s.in..]);
        const waiting = e.end - e.at;
        const all = s.in == in.len;
        const block = e.blockSize();
        // A full block waits for one more byte, since the last one has to be marked.
        if (waiting <= block) {
            if (!all) continue;
            switch (mode) {
                .run => return .{ .in = s.in, .out = s.out, .done = true },
                .flush => if (waiting == 0) return .{ .in = s.in, .out = s.out, .done = true },
                .end => {},
            }
        }
        const last = mode == .end and all and waiting <= block;
        if (!e.started) {
            if (e.options.content_size) |x| {
                if (last and x != waiting) return error.SizeMismatch;
                e.size = x;
            } else e.size = if (last) waiting else null;
            try e.start(null);
        }
        const k = @min(waiting, e.blockSize());
        const really_last = last and k == waiting;
        try e.encodeBlock(e.buffer[0..e.end], e.at, e.at + k, really_last);
        e.at += k;
        e.ended = really_last;
    }
}

/// How much is encoded at a time, before the window is known too much of it.
fn blockSize(e: *const Encoder) usize {
    if (!e.started) return block_max;
    var n: u64 = @min(block_max, e.finder.?.size);
    if (e.size) |x| n = @min(n, @max(x, 1));
    return @intCast(n);
}

/// Copy input to the buffer, up to one byte more than a block.
fn take(e: *Encoder, in: []const u8) error{OutOfMemory}!usize {
    const n = @min(in.len, block_max + 1 -| (e.end - e.at));
    if (n == 0) return 0;
    if (e.buffer.len - e.end < n) try e.room(n);
    @memcpy(e.buffer[e.end..][0..n], in[0..n]);
    e.end += n;
    return n;
}

fn room(e: *Encoder, n: usize) error{OutOfMemory}!void {
    if (e.started) {
        const window = e.finder.?.size;
        const most = @max(window, e.origin) + std.math.clamp(window, 1 << 20, 8 << 20);
        if (e.end + n > most) {
            const drop = e.at -| window;
            std.debug.assert(drop > 0);
            @memmove(e.buffer[0 .. e.end - drop], e.buffer[drop..e.end]);
            e.finder.?.slide(@intCast(drop));
            if (e.long) |*f| f.slide(@intCast(drop));
            e.at -= drop;
            e.end -= drop;
            e.origin -|= drop;
        }
        if (e.buffer.len - e.end >= n) return;
        const want = std.math.clamp(e.buffer.len * 2, e.end + n, @max(most, e.end + n));
        e.buffer = try e.gpa.realloc(e.buffer, want);
        return;
    }
    e.buffer = try e.gpa.realloc(e.buffer, @max(e.end + n, @min(2 * e.buffer.len, 2 * block_max)));
}

/// Choose the parameters, now that as much as possible is known, and write the header.
/// `whole` is all of the data if it need not be copied.
fn start(e: *Encoder, whole: ?[]const u8) Error!void {
    const dictionary: []const u8 = if (e.options.dictionary) |d| d.content else "";
    const known: ?u64 = if (e.size) |n| n +| dictionary.len else null;
    var p: Params = .of(e.options.level, known);
    if (e.options.long and e.options.window_log == null) p.window = 27;
    if (e.options.window_log) |w| p.window = w;
    p = p.fit(known);

    const same = if (e.finder) |*f| std.meta.eql(f.p, p) else false;
    if (same) e.finder.?.clear() else {
        e.release();
        e.finder = try .init(e.gpa, p);
        // For the comparison with the next frame's.
        p = e.finder.?.p;
    }
    if (e.long) |*f| {
        f.deinit();
        e.long = null;
    }
    const best = @intFromEnum(p.strategy) >= @intFromEnum(Strategy.optimal);
    if (e.options.long or (best and p.window >= 27)) e.long = try .init(e.gpa, p.window, if (@intFromEnum(p.strategy) >= @intFromEnum(Strategy.ultra)) 32 else 64);
    if (best) {
        if (e.parser == null) e.parser = try e.gpa.create(optimal.Parser);
        e.parser.?.reset();
    }

    e.origin = 0;
    if (whole == null and dictionary.len > 0) {
        // Before the data, as far as the window goes.
        const d = dictionary[dictionary.len - @min(dictionary.len, e.finder.?.size) ..];
        const n = d.len + e.end;
        if (e.buffer.len < n) e.buffer = try e.gpa.realloc(e.buffer, n);
        @memmove(e.buffer[d.len..n], e.buffer[0..e.end]);
        @memcpy(e.buffer[0..d.len], d);
        e.at = d.len;
        e.end = n;
        e.origin = d.len;
        e.finder.?.b = e.buffer[0..n];
        e.finder.?.load(d.len);
        if (e.long) |*f| _ = f.find(e.buffer[0..n], 0, d.len, 1, &.{});
    }
    e.work.blocks.reset(e.options.dictionary);
    e.work.blocks.raw_literals = p.strategy == .fast and p.target > 0;
    e.total = 0;
    e.hash = .init(0);
    e.started = true;
    e.ready = e.header(&e.work.pending);
}

fn header(e: *const Encoder, out: []u8) usize {
    const window = @as(u64, 1) << e.finder.?.p.window;
    const single = if (e.size) |n| n <= window else false;
    std.mem.writeInt(u32, out[0..4], tables.magic, .little);
    const id = if (e.options.dictionary_id) if (e.options.dictionary) |d| d.id else 0 else 0;
    const id_flag: u8 = if (id == 0) 0 else if (id < 1 << 8) 1 else if (id < 1 << 16) 2 else 3;
    const size_flag: u8 = if (e.size) |n| if (n < 256) 0 else if (n < 65536 + 256) 1 else if (n < 1 << 32) 2 else 3 else 0;
    out[4] = size_flag << 6 | @as(u8, @intFromBool(single)) << 5 | @as(u8, @intFromBool(e.options.checksum)) << 2 | id_flag;
    var at: usize = 5;
    if (!single) {
        out[at] = @as(u8, e.finder.?.p.window - 10) << 3;
        at += 1;
    }
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, id, .little);
    const id_len = ([4]usize{ 0, 1, 2, 4 })[id_flag];
    @memcpy(out[at..][0..id_len], b[0..id_len]);
    at += id_len;
    if (e.size) |n| {
        std.mem.writeInt(u64, &b, if (size_flag == 1) n - 256 else n, .little);
        const len = ([4]usize{ 1, 2, 4, 8 })[size_flag];
        @memcpy(out[at..][0..len], b[0..len]);
        at += len;
    }
    return at;
}

/// `b[from..to]`, with everything before it that is remembered.
fn encodeBlock(e: *Encoder, b: []const u8, from: usize, to: usize, last: bool) Error!void {
    const f = &e.finder.?;
    const n = to - from;
    if (e.size) |x| if (n > x - e.total or (last and e.total + n != x)) return error.SizeMismatch;
    const first = e.total == 0;
    e.total += n;
    if (e.options.checksum) e.hash.update(b[from..to]);
    if (n == 0) {
        e.blockHeader(last, 0, 0);
    } else {
        // Once the window is full the dictionary is out of reach.
        if (e.total > f.size) f.low = @max(f.low, e.origin);
        f.b = b;
        const w = e.work;
        var s: match.Store = .{ .seqs = &w.seqs, .literals = &w.literals };
        var r = w.blocks.repeat;
        var at = from;
        if (e.long) |*l| for (l.find(b, from, to, f.low, &w.longs)) |m| {
            const rest = e.parse(at, m.at, &r, &s, first and at == from);
            s.put(b, rest, m.at, m.len, m.offset);
            r.update(@intCast(m.offset), @intCast(m.at - rest));
            at = m.at + m.len;
        };
        // Nothing is gained by entering all of a long match.
        if (at > f.next + 1024) f.next = @max(f.next, at - @min(512, at - f.next - 1024));
        const rest = e.parse(at, to, &r, &s, first and at == from);
        @memcpy(s.literals[s.at..][0 .. to - rest], b[rest..to]);
        s.at += to - rest;
        const best = @intFromEnum(f.p.strategy) >= @intFromEnum(Strategy.optimal);
        e.split(b[from..to], s.literals[0..s.at], s.seqs[0..s.n], last, first, if (best) 6 else 0);
    }
    if (last and e.options.checksum) {
        std.mem.writeInt(u32, e.work.pending[e.ready..][0..4], @truncate(e.hash.final()), .little);
        e.ready += 4;
    }
}

fn parse(e: *Encoder, from: usize, to: usize, r: *block_encode.Repeat, s: *match.Store, first: bool) usize {
    const f = &e.finder.?;
    return switch (f.p.strategy) {
        .fast => f.fast(from, to, r, s),
        .double => f.double(from, to, r, s),
        .greedy, .lazy, .lazy2, .tree => f.lazy(from, to, r, s),
        .optimal, .ultra => e.parser.?.parse(f, from, to, r, s, false),
        .ultra2 => e.parser.?.parse(f, from, to, r, s, first and e.origin == 0),
    };
}

/// Write one block, or several if those are smaller together.
fn split(e: *Encoder, plain: []const u8, literals: []const u8, seqs: []const block_encode.Sequence, last: bool, first: bool, depth: u8) void {
    if (depth > 0 and seqs.len >= 300) {
        const half = seqs.len / 2;
        var lits: usize = 0;
        var bytes: usize = 0;
        for (seqs[0..half]) |s| {
            lits += s.literals;
            bytes += s.literals + s.match;
        }
        const x = &e.work.blocks;
        if (x.estimate(literals[0..lits], seqs[0..half]) + x.estimate(literals[lits..], seqs[half..]) < x.estimate(literals, seqs)) {
            e.split(plain[0..bytes], literals[0..lits], seqs[0..half], false, first, depth - 1);
            e.split(plain[bytes..], literals[lits..], seqs[half..], last, false, depth - 1);
            return;
        }
    }
    const n = plain.len;
    const out = e.work.pending[e.ready + 3 ..];
    // Decoders before zstd 1.4.4 do not take a frame that begins with a repeated byte.
    if (!first and std.mem.allEqual(u8, plain, plain[0])) {
        e.blockHeader(last, 1, n);
        out[0] = plain[0];
        e.ready += 1;
        return;
    }
    if (n > 8) if (e.work.blocks.write(literals, seqs, out[0..n])) |size| {
        if (size + n / 64 + 2 < n) {
            e.work.blocks.commit();
            e.blockHeader(last, 2, size);
            e.ready += size;
            return;
        }
    };
    e.blockHeader(last, 0, n);
    @memcpy(out[0..n], plain);
    e.ready += n;
}

fn blockHeader(e: *Encoder, last: bool, kind: u24, size: usize) void {
    std.mem.writeInt(u24, e.work.pending[e.ready..][0..3], @as(u24, @intCast(size)) << 3 | kind << 1 | @intFromBool(last), .little);
    e.ready += 3;
}

/// The most that data of this size can become in one frame.
pub fn bound(n: usize) usize {
    return n + (n / 1024 + 1) * 3 + 64;
}

/// Encode a whole frame at once, and append it to `out`. `content_size` is not looked at.
pub fn encodeAll(e: *Encoder, in: []const u8, out: *std.ArrayList(u8)) Error!void {
    e.reset(in.len);
    if (e.options.dictionary != null or in.len >= 1 << 31) {
        var s: usize = 0;
        while (true) {
            try out.ensureUnusedCapacity(e.gpa, pending_max);
            const x = try e.encode(in[s..], out.unusedCapacitySlice(), .end);
            s += x.in;
            out.items.len += x.out;
            if (x.done) return;
        }
    }
    e.size = in.len;
    try e.start(in);
    var at: usize = 0;
    while (true) {
        const n = @min(in.len - at, e.blockSize());
        const last = at + n == in.len;
        try e.encodeBlock(in, at, at + n, last);
        try out.appendSlice(e.gpa, e.work.pending[0..e.ready]);
        e.ready = 0;
        at += n;
        if (last) break;
    }
    e.ended = true;
}
