//! Storage behind an interface, so that the core runs without an operating system.
//!
//! Every write this library makes starts and ends on a sector boundary of the filesystem at
//! hand. It relies on this much and no more: a sector is written whole or not at all, and what
//! was written before a `flush` that succeeded is there for good. Between two flushes any
//! subset of the sectors may arrive, in any order.

const std = @import("std");

pub const Error = error{ InputOutput, OutOfBounds, ReadOnly };

pub const Device = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    /// Bytes. Fixed while the device is in use.
    size: u64,

    pub const VTable = struct {
        read: *const fn (ptr: *anyopaque, off: u64, buf: []u8) Error!void,
        write: *const fn (ptr: *anyopaque, off: u64, buf: []const u8) Error!void,
        flush: *const fn (ptr: *anyopaque) Error!void,
    };

    pub fn read(d: Device, off: u64, buf: []u8) Error!void {
        if (off > d.size or buf.len > d.size - off) return error.OutOfBounds;
        return d.vtable.read(d.ptr, off, buf);
    }

    pub fn write(d: Device, off: u64, buf: []const u8) Error!void {
        if (off > d.size or buf.len > d.size - off) return error.OutOfBounds;
        return d.vtable.write(d.ptr, off, buf);
    }

    pub fn flush(d: Device) Error!void {
        return d.vtable.flush(d.ptr);
    }

    /// Fill a range with zeros.
    pub fn zero(d: Device, off: u64, len: u64) Error!void {
        const none: [4096]u8 = @splat(0);
        var at: u64 = 0;
        while (at < len) {
            const n: usize = @intCast(@min(none.len, len - at));
            try d.write(off + at, none[0..n]);
            at += n;
        }
    }
};

/// A device over a byte slice.
pub const Mem = struct {
    bytes: []u8,
    read_only: bool = false,

    pub fn device(m: *Mem) Device {
        return .{ .ptr = m, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = m.bytes.len };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const m: *Mem = @ptrCast(@alignCast(ptr));
        @memcpy(buf, m.bytes[@intCast(off)..][0..buf.len]);
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const m: *Mem = @ptrCast(@alignCast(ptr));
        if (m.read_only) return error.ReadOnly;
        @memcpy(m.bytes[@intCast(off)..][0..buf.len], buf);
    }

    fn flush(_: *anyopaque) Error!void {}
};

/// Part of another device: a partition.
pub const Part = struct {
    base: Device,
    start: u64,

    /// `len` null: up to the end.
    pub fn device(p: *Part, len: ?u64) Error!Device {
        if (p.start > p.base.size) return error.OutOfBounds;
        const room = p.base.size - p.start;
        if (len) |n| if (n > room) return error.OutOfBounds;
        return .{ .ptr = p, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = len orelse room };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const p: *Part = @ptrCast(@alignCast(ptr));
        return p.base.read(p.start + off, buf);
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const p: *Part = @ptrCast(@alignCast(ptr));
        return p.base.write(p.start + off, buf);
    }

    fn flush(ptr: *anyopaque) Error!void {
        const p: *Part = @ptrCast(@alignCast(ptr));
        return p.base.flush();
    }
};
