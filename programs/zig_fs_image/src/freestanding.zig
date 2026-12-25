//! Compiled for bare targets by `zig build freestanding`: the core must not reach for an
//! operating system.

const std = @import("std");
const fsimg = @import("root.zig");

pub const panic = std.debug.no_panic;

pub export fn zfsimg_fat(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return change(fsimg.fat, ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

pub export fn zfsimg_exfat(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return change(fsimg.exfat, ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

fn change(comptime Fs: type, image: []u8, heap: []u8) !u32 {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    var mem: fsimg.device.Mem = .{ .bytes = image };
    var part: fsimg.device.Part = .{ .base = mem.device(), .start = 0 };
    _ = try Fs.mkfs.make(try part.device(null), .{ .id = 1 });
    var v: Fs.Volume = try .open(fba.allocator(), try part.device(null), .{ .write = true });
    var src: std.Io.Reader = .fixed("text");
    const d = try (try v.makeDir(v.root(), "dir")).asDir();
    var n = try v.writeFile(d, "file", &src);
    try v.write(&n, 100, "more");
    try v.resize(&n, 50);
    try v.setMeta(&n, Fs.Attr.hidden, 0);
    n = try v.rename(&n, v.root(), "other", .{});
    var buf: [16]u8 = undefined;
    _ = try v.read(&n, 0, &buf);
    try v.remove(&n);
    _ = try v.lookup("dir");
    var w: fsimg.Walker(Fs) = try .init(&v, v.root());
    while (try w.next()) |_| {}
    var r = try Fs.repair(&v);
    const found: u32 = @truncate(r.damage);
    r.deinit();
    try v.close();
    return found;
}
