//! The only way the engine touches bytes on a medium (SPEC §2). A real file, the
//! fault-injecting `SimBlockDevice` and any host-supplied store implement it.

const std = @import("std");

pub const Error = error{
    /// The medium failed or is gone (a simulated power loss reports this too).
    Io,
    NoSpace,
};

pub const Storage = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Fill `buf` from `offset`; bytes past the end read as zero.
        read: *const fn (ctx: *anyopaque, buf: []u8, offset: u64) Error!void,
        /// Write all of `buf` at `offset`, extending the file if needed.
        write: *const fn (ctx: *anyopaque, buf: []const u8, offset: u64) Error!void,
        /// Make every completed write durable.
        sync: *const fn (ctx: *anyopaque) Error!void,
        size: *const fn (ctx: *anyopaque) Error!u64,
        truncate: *const fn (ctx: *anyopaque, len: u64) Error!void,
    };

    pub inline fn read(s: Storage, buf: []u8, offset: u64) Error!void {
        return s.vtable.read(s.ctx, buf, offset);
    }
    pub inline fn write(s: Storage, buf: []const u8, offset: u64) Error!void {
        return s.vtable.write(s.ctx, buf, offset);
    }
    pub inline fn sync(s: Storage) Error!void {
        return s.vtable.sync(s.ctx);
    }
    pub inline fn size(s: Storage) Error!u64 {
        return s.vtable.size(s.ctx);
    }
    pub inline fn truncate(s: Storage, len: u64) Error!void {
        return s.vtable.truncate(s.ctx, len);
    }
};

/// A plain in-memory store with no faults: for tests that are not about durability.
pub const MemStorage = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    syncs: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) MemStorage {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemStorage) void {
        self.bytes.deinit(self.allocator);
    }

    pub fn storage(self: *MemStorage) Storage {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Storage.VTable = .{ .read = read, .write = write, .sync = sync, .size = size, .truncate = truncate };

    fn cast(ctx: *anyopaque) *MemStorage {
        return @ptrCast(@alignCast(ctx));
    }

    fn read(ctx: *anyopaque, buf: []u8, offset: u64) Error!void {
        const self = cast(ctx);
        copyOut(self.bytes.items, buf, offset);
    }

    fn write(ctx: *anyopaque, buf: []const u8, offset: u64) Error!void {
        const self = cast(ctx);
        const end = offset + buf.len;
        if (end > self.bytes.items.len) {
            const old = self.bytes.items.len;
            self.bytes.resize(self.allocator, @intCast(end)) catch return error.NoSpace;
            @memset(self.bytes.items[old..], 0);
        }
        @memcpy(self.bytes.items[@intCast(offset)..@intCast(end)], buf);
    }

    fn sync(ctx: *anyopaque) Error!void {
        cast(ctx).syncs += 1;
    }

    fn size(ctx: *anyopaque) Error!u64 {
        return cast(ctx).bytes.items.len;
    }

    fn truncate(ctx: *anyopaque, len: u64) Error!void {
        const self = cast(ctx);
        const old = self.bytes.items.len;
        self.bytes.resize(self.allocator, @intCast(len)) catch return error.NoSpace;
        if (len > old) @memset(self.bytes.items[old..], 0);
    }
};

/// Copy `buf.len` bytes of `image` starting at `offset` into `buf`, zero past the end.
pub fn copyOut(image: []const u8, buf: []u8, offset: u64) void {
    if (offset >= image.len) {
        @memset(buf, 0);
        return;
    }
    const start: usize = @intCast(offset);
    const n = @min(buf.len, image.len - start);
    @memcpy(buf[0..n], image[start..][0..n]);
    @memset(buf[n..], 0);
}
