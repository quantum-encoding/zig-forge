//! Compiled for a target without an operating system, to keep accounts.zig free of one.

const std = @import("std");
const accounts = @import("accounts.zig");

/// A free number for a new user in a passwd file, or 0xffffffff.
export fn accounts_free(p: [*]const u8, n: usize, room: [*]u8, size: usize) u32 {
    var fixed: std.heap.FixedBufferAllocator = .init(room[0..size]);
    const t = accounts.Table.parse(fixed.allocator(), p[0..n], accounts.passwd.count) catch return 0xffffffff;
    return t.freeId(accounts.passwd.uid, 1000, 60000, false) orelse 0xffffffff;
}

export fn accounts_journal(p: [*]const u8, n: usize, room: [*]u8, size: usize) bool {
    var fixed: std.heap.FixedBufferAllocator = .init(room[0..size]);
    return (accounts.Journal.read(fixed.allocator(), p[0..n], &.{"passwd"}) catch null) != null;
}
