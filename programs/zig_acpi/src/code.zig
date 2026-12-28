//! Reading bytecode (ACPI 6.5, chapter 20): numbers, lengths and names, each checked
//! against the end of what it lies in.
const std = @import("std");

pub const Error = error{ Truncated, BadLength, BadName };

/// A name as it stands in the code; `segments` is four bytes for each part.
pub const Name = struct {
    from_root: bool = false,
    up: u8 = 0,
    segments: []const u8 = &.{},

    pub fn count(n: Name) usize {
        return n.segments.len / 4;
    }
    pub fn segment(n: Name, i: usize) [4]u8 {
        return n.segments[i * 4 ..][0..4].*;
    }
    /// One part and nothing before it: it is looked for in the scopes above, too.
    pub fn isSimple(n: Name) bool {
        return !n.from_root and n.up == 0 and n.count() == 1;
    }
};

pub fn startsName(b: u8) bool {
    return switch (b) {
        'A'...'Z', '_', '\\', '^', 0x2E, 0x2F => true,
        else => false,
    };
}

pub const Reader = struct {
    code: []const u8,
    at: usize = 0,
    end: usize,

    pub fn init(code: []const u8) Reader {
        return .{ .code = code, .end = code.len };
    }
    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.end - r.at) return error.Truncated;
        defer r.at += n;
        return r.code[r.at..][0..n];
    }
    pub fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    pub fn peek(r: *const Reader) Error!u8 {
        return if (r.at < r.end) r.code[r.at] else error.Truncated;
    }
    /// The number of a PkgLength.
    pub fn length(r: *Reader) Error!usize {
        const first = try r.int(u8);
        const more = first >> 6;
        if (more == 0) return first & 0x3F;
        if (first & 0x30 != 0) return error.BadLength;
        var n: usize = first & 0x0F;
        for (0..more) |i| n |= @as(usize, try r.int(u8)) << @intCast(4 + 8 * i);
        return n;
    }
    /// Where the thing ends whose length, itself included, stands here.
    pub fn package(r: *Reader) Error!usize {
        const start = r.at;
        const n = try r.length();
        if (n > r.end - start) return error.Truncated;
        if (start + n < r.at) return error.BadLength;
        return start + n;
    }
    pub fn name(r: *Reader) Error!Name {
        var n: Name = .{};
        if (try r.peek() == '\\') {
            r.at += 1;
            n.from_root = true;
        } else while (try r.peek() == '^') {
            r.at += 1;
            n.up = std.math.add(u8, n.up, 1) catch return error.BadName;
        }
        const parts: usize = switch (try r.peek()) {
            0x00 => {
                r.at += 1;
                return n;
            },
            0x2E => blk: {
                r.at += 1;
                break :blk 2;
            },
            0x2F => blk: {
                r.at += 1;
                break :blk try r.int(u8);
            },
            else => 1,
        };
        if (parts == 0) return error.BadName;
        n.segments = try r.take(parts * 4);
        for (n.segments, 0..) |c, i| switch (c) {
            'A'...'Z', '_' => {},
            '0'...'9' => if (i % 4 == 0) return error.BadName,
            else => return error.BadName,
        };
        return n;
    }
    pub fn string(r: *Reader) Error![]const u8 {
        const rest = r.code[r.at..r.end];
        const n = std.mem.indexOfScalar(u8, rest, 0) orelse return error.Truncated;
        r.at += n + 1;
        return rest[0..n];
    }
};
