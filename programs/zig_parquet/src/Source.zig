//! Where a file comes from: memory, or anything that can read at an offset.

const std = @import("std");
const Source = @This();

pub const Error = error{ReadFailed};

size: u64,
from: union(enum) {
    /// The whole file. Nothing is copied that does not have to be.
    memory: []const u8,
    reader: struct {
        context: *anyopaque,
        /// Fill all of `out` with what is at `offset`. Both lie inside the file.
        read: *const fn (context: *anyopaque, offset: u64, out: []u8) Error!void,
    },
},

pub fn memory(b: []const u8) Source {
    return .{ .size = b.len, .from = .{ .memory = b } };
}

pub fn read(s: *const Source, offset: u64, out: []u8) Error!void {
    if (offset > s.size or out.len > s.size - offset) return error.ReadFailed;
    switch (s.from) {
        .memory => |b| @memcpy(out, b[@intCast(offset)..][0..out.len]),
        .reader => |r| try r.read(r.context, offset, out),
    }
}

/// A view of the file that moves forward, and reads ahead.
pub const Window = struct {
    source: *const Source,
    gpa: std.mem.Allocator,
    /// How much to read at once, if there is so much.
    ahead: usize,
    /// Nothing from here on is read.
    end: u64,
    buffer: []u8 = &.{},
    at: u64 = 0,
    len: usize = 0,

    pub fn deinit(w: *Window) void {
        w.gpa.free(w.buffer);
        w.* = undefined;
    }

    /// At least `n` bytes at `offset`, and more if they are there already. `n` has to be
    /// inside the file and before `end`. Good until the next call.
    pub fn get(w: *Window, offset: u64, n: usize) (Error || error{OutOfMemory})![]const u8 {
        std.debug.assert(offset <= w.end and n <= w.end - offset and w.end <= w.source.size);
        if (w.source.from == .memory) return w.source.from.memory[@intCast(offset)..@intCast(w.end)];
        if (offset >= w.at and offset - w.at <= w.len and w.len - (offset - w.at) >= n) return w.buffer[@intCast(offset - w.at)..w.len];
        const want: usize = @intCast(@min(@max(n, w.ahead), w.end - offset));
        // What is there already is not read again.
        const have: []const u8 = if (offset >= w.at and offset - w.at < w.len) w.buffer[@intCast(offset - w.at)..w.len] else &.{};
        if (want > w.buffer.len) {
            const new = try w.gpa.alloc(u8, want);
            @memcpy(new[0..have.len], have);
            w.gpa.free(w.buffer);
            w.buffer = new;
        } else std.mem.copyForwards(u8, w.buffer[0..have.len], have);
        w.at = offset;
        w.len = have.len;
        if (have.len < want) try w.source.read(offset + have.len, w.buffer[have.len..want]);
        w.len = @max(want, have.len);
        return w.buffer[0..w.len];
    }
};

test read {
    var out: [2]u8 = undefined;
    const s: Source = .memory("abc");
    try s.read(1, &out);
    try std.testing.expectEqualStrings("bc", &out);
    try s.read(3, out[0..0]);
    for ([_]u64{ 2, 3, 4, std.math.maxInt(u64) }) |offset| try std.testing.expectError(error.ReadFailed, s.read(offset, &out));
}
