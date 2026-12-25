//! Compiled for bare targets by `zig build freestanding`: the core must not reach for an
//! operating system.

const std = @import("std");
const zfsck = @import("root.zig");

pub const panic = std.debug.no_panic;

export fn zfsck_check(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    var fba: std.heap.FixedBufferAllocator = .init(heap[0..heap_len]);
    const gpa = fba.allocator();
    var mem: zfsck.device.Mem = .{ .bytes = ptr[0..len], .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    _ = zfsck.fsck.run(gpa, &overlay, .{}, &log) catch return 8;
    return if (log.damage == 0) 0 else 4;
}
