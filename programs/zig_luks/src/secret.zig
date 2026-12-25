//! Key material in memory: fixed-size keys that are wiped, and an allocator that wipes on free.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_key_size = 64;

/// A key of at most 64 bytes, stored inline so that it lives exactly where the caller put it
/// (ideally memory locked against swap). Pass it by pointer; a copy is a second secret.
pub const SecretKey = struct {
    bytes: [max_key_size]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(k: *const SecretKey) []const u8 {
        return k.bytes[0..k.len];
    }
    pub fn wipe(k: *SecretKey) void {
        std.crypto.secureZero(u8, &k.bytes);
        k.len = 0;
    }
};

/// Overwrites every allocation with zeros before giving it back. Growing in place is refused so
/// that no caller can leave a stale copy behind in a block it moved out of.
pub const WipingAllocator = struct {
    child: Allocator,

    pub fn allocator(w: *WipingAllocator) Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *WipingAllocator = @ptrCast(@alignCast(p));
        return w.child.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(p: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *WipingAllocator = @ptrCast(@alignCast(p));
        std.crypto.secureZero(u8, memory);
        w.child.rawFree(memory, alignment, ra);
    }
};

/// Compare two secrets of any length in time that depends only on their lengths.
pub fn eqlSecret(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    var same = true;
    while (i < a.len) : (i += 64) {
        const n = @min(64, a.len - i);
        same = eqlConstantTime(a[i..][0..n], b[i..][0..n]) and same;
    }
    return same;
}

/// Compare two byte strings of at most 64 bytes in time that depends only on their lengths.
pub fn eqlConstantTime(a: []const u8, b: []const u8) bool {
    if (a.len != b.len or a.len > 64) return false;
    var x: [64]u8 = @splat(0);
    var y: [64]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &x);
    defer std.crypto.secureZero(u8, &y);
    @memcpy(x[0..a.len], a);
    @memcpy(y[0..b.len], b);
    return std.crypto.timing_safe.eql([64]u8, x, y);
}

test "wiping allocator: memory is zero when it goes back" {
    var backing: [256]u8 = @splat(0xaa);
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    var w: WipingAllocator = .{ .child = fba.allocator() };
    const m = try w.allocator().alloc(u8, 64);
    @memset(m, 0x5a);
    const at = @intFromPtr(m.ptr) - @intFromPtr(&backing);
    w.allocator().free(m);
    // The fixed buffer leaves freed memory as it got it, so this sees what a reuser would.
    try std.testing.expect(std.mem.allEqual(u8, backing[at..][0..64], 0));
}

test "constant-time compare" {
    try std.testing.expect(eqlConstantTime("abc", "abc"));
    try std.testing.expect(!eqlConstantTime("abc", "abd"));
    try std.testing.expect(!eqlConstantTime("abc", "ab"));
    try std.testing.expect(!eqlConstantTime("abc\x00", "abc"));
    const long: [130]u8 = @splat('x');
    var other = long;
    try std.testing.expect(eqlSecret(&long, &other));
    for ([_]usize{ 0, 63, 64, 129 }) |i| {
        other[i] ^= 1;
        try std.testing.expect(!eqlSecret(&long, &other));
        other[i] ^= 1;
    }
}

test "a wiped key holds nothing" {
    var k: SecretKey = .{ .bytes = @splat(7), .len = 32 };
    k.wipe();
    try std.testing.expectEqual(@as(usize, 0), k.len);
    try std.testing.expect(std.mem.allEqual(u8, &k.bytes, 0));
}
