//! Compiled for a target without an operating system, to keep mnt.zig free of one.

const std = @import("std");
const mnt = @import("mnt.zig");

/// Number of good lines in an fstab, or -1 if memory runs out.
export fn mnt_fstab(p: [*]const u8, n: usize, room: [*]u8, size: usize) isize {
    var fixed: std.heap.FixedBufferAllocator = .init(room[0..size]);
    var f: mnt.Fstab = .init(p[0..n]);
    var good: isize = 0;
    while (true) {
        const l = f.next(fixed.allocator()) catch |e| if (e == error.OutOfMemory) return -1 else continue;
        _ = mnt.Options.parse(fixed.allocator(), (l orelse return good).options) catch return -1;
        good += 1;
    }
}

export fn mnt_probe(p: [*]const u8, n: usize) bool {
    return mnt.probe(p[0..n]) != null;
}
