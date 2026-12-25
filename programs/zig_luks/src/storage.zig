//! What the core needs from the outside world: byte storage and randomness. The caller
//! implements both, so nothing here knows about files, devices or an operating system.
const std = @import("std");

/// Byte-addressed storage holding a LUKS2 header (and, for an attached header, the data).
///
/// Every offset and length the core passes is a multiple of 512. `write` may leave the bytes in
/// a cache; `sync` returns only once every earlier write is durable. The crash safety of every
/// header update rests on that promise.
pub const Storage = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{ InputOutput, EndOfStorage };

    pub const VTable = struct {
        read: *const fn (*anyopaque, offset: u64, buf: []u8) Error!void,
        write: *const fn (*anyopaque, offset: u64, bytes: []const u8) Error!void,
        sync: *const fn (*anyopaque) Error!void,
        size: *const fn (*anyopaque) Error!u64,
    };

    /// Fill all of `buf` or fail; a short read is `error.EndOfStorage`.
    pub fn read(s: Storage, offset: u64, buf: []u8) Error!void {
        return s.vtable.read(s.ptr, offset, buf);
    }
    pub fn write(s: Storage, offset: u64, bytes: []const u8) Error!void {
        return s.vtable.write(s.ptr, offset, bytes);
    }
    pub fn sync(s: Storage) Error!void {
        return s.vtable.sync(s.ptr);
    }
    pub fn size(s: Storage) Error!u64 {
        return s.vtable.size(s.ptr);
    }
};

/// Cryptographically secure randomness. Failing is allowed; returning weak bytes is not.
pub const Entropy = struct {
    ptr: *anyopaque,
    fillFn: *const fn (*anyopaque, []u8) Error!void,

    pub const Error = error{EntropyUnavailable};

    pub fn fill(e: Entropy, buf: []u8) Error!void {
        return e.fillFn(e.ptr, buf);
    }
};

/// Fixed-size storage in memory, for tests and for headers held in RAM.
pub const MemoryStorage = struct {
    bytes: []u8,

    pub fn storage(m: *MemoryStorage) Storage {
        return .{ .ptr = m, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size } };
    }

    fn range(m: *MemoryStorage, offset: u64, len: usize) Storage.Error![]u8 {
        if (offset > m.bytes.len or len > m.bytes.len - offset) return error.EndOfStorage;
        return m.bytes[@intCast(offset)..][0..len];
    }
    fn read(p: *anyopaque, offset: u64, buf: []u8) Storage.Error!void {
        const m: *MemoryStorage = @ptrCast(@alignCast(p));
        @memcpy(buf, try m.range(offset, buf.len));
    }
    fn write(p: *anyopaque, offset: u64, bytes: []const u8) Storage.Error!void {
        const m: *MemoryStorage = @ptrCast(@alignCast(p));
        @memcpy(try m.range(offset, bytes.len), bytes);
    }
    fn sync(_: *anyopaque) Storage.Error!void {}
    fn size(p: *anyopaque) Storage.Error!u64 {
        const m: *MemoryStorage = @ptrCast(@alignCast(p));
        return m.bytes.len;
    }
};
