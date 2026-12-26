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

pub export fn zfsimg_squashfs(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return look(fsimg.squashfs, ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

pub export fn zfsimg_iso(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return look(fsimg.iso, ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

pub export fn zfsimg_make_squashfs(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return make(ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

pub export fn zfsimg_make_iso(ptr: [*]u8, len: usize, heap: [*]u8, heap_len: usize) u32 {
    return makeIso(ptr[0..len], heap[0..heap_len]) catch |e| @intFromError(e);
}

fn makeIso(image: []u8, heap: []u8) !u32 {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    var mem: fsimg.device.Mem = .{ .bytes = image };
    var b: fsimg.iso.Builder = try .init(fba.allocator(), mem.device(), .{ .mode = 0o755 }, .{});
    const d = try b.addDir(.root, "dir", .{ .mode = 0o755 });
    var src: std.Io.Reader = .fixed("text");
    const n = try b.addFile(d, "file", .{ .mode = 0o644 }, &src);
    try b.addLink(.root, "link", n);
    _ = try b.addSymlink(.root, "symlink", .{ .mode = 0o777 }, "dir/file");
    try b.addBoot(n, .{});
    return @truncate(try b.finish());
}

fn make(image: []u8, heap: []u8) !u32 {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    var mem: fsimg.device.Mem = .{ .bytes = image };
    var b: fsimg.squashfs.Builder = try .init(fba.allocator(), mem.device(), .{ .mode = 0o755 }, .{ .compression = if (image.len % 2 == 1) .gzip else .zstd });
    const d = try b.addDir(.root, "dir", .{ .mode = 0o755 });
    var src: std.Io.Reader = .fixed("text");
    const n = try b.addFile(d, "file", .{ .mode = 0o644 }, &src);
    try b.addLink(.root, "link", n);
    return @truncate(try b.finish());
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

fn look(comptime Fs: type, image: []u8, heap: []u8) !u32 {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    var mem: fsimg.device.Mem = .{ .bytes = image };
    var v: Fs.Volume = try .open(fba.allocator(), mem.device(), .{});
    var hash: std.Io.Writer.Discarding = .init(&.{});
    try fsimg.Listing(Fs).all(&v, "", .{ .long = true, .sums = true }, &hash.writer);
    const r = try Fs.check(&v);
    return @truncate(r.damage);
}
