//! A file, or anything else of a known size, that is read at any place.

const Source = @This();

ctx: *anyopaque,
size: u64,
/// Fill all of `out` with what stands at `at`. Nothing outside of `size` is asked for.
readFn: *const fn (ctx: *anyopaque, at: u64, out: []u8) Error!void,

pub const Error = error{ReadFailed};

pub fn read(s: Source, at: u64, out: []u8) Error!void {
    if (at > s.size or out.len > s.size - at) return error.ReadFailed;
    return s.readFn(s.ctx, at, out);
}

/// `b` has to stay where it is, and what it points to as well.
pub fn of(b: *const []const u8) Source {
    const S = struct {
        fn read(ctx: *anyopaque, at: u64, out: []u8) Error!void {
            const s: *const []const u8 = @ptrCast(@alignCast(ctx));
            if (at > s.len or out.len > s.len - at) return error.ReadFailed;
            @memcpy(out, s.*[@intCast(at)..][0..out.len]);
        }
    };
    return .{ .ctx = @ptrCast(@constCast(b)), .size = b.len, .readFn = S.read };
}

test "nothing outside" {
    const testing = @import("std").testing;
    const b: []const u8 = "abc";
    const s: Source = .of(&b);
    // Through `read`, and as if the size had been given wrong.
    const longer: Source = .{ .ctx = s.ctx, .size = 100, .readFn = s.readFn };
    const never: Source = .{ .ctx = s.ctx, .size = 3, .readFn = struct {
        fn f(_: *anyopaque, _: u64, _: []u8) Error!void {
            unreachable;
        }
    }.f };
    var out: [2]u8 = undefined;
    for ([_]Source{ s, longer, never }) |x| for ([_]u64{ 2, 4, 0xffff_ffff_ffff_ffff }) |at|
        try testing.expectError(error.ReadFailed, x.read(at, &out));
    try s.read(1, &out);
    try testing.expectEqualStrings("bc", &out);
}
