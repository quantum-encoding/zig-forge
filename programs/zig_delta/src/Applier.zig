//! Applying a patch, a piece at a time and without any input or output of its own.
//! Memory is the window of the patch, 8 MiB at most, and about 9 MiB.
//!
//! The source is hashed before anything is taken from it. The result is hashed as it is
//! given out: until `apply` says `done`, nobody may use it.

const std = @import("std");
const zstd = @import("zstd");
const differences = @import("differences.zig");
const format = @import("format.zig");
const Source = @import("Source.zig");
const Allocator = std.mem.Allocator;

const Applier = @This();

/// What the result has to be, from somebody who is trusted.
pub const Expected = struct { size: u64, hash: format.Hash };

pub const Options = struct {
    /// Without this the patch itself says what its result is: that finds damage, but
    /// whoever made the patch chose the result.
    expected: ?Expected = null,
    /// A larger result is refused before anything is read or given out.
    result_max: u64 = format.size_max,
    /// A patch that needs a larger window is refused.
    window_log_max: u5 = format.window_log_max,
};

pub const Error = error{
    OutOfMemory,
    /// It does not begin like a patch of this version.
    NotPatch,
    Corrupt,
    Truncated,
    /// There is something behind the end of the patch.
    Trailing,
    /// The source is not the file that the patch was made for.
    WrongSource,
    /// The patch makes something else than `expected`.
    Unexpected,
    /// The result is larger than `result_max`.
    TooLarge,
    WindowTooLarge,
    /// What came out does not have the hash that it has to have.
    WrongResult,
    ReadFailed,
};

pub const Step = struct {
    /// Bytes taken from the patch and put into the output.
    in: usize,
    out: usize,
    /// All of the result was given out, and it is right.
    done: bool = false,
};

const chunk = 1 << 16;
const margin = differences.margin;

const State = union(enum) { header, segment, held, piece, copy, extra, end, done, failed: Error };

gpa: Allocator,
/// The old file.
source: Source,
options: Options,
decoder: zstd.Decoder,
/// Header of the patch or of a segment; then the rest of the segment.
held: []u8,
held_len: usize = 0,
/// Bytes of the source.
old: []u8,
/// Bytes of the result, of which `ready[given..made]` were not given out yet.
ready: []u8,
given: usize = 0,
made: usize = 0,
/// From the first segment on that copies.
model: ?*differences.Model = null,
state: State = .header,
header: format.Header = undefined,
hash: format.Sha256 = .init(.{}),
/// Bytes of the result so far.
total: u64 = 0,
frame_ended: bool = false,

seg: format.Segment = undefined,
columns: [3]format.Numbers = undefined,
pieces: u32 = 0,
/// There is a coder only for a segment that copies.
coder: ?differences.Coder(.decode) = null,
/// What is left of the extra bytes of the segment, and of the piece.
extra: []const u8 = &.{},
copy_left: u64 = 0,
extra_left: u64 = 0,
/// Place in the source.
at: u64 = 0,

pub fn init(gpa: Allocator, source: Source, options: Options) Error!Applier {
    const held = try gpa.alloc(u8, format.segment_max);
    errdefer gpa.free(held);
    const old = try gpa.alloc(u8, chunk + 2 * margin);
    errdefer gpa.free(old);
    const ready = try gpa.alloc(u8, chunk);
    errdefer gpa.free(ready);
    const log = @min(options.window_log_max, format.window_log_max);
    return .{
        .gpa = gpa,
        .source = source,
        .options = options,
        .decoder = try .init(gpa, .{ .window_max = @as(u64, 1) << log }),
        .held = held,
        .old = old,
        .ready = ready,
    };
}

pub fn deinit(a: *Applier) void {
    a.decoder.deinit();
    a.gpa.free(a.held);
    a.gpa.free(a.old);
    a.gpa.free(a.ready);
    if (a.model) |m| m.destroy(a.gpa);
    a.* = undefined;
}

/// Apply until `in` is used up, `out` is full or all is `done`. Nothing happens only if
/// more input is needed or `out` is empty. After an error there is only that.
pub fn apply(a: *Applier, in: []const u8, out: []u8) Error!Step {
    if (a.state == .failed) return a.state.failed;
    return a.run(in, out) catch |e| {
        a.state = .{ .failed = e };
        return e;
    };
}

/// To be called when the patch has ended before `apply` said `done`.
pub fn finish(a: *const Applier) Error!void {
    switch (a.state) {
        .failed => |e| return e,
        .done => {},
        else => return error.Truncated,
    }
}

fn run(a: *Applier, in: []const u8, out: []u8) Error!Step {
    var s: Step = .{ .in = 0, .out = 0 };
    while (true) {
        const k = @min(out.len - s.out, a.made - a.given);
        @memcpy(out[s.out..][0..k], a.ready[a.given..][0..k]);
        a.given += k;
        s.out += k;
        if (a.given < a.made) return s;
        try a.turn(in, &s) orelse return s;
    }
}

/// Go on to the next state, or make something ready. Null if there is no way on now.
fn turn(a: *Applier, in: []const u8, s: *Step) Error!?void {
    switch (a.state) {
        .failed => unreachable,
        .header => {
            const n = @min(in.len - s.in, format.header_len - a.held_len);
            @memcpy(a.held[a.held_len..][0..n], in[s.in..][0..n]);
            s.in += n;
            a.held_len += n;
            if (a.held_len < format.header_len) return null;
            a.held_len = 0;
            a.header = try .read(a.held[0..format.header_len]);
            try a.check();
            a.state = if (a.header.result_size == 0) .end else .segment;
        },
        .segment => {
            if (!try a.fill(in, s, format.segment_head_len)) return null;
            a.seg = try .read(a.held[0..format.segment_head_len]);
            a.state = .held;
        },
        .held => {
            if (!try a.fill(in, s, a.seg.len())) return null;
            try a.divide();
            a.state = .piece;
        },
        .piece => try a.next(),
        .copy => {
            const n: usize = @intCast(@min(a.copy_left, chunk));
            const o = a.old[0 .. n + 2 * margin];
            const before: usize = @intCast(@min(a.at, margin));
            const behind: usize = @intCast(@min(a.source.size - a.at - n, margin));
            @memset(o[0..margin], 0);
            @memset(o[margin + n ..], 0);
            try a.source.read(a.at - before, o[margin - before .. margin + n + behind]);
            const c = &a.coder.?;
            a.model.?.code(.decode, c, o, a.at, a.ready[0..n]);
            if (c.short) return error.Corrupt;
            for (a.ready[0..n], o[margin..][0..n]) |*x, y| x.* +%= y;
            a.at += n;
            a.copy_left -= n;
            a.give(n);
            if (a.copy_left == 0) a.state = .extra;
        },
        .extra => {
            const n: usize = @intCast(@min(a.extra_left, chunk));
            @memcpy(a.ready[0..n], a.extra[0..n]);
            a.extra = a.extra[n..];
            a.extra_left -= n;
            a.give(n);
            if (a.extra_left == 0) a.state = .piece;
        },
        .end => {
            // The compressed data has to end here as well.
            while (!a.frame_ended) {
                var none: [1]u8 = undefined;
                const before = s.in;
                if (try a.decode(in, s, &none) != 0) return error.Corrupt;
                if (!a.frame_ended and s.in == before) return null;
            }
            var h: format.Hash = undefined;
            a.hash.final(&h);
            if (!std.mem.eql(u8, &h, &a.header.result_hash)) return error.WrongResult;
            a.state = .done;
        },
        .done => {
            if (s.in < in.len) return error.Trailing;
            s.done = true;
            return null;
        },
    }
}

/// Everything that can be refused before there is any output.
fn check(a: *Applier) Error!void {
    const h = &a.header;
    if (h.result_size > a.options.result_max) return error.TooLarge;
    if (a.options.expected) |x| {
        if (h.result_size != x.size or !std.mem.eql(u8, &h.result_hash, &x.hash)) return error.Unexpected;
    }
    if (h.source_size != a.source.size) return error.WrongSource;
    var sha: format.Sha256 = .init(.{});
    var at: u64 = 0;
    while (at < h.source_size) {
        const n: usize = @intCast(@min(h.source_size - at, chunk));
        try a.source.read(at, a.old[0..n]);
        sha.update(a.old[0..n]);
        at += n;
    }
    var got: format.Hash = undefined;
    sha.final(&got);
    if (!std.mem.eql(u8, &got, &h.source_hash)) return error.WrongSource;
}

fn decode(a: *Applier, in: []const u8, s: *Step, out: []u8) Error!usize {
    if (a.frame_ended) return error.Corrupt;
    const d = a.decoder.decode(in[s.in..], out) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.WindowTooLarge => error.WindowTooLarge,
        else => error.Corrupt,
    };
    s.in += d.in;
    a.frame_ended = d.frame_end;
    return d.out;
}

/// Whether `held` has its first `n` bytes. It is empty for the next time then.
fn fill(a: *Applier, in: []const u8, s: *Step, n: usize) Error!bool {
    while (a.held_len < n) {
        const before = s.in;
        const d = try a.decode(in, s, a.held[a.held_len..n]);
        a.held_len += d;
        if (d == 0 and s.in == before) return false;
    }
    a.held_len = 0;
    return true;
}

/// Find the three columns of the controls, and check what can be checked of all pieces.
fn divide(a: *Applier) Error!void {
    var r: format.Numbers = .{ .b = a.held[0..a.seg.controls] };
    var bytes: u64 = 0;
    var extra: u64 = 0;
    for (&a.columns, 0..) |*c, i| {
        c.* = .{ .b = r.b, .at = r.at };
        for (0..a.seg.pieces) |_| {
            const v = try r.next();
            if (i == 2) continue;
            // Neither sum can overflow, being within the result.
            if (v > a.header.result_size - a.total - bytes) return error.Corrupt;
            bytes += v;
            if (i == 1) extra += v;
        }
    }
    if (r.at != r.b.len or extra != a.seg.extra) return error.Corrupt;
    a.extra = a.held[a.seg.controls..][0..a.seg.extra];
    a.pieces = a.seg.pieces;
    if (bytes == extra) {
        if (a.seg.differences > 0) return error.Corrupt;
        a.coder = null;
    } else {
        if (a.model == null) a.model = try .create(a.gpa);
        a.coder = .init(a.held[a.seg.controls + a.seg.extra ..][0..a.seg.differences]);
    }
}

fn next(a: *Applier) Error!void {
    if (a.pieces == 0) {
        if (a.coder) |c| if (c.short or c.at < c.in.len) return error.Corrupt;
        a.state = if (a.total == a.header.result_size) .end else .segment;
        return;
    }
    a.pieces -= 1;
    a.copy_left = try a.columns[0].next();
    a.extra_left = try a.columns[1].next();
    if (a.copy_left == 0 and a.extra_left == 0) return error.Corrupt;
    const seek = format.unfold(try a.columns[2].next());
    const at = @as(i128, a.at) + seek;
    if (at < 0 or at > a.source.size or a.copy_left > a.source.size - @as(u64, @intCast(at))) return error.Corrupt;
    a.at = @intCast(at);
    if (a.copy_left > 0) a.model.?.piece(@truncate(a.at -% a.total));
    a.state = if (a.copy_left > 0) .copy else .extra;
}

fn give(a: *Applier, n: usize) void {
    a.hash.update(a.ready[0..n]);
    a.given = 0;
    a.made = n;
    a.total += n;
}
