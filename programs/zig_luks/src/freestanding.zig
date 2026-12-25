//! Compiled for targets without an operating system, so that any OS or libc use in the core
//! fails the build. The exported functions only make the compiler analyse the whole path.
const luks = @import("root.zig");
const std = @import("std");

pub const panic = std.debug.no_panic;

export fn luksReadSector(
    heap: [*]u8,
    heap_len: usize,
    storage: *const luks.Storage,
    passphrase: [*]const u8,
    passphrase_len: usize,
    first: u64,
    out: [*]u8,
    out_len: usize,
) bool {
    var fba: std.heap.FixedBufferAllocator = .init(heap[0..heap_len]);
    var v = luks.Volume.open(.{ .gpa = fba.allocator() }, storage.*) catch return false;
    defer v.deinit();
    var key: luks.SecretKey = .{};
    defer key.wipe();
    _ = v.unlock(passphrase[0..passphrase_len], null, &key) catch return false;
    var lower: luks.StorageDevice = .{ .storage = storage.* };
    var scratch: [4096]u8 = undefined;
    var crypt = luks.CryptDevice.init(
        lower.device(512) catch return false,
        v.layout() catch return false,
        key.slice(),
        &scratch,
    ) catch return false;
    defer crypt.deinit();
    crypt.device().read(first, out[0..out_len]) catch return false;
    crypt.device().write(first, out[0..out_len]) catch return false;
    crypt.device().flush() catch return false;
    return true;
}
