//! Copying for the LZ77 formats. Whole pieces of 16 bytes are copied where there is room
//! for them, so what follows the bytes asked for is overwritten, but never beyond the buffer.

const std = @import("std");
const assert = std.debug.assert;

const piece = 16;

/// Bytes that come from the input: `in[from..][0..n]` to `out[at..]`.
pub inline fn literal(out: []u8, at: usize, in: []const u8, from: usize, n: usize) void {
    assert(n <= out.len - at and n <= in.len - from);
    if (n <= piece and out.len - at >= piece and in.len - from >= piece) {
        out[at..][0..piece].* = in[from..][0..piece].*;
    } else @memcpy(out[at..][0..n], in[from..][0..n]);
}

/// `n` bytes from `offset` back, which may overlap what they become.
pub inline fn match(out: []u8, at: usize, offset: usize, n: usize) void {
    assert(offset > 0 and offset <= at and n <= out.len - at);
    if (offset >= piece and out.len - at >= n + piece) {
        var i: usize = 0;
        while (i < n) : (i += piece) {
            const v: @Vector(piece, u8) = out[at - offset + i ..][0..piece].*;
            out[at + i ..][0..piece].* = v;
        }
    } else if (offset >= n) {
        @memcpy(out[at..][0..n], out[at - offset ..][0..n]);
    } else if (offset == 1) {
        @memset(out[at..][0..n], out[at - 1]);
    } else {
        // Every round doubles what repeats.
        var done: usize = 0;
        while (done < n) {
            const k = @min(offset + done, n - done);
            @memcpy(out[at + done ..][0..k], out[at - offset ..][0..k]);
            done += k;
        }
    }
}

test match {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..20000) |_| {
        var a: [200]u8 = undefined;
        r.bytes(&a);
        var b = a;
        const len = r.intRangeAtMost(usize, 100, 200);
        const at = r.intRangeAtMost(usize, 1, 99);
        const offset = r.intRangeAtMost(usize, 1, at);
        const n = r.intRangeAtMost(usize, 0, len - at);
        match(a[0..len], at, offset, n);
        for (at..at + n) |i| b[i] = b[i - offset];
        try std.testing.expectEqualSlices(u8, b[0 .. at + n], a[0 .. at + n]);
        try std.testing.expectEqualSlices(u8, b[len..], a[len..]);
    }
}
