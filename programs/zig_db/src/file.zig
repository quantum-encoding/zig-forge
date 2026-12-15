//! `Storage` over a real file. Linux (including Zigix) uses raw syscalls and no libc:
//! `openat`, `pread64`, `pwrite64`, `fsync`, `ftruncate`, `lseek`, `close`, `unlinkat`.
//! Darwin goes through libSystem, where durability needs `fcntl(F_FULLFSYNC)` (SPEC §6).

const std = @import("std");
const builtin = @import("builtin");
const storage_mod = @import("storage.zig");
const Storage = storage_mod.Storage;
const Error = storage_mod.Error;

const raw_linux = builtin.os.tag == .linux and !builtin.link_libc;
const linux = std.os.linux;
const c = std.c;

pub const SyncMode = enum {
    /// Darwin: `F_FULLFSYNC` (the drive flushes its cache). Linux: `fsync`.
    full,
    /// Plain `fsync` everywhere. On Darwin this survives a crash of the OS, not power loss.
    fsync,
};

pub const OpenError = error{ NameTooLong, FileNotFound, AccessDenied, Io, NoSpace };

pub const FileStorage = struct {
    fd: i32,
    sync_mode: SyncMode,
    /// Darwin filesystems without `F_FULLFSYNC` (some network mounts) fall back to `fsync`.
    full_sync_unsupported: bool = false,

    pub fn open(path: []const u8, sync_mode: SyncMode) OpenError!FileStorage {
        var buf: [4096]u8 = undefined;
        const z = try terminate(&buf, path);
        if (raw_linux) {
            const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true };
            const rc = linux.openat(linux.AT.FDCWD, z, flags, 0o644);
            switch (linux.errno(rc)) {
                .SUCCESS => return .{ .fd = @intCast(rc), .sync_mode = sync_mode },
                .NOENT, .NOTDIR => return error.FileNotFound,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .NOSPC => return error.NoSpace,
                else => return error.Io,
            }
        }
        while (true) {
            const rc = c.open(z, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
            if (rc >= 0) return .{ .fd = rc, .sync_mode = sync_mode };
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOENT, .NOTDIR => return error.FileNotFound,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .NOSPC => return error.NoSpace,
                else => return error.Io,
            }
        }
    }

    pub fn close(self: *FileStorage) void {
        if (raw_linux) _ = linux.close(self.fd) else _ = c.close(self.fd);
        self.fd = -1;
    }

    pub fn storage(self: *FileStorage) Storage {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Storage.VTable = .{ .read = read, .write = write, .sync = sync, .size = size, .truncate = truncate };

    fn cast(ctx: *anyopaque) *FileStorage {
        return @ptrCast(@alignCast(ctx));
    }

    fn read(ctx: *anyopaque, buf: []u8, offset: u64) Error!void {
        const self = cast(ctx);
        var done: usize = 0;
        while (done < buf.len) {
            const off: i64 = @intCast(offset + done);
            const rest = buf[done..];
            if (raw_linux) {
                const rc = linux.pread(self.fd, rest.ptr, rest.len, off);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) break;
                        done += rc;
                    },
                    .INTR => {},
                    else => return error.Io,
                }
            } else {
                const rc = c.pread(self.fd, rest.ptr, rest.len, off);
                if (rc > 0) {
                    done += @intCast(rc);
                } else if (rc == 0) {
                    break;
                } else if (c.errno(rc) != .INTR) return error.Io;
            }
        }
        // Past the end of the file reads as zero (SPEC §2).
        @memset(buf[done..], 0);
    }

    fn write(ctx: *anyopaque, buf: []const u8, offset: u64) Error!void {
        const self = cast(ctx);
        var done: usize = 0;
        while (done < buf.len) {
            const off: i64 = @intCast(offset + done);
            const rest = buf[done..];
            if (raw_linux) {
                const rc = linux.pwrite(self.fd, rest.ptr, rest.len, off);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return error.Io;
                        done += rc;
                    },
                    .INTR => {},
                    .NOSPC, .DQUOT, .FBIG => return error.NoSpace,
                    else => return error.Io,
                }
            } else {
                const rc = c.pwrite(self.fd, rest.ptr, rest.len, off);
                if (rc > 0) {
                    done += @intCast(rc);
                } else if (rc == 0) {
                    return error.Io;
                } else switch (c.errno(rc)) {
                    .INTR => {},
                    .NOSPC, .DQUOT, .FBIG => return error.NoSpace,
                    else => return error.Io,
                }
            }
        }
    }

    fn sync(ctx: *anyopaque) Error!void {
        const self = cast(ctx);
        if (raw_linux) {
            while (true) switch (linux.errno(linux.fsync(self.fd))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSPC, .DQUOT => return error.NoSpace,
                else => return error.Io,
            };
        }
        if (comptime builtin.os.tag.isDarwin()) if (self.sync_mode == .full and !self.full_sync_unsupported) {
            while (true) {
                const rc = c.fcntl(self.fd, c.F.FULLFSYNC);
                if (rc != -1) return;
                switch (c.errno(rc)) {
                    .INTR => continue,
                    // Not supported by this filesystem: fsync is the best it offers.
                    .OPNOTSUPP, .INVAL, .NOTTY => {
                        self.full_sync_unsupported = true;
                        break;
                    },
                    else => return error.Io,
                }
            }
        };
        while (true) {
            const rc = c.fsync(self.fd);
            if (rc == 0) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC, .DQUOT => return error.NoSpace,
                else => return error.Io,
            }
        }
    }

    fn size(ctx: *anyopaque) Error!u64 {
        const self = cast(ctx);
        if (raw_linux) {
            const rc = linux.lseek(self.fd, 0, linux.SEEK.END);
            if (linux.errno(rc) != .SUCCESS) return error.Io;
            return rc;
        }
        const rc = c.lseek(self.fd, 0, c.SEEK.END);
        if (rc < 0) return error.Io;
        return @intCast(rc);
    }

    fn truncate(ctx: *anyopaque, len: u64) Error!void {
        const self = cast(ctx);
        if (raw_linux) {
            while (true) switch (linux.errno(linux.ftruncate(self.fd, @intCast(len)))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOSPC, .FBIG => return error.NoSpace,
                else => return error.Io,
            };
        }
        while (true) {
            const rc = c.ftruncate(self.fd, @intCast(len));
            if (rc == 0) return;
            switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC, .FBIG => return error.NoSpace,
                else => return error.Io,
            }
        }
    }
};

fn terminate(buf: *[4096]u8, path: []const u8) error{NameTooLong}![*:0]const u8 {
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0].ptr;
}

/// Remove a file (benchmarks and the self-test clean up after themselves).
pub fn unlink(path: []const u8) error{ NameTooLong, Io }!void {
    var buf: [4096]u8 = undefined;
    const z = try terminate(&buf, path);
    if (raw_linux) {
        if (linux.errno(linux.unlinkat(linux.AT.FDCWD, z, 0)) != .SUCCESS) return error.Io;
        return;
    }
    if (c.unlink(z) != 0) return error.Io;
}
