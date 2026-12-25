//! Applying the patches of bsdiff 4 ("BSDIFF40"), as its bspatch does. Such a patch says
//! nothing about the files it belongs to: what comes out is right only if `expected` was
//! given, and `read` said `done`. Memory is about 11 MiB at most.

const std = @import("std");
const Applier = @import("Applier.zig");
const Bzip2 = @import("Bzip2.zig");
const Source = @import("Source.zig");
const format = @import("format.zig");
const Allocator = std.mem.Allocator;

const Bsdiff = @This();

pub const magic = "BSDIFF40";
const header_len = 32;
const chunk = 1 << 16;
/// Controls that give nothing, beyond as many as give something. Bsdiff writes one at times.
const idle_max = 1000;

pub const Options = struct {
    expected: ?Applier.Expected = null,
    result_max: u64 = format.size_max,
};

pub const Error = error{ TooLarge, Unexpected, WrongResult, NotPatch } || Bzip2.Error;

pub const Step = struct { out: usize, done: bool = false };

gpa: Allocator,
source: Source,
expected: ?Applier.Expected,
size: u64,
controls: Bzip2,
differences: Bzip2,
extra: Bzip2,
old: []u8,
hash: format.Sha256 = .init(.{}),
total: u64 = 0,
copy_left: u64 = 0,
extra_left: u64 = 0,
idle: usize = 0,
/// How far to go in the source after the extra bytes.
seek: i64 = 0,
/// Place in the source. It may lie outside, where all bytes count as 0.
at: i64 = 0,
failed: ?Error = null,

pub fn init(gpa: Allocator, source: Source, patch: Source, options: Options) Error!Bsdiff {
    var h: [header_len]u8 = @splat(0);
    const n: usize = @intCast(@min(patch.size, h.len));
    try patch.read(0, h[0..n]);
    if (!std.mem.eql(u8, h[0..8], magic)) return error.NotPatch;
    if (n < h.len) return error.Truncated;
    var lens: [3]u64 = undefined;
    for (&lens, 1..) |*l, i| l.* = std.math.cast(u64, number(h[8 * i ..][0..8])) orelse return error.Corrupt;
    const behind = patch.size - header_len;
    if (lens[0] > behind or lens[1] > behind - lens[0]) return error.Truncated;
    if (lens[2] > options.result_max or lens[2] > format.size_max) return error.TooLarge;
    if (options.expected) |x| if (x.size != lens[2]) return error.Unexpected;
    const a = header_len + lens[0];
    const b = a + lens[1];
    return .{
        .gpa = gpa,
        .source = source,
        .expected = options.expected,
        .size = lens[2],
        .controls = .init(gpa, patch, header_len, a),
        .differences = .init(gpa, patch, a, b),
        .extra = .init(gpa, patch, b, patch.size),
        .old = try gpa.alloc(u8, chunk),
    };
}

pub fn deinit(b: *Bsdiff) void {
    b.controls.deinit();
    b.differences.deinit();
    b.extra.deinit();
    b.gpa.free(b.old);
    b.* = undefined;
}

/// Fill `out` as far as there is something.
pub fn read(b: *Bsdiff, out: []u8) Error!Step {
    if (b.failed) |e| return e;
    return b.run(out) catch |e| {
        b.failed = e;
        return e;
    };
}

fn run(b: *Bsdiff, out: []u8) Error!Step {
    var n: usize = 0;
    while (true) {
        if (b.copy_left > 0) {
            const k: usize = @intCast(@min(out.len - n, b.copy_left, chunk));
            if (k == 0) return .{ .out = n };
            const o = out[n..][0..k];
            if (try b.differences.read(o) != k) return error.Truncated;
            try b.add(o);
            b.at = std.math.add(i64, b.at, @intCast(k)) catch return error.Corrupt;
            b.copy_left -= k;
            n += k;
            b.give(o);
        } else if (b.extra_left > 0) {
            const k: usize = @intCast(@min(out.len - n, b.extra_left));
            if (k == 0) return .{ .out = n };
            const o = out[n..][0..k];
            if (try b.extra.read(o) != k) return error.Truncated;
            b.extra_left -= k;
            n += k;
            b.give(o);
        } else if (b.total == b.size) {
            if (b.expected) |x| {
                var h: format.Hash = undefined;
                var sha = b.hash;
                sha.final(&h);
                if (!std.mem.eql(u8, &h, &x.hash)) return error.WrongResult;
            }
            return .{ .out = n, .done = true };
        } else {
            b.at = std.math.add(i64, b.at, b.seek) catch return error.Corrupt;
            var c: [24]u8 = undefined;
            if (try b.controls.read(&c) != c.len) return error.Truncated;
            const left = b.size - b.total;
            const copy = std.math.cast(u64, number(c[0..8])) orelse return error.Corrupt;
            if (copy > left) return error.Corrupt;
            const extra = std.math.cast(u64, number(c[8..16])) orelse return error.Corrupt;
            if (extra > left - copy) return error.Corrupt;
            if (copy == 0 and extra == 0) b.idle += 1 else b.idle -|= 1;
            if (b.idle > idle_max) return error.Corrupt;
            b.copy_left = copy;
            b.extra_left = extra;
            b.seek = number(c[16..24]);
        }
    }
}

/// Add the bytes of the source from `at` on.
fn add(b: *Bsdiff, o: []u8) Error!void {
    const size: i128 = b.source.size;
    const from = std.math.clamp(@as(i128, b.at), 0, size);
    const to = std.math.clamp(@as(i128, b.at) + o.len, 0, size);
    if (from >= to) return;
    const old = b.old[0..@intCast(to - from)];
    try b.source.read(@intCast(from), old);
    for (o[@intCast(from - b.at)..][0..old.len], old) |*x, y| x.* +%= y;
}

fn give(b: *Bsdiff, o: []const u8) void {
    b.hash.update(o);
    b.total += o.len;
}

/// Bit 63 is the sign, the others are the size.
fn number(b: *const [8]u8) i64 {
    const v = std.mem.readInt(u64, b, .little);
    const size: i64 = @intCast(v & std.math.maxInt(i64));
    return if (v >> 63 == 1) -size else size;
}
