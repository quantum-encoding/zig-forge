//! What is typed for the guest, until it has room for it. Ctrl-A x asks to end the machine,
//! Ctrl-A Ctrl-A is one Ctrl-A, and Ctrl-A with anything else is nothing.

const std = @import("std");

pub const Input = struct {
    pending: [size]u8 = undefined,
    len: usize = 0,
    escape: bool = false,

    pub const size = 256;

    /// Take at most `size` bytes; only when nothing is waiting. True: end the machine.
    pub fn typed(i: *Input, bytes: []const u8) bool {
        for (bytes) |b| {
            if (i.escape) {
                i.escape = false;
                if (b == 'x' or b == 'X') return true;
                if (b != 1) continue;
            } else if (b == 1) {
                i.escape = true;
                continue;
            }
            i.pending[i.len] = b;
            i.len += 1;
        }
        return false;
    }

    pub fn waiting(i: *const Input) []const u8 {
        return i.pending[0..i.len];
    }

    /// The guest took the first `n` bytes.
    pub fn taken(i: *Input, n: usize) void {
        std.mem.copyForwards(u8, &i.pending, i.pending[n..i.len]);
        i.len -= n;
    }
};

test "input: escapes, also divided over two reads" {
    const testing = std.testing;
    var i: Input = .{};
    try testing.expect(!i.typed("ab\x01"));
    try testing.expect(!i.typed("\x01c\x01q"));
    try testing.expectEqualStrings("ab\x01c", i.waiting());
    i.taken(3);
    try testing.expectEqualStrings("c", i.waiting());
    i.taken(1);
    try testing.expect(!i.typed(&@as([Input.size]u8, @splat('z'))));
    try testing.expectEqual(@as(usize, Input.size), i.len);
    i.taken(Input.size);
    try testing.expect(i.typed("\x01x"));
}
