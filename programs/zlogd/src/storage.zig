//! What the log needs from a file system. Files are named by segment number only, so no path
//! ever reaches the core. The std layer is src/std_storage.zig; tests use a simulated disk.
const std = @import("std");

pub const Error = error{
    /// The disk, a quota or a file size limit is full.
    NoSpace,
    NotFound,
    /// More segment files than the caller's buffer holds.
    TooManySegments,
    Failed,
};

pub const Storage = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Fill `out` with every segment number present, in any order.
        list: *const fn (*anyopaque, out: []u64) Error![]u64,
        size: *const fn (*anyopaque, segment: u64) Error!u64,
        /// Read until `buf` is full or the file ends; returns the count.
        read: *const fn (*anyopaque, segment: u64, offset: u64, buf: []u8) Error!usize,
        /// Create an empty file; it must not exist.
        create: *const fn (*anyopaque, segment: u64) Error!void,
        write: *const fn (*anyopaque, segment: u64, offset: u64, bytes: []const u8) Error!void,
        truncate: *const fn (*anyopaque, segment: u64, len: u64) Error!void,
        /// Make a file's bytes and length durable.
        sync: *const fn (*anyopaque, segment: u64) Error!void,
        /// Make created and removed names durable.
        syncNames: *const fn (*anyopaque) Error!void,
        remove: *const fn (*anyopaque, segment: u64) Error!void,
    };

    pub fn list(s: Storage, out: []u64) Error![]u64 {
        const found = try s.vtable.list(s.ctx, out);
        std.mem.sort(u64, found, {}, std.sort.asc(u64));
        return found;
    }
    pub fn size(s: Storage, segment: u64) Error!u64 {
        return s.vtable.size(s.ctx, segment);
    }
    pub fn read(s: Storage, segment: u64, offset: u64, buf: []u8) Error!usize {
        return s.vtable.read(s.ctx, segment, offset, buf);
    }
    pub fn create(s: Storage, segment: u64) Error!void {
        return s.vtable.create(s.ctx, segment);
    }
    pub fn write(s: Storage, segment: u64, offset: u64, bytes: []const u8) Error!void {
        return s.vtable.write(s.ctx, segment, offset, bytes);
    }
    pub fn truncate(s: Storage, segment: u64, len: u64) Error!void {
        return s.vtable.truncate(s.ctx, segment, len);
    }
    pub fn sync(s: Storage, segment: u64) Error!void {
        return s.vtable.sync(s.ctx, segment);
    }
    pub fn syncNames(s: Storage) Error!void {
        return s.vtable.syncNames(s.ctx);
    }
    pub fn remove(s: Storage, segment: u64) Error!void {
        return s.vtable.remove(s.ctx, segment);
    }
};
