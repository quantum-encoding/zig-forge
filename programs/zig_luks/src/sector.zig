//! The sector layer: a block device interface, and a block device that decrypts and encrypts on
//! the way through to another one.
const std = @import("std");
const SectorCipher = @import("xts.zig").SectorCipher;
const Storage = @import("storage.zig").Storage;

/// A device addressed in fixed-size sectors.
pub const BlockDevice = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    /// 512 to 4096, a power of two.
    sector_size: u32,
    sector_count: u64,

    pub const Error = error{
        InputOutput,
        /// The request reaches past the last sector.
        OutOfRange,
        /// The buffer is not a whole number of sectors.
        Misaligned,
    };

    pub const VTable = struct {
        read: *const fn (*anyopaque, first: u64, buf: []u8) Error!void,
        write: *const fn (*anyopaque, first: u64, bytes: []const u8) Error!void,
        /// Return once every earlier write is durable.
        flush: *const fn (*anyopaque) Error!void,
    };

    pub fn read(d: BlockDevice, first: u64, buf: []u8) Error!void {
        try d.check(first, buf.len);
        if (buf.len != 0) return d.vtable.read(d.ptr, first, buf);
    }
    pub fn write(d: BlockDevice, first: u64, bytes: []const u8) Error!void {
        try d.check(first, bytes.len);
        if (bytes.len != 0) return d.vtable.write(d.ptr, first, bytes);
    }
    pub fn flush(d: BlockDevice) Error!void {
        return d.vtable.flush(d.ptr);
    }

    fn check(d: BlockDevice, first: u64, len: usize) Error!void {
        if (len % d.sector_size != 0) return error.Misaligned;
        const n = len / d.sector_size;
        if (first > d.sector_count or n > d.sector_count - first) return error.OutOfRange;
    }
};

/// A `Storage` seen as sectors. A tail shorter than one sector is not addressable.
pub const StorageDevice = struct {
    storage: Storage,

    pub fn device(s: *StorageDevice, sector_size: u32) Storage.Error!BlockDevice {
        std.debug.assert(sector_size >= 512 and sector_size <= 4096 and std.math.isPowerOfTwo(sector_size));
        const count = try s.storage.size() / sector_size;
        // The vtable needs the sector size to turn numbers into offsets.
        return .{
            .ptr = s,
            .vtable = switch (sector_size) {
                inline 512, 1024, 2048, 4096 => |n| &Table(n).vtable,
                else => unreachable,
            },
            .sector_size = sector_size,
            .sector_count = count,
        };
    }

    fn Table(comptime n: u64) type {
        return struct {
            const vtable: BlockDevice.VTable = .{ .read = read, .write = write, .flush = flush };
            fn read(p: *anyopaque, first: u64, buf: []u8) BlockDevice.Error!void {
                const s: *StorageDevice = @ptrCast(@alignCast(p));
                s.storage.read(first * n, buf) catch return error.InputOutput;
            }
            fn write(p: *anyopaque, first: u64, bytes: []const u8) BlockDevice.Error!void {
                const s: *StorageDevice = @ptrCast(@alignCast(p));
                s.storage.write(first * n, bytes) catch return error.InputOutput;
            }
            fn flush(p: *anyopaque) BlockDevice.Error!void {
                const s: *StorageDevice = @ptrCast(@alignCast(p));
                s.storage.sync() catch return error.InputOutput;
            }
        };
    }
};

/// A `BlockDevice` seen as bytes, the way a kernel reads and updates the header of a volume on
/// a real block layer. Pieces smaller than a sector are read, changed and written back.
/// Not for concurrent use.
pub const DeviceStorage = struct {
    lower: BlockDevice,
    sector: [4096]u8 = undefined,

    pub fn storage(d: *DeviceStorage) Storage {
        std.debug.assert(d.lower.sector_size <= d.sector.len);
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size } };
    }

    fn checkRange(d: *const DeviceStorage, offset: u64, len: usize) Storage.Error!void {
        const total = std.math.mul(u64, d.lower.sector_count, d.lower.sector_size) catch std.math.maxInt(u64);
        if (offset > total or len > total - offset) return error.EndOfStorage;
    }

    /// The next piece at `offset`: whole sectors when aligned, else part of a single one.
    fn piece(ss: u32, offset: u64, len: usize) struct { skip: usize, len: usize, whole: bool } {
        const skip: usize = @intCast(offset % ss);
        if (skip == 0 and len >= ss) return .{ .skip = 0, .len = len - len % ss, .whole = true };
        return .{ .skip = skip, .len = @min(len, ss - skip), .whole = false };
    }

    fn read(p: *anyopaque, offset: u64, buf: []u8) Storage.Error!void {
        const d: *DeviceStorage = @ptrCast(@alignCast(p));
        try d.checkRange(offset, buf.len);
        const ss = d.lower.sector_size;
        var done: usize = 0;
        while (done < buf.len) {
            const at = offset + done;
            const n = piece(ss, at, buf.len - done);
            if (n.whole) {
                d.lower.read(at / ss, buf[done..][0..n.len]) catch return error.InputOutput;
            } else {
                d.lower.read(at / ss, d.sector[0..ss]) catch return error.InputOutput;
                @memcpy(buf[done..][0..n.len], d.sector[n.skip..][0..n.len]);
            }
            done += n.len;
        }
    }

    fn write(p: *anyopaque, offset: u64, bytes: []const u8) Storage.Error!void {
        const d: *DeviceStorage = @ptrCast(@alignCast(p));
        try d.checkRange(offset, bytes.len);
        const ss = d.lower.sector_size;
        var done: usize = 0;
        while (done < bytes.len) {
            const at = offset + done;
            const n = piece(ss, at, bytes.len - done);
            if (n.whole) {
                d.lower.write(at / ss, bytes[done..][0..n.len]) catch return error.InputOutput;
            } else {
                d.lower.read(at / ss, d.sector[0..ss]) catch return error.InputOutput;
                @memcpy(d.sector[n.skip..][0..n.len], bytes[done..][0..n.len]);
                d.lower.write(at / ss, d.sector[0..ss]) catch return error.InputOutput;
            }
            done += n.len;
        }
    }

    fn sync(p: *anyopaque) Storage.Error!void {
        const d: *DeviceStorage = @ptrCast(@alignCast(p));
        d.lower.flush() catch return error.InputOutput;
    }
    fn size(p: *anyopaque) Storage.Error!u64 {
        const d: *DeviceStorage = @ptrCast(@alignCast(p));
        return std.math.mul(u64, d.lower.sector_count, d.lower.sector_size) catch error.InputOutput;
    }
};

/// Where the encrypted data lies on the lower device, and how its sectors are numbered.
pub const Layout = struct {
    /// Bytes.
    offset: u64,
    /// Bytes; null means to the end of the device.
    size: ?u64,
    iv_tweak: u64,
    sector_size: u32,
};

/// The decrypted view of a LUKS2 data segment.
///
/// Reads decrypt in the caller's buffer. Writes encrypt through `scratch`, so the caller's
/// plaintext is never modified; that buffer is the only mutable state, so writes need one
/// `CryptDevice` per thread or a lock, while reads may run concurrently.
pub const CryptDevice = struct {
    lower: BlockDevice,
    cipher: SectorCipher,
    scratch: []u8,
    /// First data sector, in lower sectors.
    start: u64,
    /// Lower sectors per crypt sector.
    ratio: u32,
    iv_tweak: u64,
    sector_size: u32,
    sector_count: u64,

    pub const InitError = error{ UnsupportedKeySize, UnsupportedSectorSize, DataOutOfRange, ScratchTooSmall };

    /// `scratch` bounds how much one lower write carries: at least one sector, better 64 KiB.
    pub fn init(lower: BlockDevice, layout: Layout, key: []const u8, scratch: []u8) InitError!CryptDevice {
        const ss = layout.sector_size;
        if (ss < 512 or ss > 4096 or !std.math.isPowerOfTwo(ss)) return error.UnsupportedSectorSize;
        // A lower device with larger sectors could tear neighbours on every write.
        if (ss % lower.sector_size != 0 or layout.offset % lower.sector_size != 0) return error.UnsupportedSectorSize;
        if (scratch.len < ss) return error.ScratchTooSmall;
        const start = layout.offset / lower.sector_size;
        if (start > lower.sector_count) return error.DataOutOfRange;
        const available = (lower.sector_count - start) / (ss / lower.sector_size);
        const count = if (layout.size) |n| n / ss else available;
        if (count == 0 or count > available) return error.DataOutOfRange;
        return .{
            .lower = lower,
            .cipher = try .init(key),
            .scratch = scratch[0 .. scratch.len - scratch.len % ss],
            .start = start,
            .ratio = ss / lower.sector_size,
            .iv_tweak = layout.iv_tweak,
            .sector_size = ss,
            .sector_count = count,
        };
    }

    /// Wipe the key schedule and whatever the last write left in the scratch buffer.
    pub fn deinit(c: *CryptDevice) void {
        c.cipher.wipe();
        std.crypto.secureZero(u8, c.scratch);
    }

    pub fn device(c: *CryptDevice) BlockDevice {
        return .{
            .ptr = c,
            .vtable = &.{ .read = read, .write = write, .flush = flush },
            .sector_size = c.sector_size,
            .sector_count = c.sector_count,
        };
    }

    fn iv(c: *const CryptDevice, sector: u64) u64 {
        return c.iv_tweak +% sector *% (c.sector_size / 512);
    }

    // `BlockDevice` has already checked range and alignment, and `init` that
    // start + sector_count * ratio stays on the lower device, so nothing here can overflow.

    fn read(p: *anyopaque, first: u64, buf: []u8) BlockDevice.Error!void {
        const c: *CryptDevice = @ptrCast(@alignCast(p));
        try c.lower.read(c.start + first * c.ratio, buf);
        c.cipher.sectors(false, c.sector_size, c.iv(first), buf, buf) catch return error.Misaligned;
    }

    fn write(p: *anyopaque, first: u64, bytes: []const u8) BlockDevice.Error!void {
        const c: *CryptDevice = @ptrCast(@alignCast(p));
        var sector = first;
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, c.scratch.len);
            c.cipher.sectors(true, c.sector_size, c.iv(sector), c.scratch[0..n], rest[0..n]) catch return error.Misaligned;
            try c.lower.write(c.start + sector * c.ratio, c.scratch[0..n]);
            sector += n / c.sector_size;
            rest = rest[n..];
        }
    }

    fn flush(p: *anyopaque) BlockDevice.Error!void {
        const c: *CryptDevice = @ptrCast(@alignCast(p));
        return c.lower.flush();
    }
};
