//! The primitives several processes coordinate through (SPEC §12): byte-range locks owned
//! by an open file, and a 256-byte state area. `FileLocks` is the real thing (OFD locks on
//! the database file, `<path>-lock` for the state); `SimLocks` in simlocks.zig stands in
//! for the kernel in the fuzzer.

const std = @import("std");
const builtin = @import("builtin");
const file = @import("file.zig");
const clock = @import("clock.zig");

const raw_linux = builtin.os.tag == .linux and !builtin.link_libc;
const linux = std.os.linux;
const c = std.c;

pub const state_size = 256;

pub const Error = error{Io};

pub const Mode = enum { shared, exclusive };

pub const Held = struct { start: u64, len: u64, mode: Mode };

pub const Locks = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Take the lock without waiting; false when another owner's lock conflicts.
        lock: *const fn (ctx: *anyopaque, start: u64, len: u64, mode: Mode) Error!bool,
        unlock: *const fn (ctx: *anyopaque, start: u64, len: u64) Error!void,
        /// Some lock another owner holds in the range (any of them), or null.
        query: *const fn (ctx: *anyopaque, start: u64, len: u64) Error!?Held,
        /// Read the state area; bytes never written read as zero.
        read: *const fn (ctx: *anyopaque, buf: *[state_size]u8) Error!void,
        write: *const fn (ctx: *anyopaque, off: u64, bytes: []const u8) Error!void,
        /// False in a forked child, which must not use or drop its parent's locks.
        owned: *const fn (ctx: *anyopaque) bool,
        /// Whether other open files really see the exclusive lock this one holds at `at`.
        enforced: *const fn (ctx: *anyopaque, at: u64) Error!bool,
        random: *const fn (ctx: *anyopaque) Error!u64,
        pause: *const fn (ctx: *anyopaque, ns: u64) void,
        /// Monotonic nanoseconds, for deadlines.
        now: *const fn (ctx: *anyopaque) u64,
    };

    pub inline fn lock(l: Locks, start: u64, len: u64, mode: Mode) Error!bool {
        return l.vtable.lock(l.ctx, start, len, mode);
    }
    pub inline fn unlock(l: Locks, start: u64, len: u64) Error!void {
        return l.vtable.unlock(l.ctx, start, len);
    }
    pub inline fn query(l: Locks, start: u64, len: u64) Error!?Held {
        return l.vtable.query(l.ctx, start, len);
    }
    pub inline fn read(l: Locks, buf: *[state_size]u8) Error!void {
        return l.vtable.read(l.ctx, buf);
    }
    pub inline fn write(l: Locks, off: u64, bytes: []const u8) Error!void {
        return l.vtable.write(l.ctx, off, bytes);
    }
    pub inline fn owned(l: Locks) bool {
        return l.vtable.owned(l.ctx);
    }
    pub inline fn enforced(l: Locks, at: u64) Error!bool {
        return l.vtable.enforced(l.ctx, at);
    }
    pub inline fn random(l: Locks) Error!u64 {
        return l.vtable.random(l.ctx);
    }
    pub inline fn pause(l: Locks, ns: u64) void {
        l.vtable.pause(l.ctx, ns);
    }
    pub inline fn now(l: Locks) u64 {
        return l.vtable.now(l.ctx);
    }
};

pub const FileLocks = struct {
    /// The database file: byte-range locks live on its inode.
    db_fd: i32,
    /// `<path>-lock`, or -1 in exclusive mode, which needs no shared state.
    state_fd: i32,
    pid: i32,
    path_buf: [4096]u8 = undefined,
    path_len: usize = 0,

    /// Holds nothing; `close` is a no-op.
    pub const none: FileLocks = .{ .db_fd = -1, .state_fd = -1, .pid = 0 };

    pub const OpenError = file.OpenError || error{LockingUnsupported};

    /// `db_fd` stays the caller's; the lock file (if `with_state`) is opened here.
    pub fn open(path: []const u8, db_fd: i32, with_state: bool) OpenError!FileLocks {
        if (!try localFilesystem(db_fd)) return error.LockingUnsupported;
        var probe = flock(F_WRLCK, 0, 1);
        if (fcntlLock(db_fd, GETLK, &probe) != .SUCCESS) return error.LockingUnsupported;
        var self: FileLocks = .{ .db_fd = db_fd, .state_fd = -1, .pid = getpid() };
        var buf: [4096]u8 = undefined;
        const suffix = "-lock";
        if (path.len + suffix.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        self.path_buf = buf;
        self.path_len = path.len;
        if (!with_state) return self;
        @memcpy(buf[path.len..][0..suffix.len], suffix);
        // Never through a symlink: the name is predictable, so in a directory others can
        // write to it could point anywhere.
        self.state_fd = try file.openFd(buf[0 .. path.len + suffix.len], .{ .create = true, .nofollow = true });
        errdefer file.closeFd(self.state_fd);
        if (!try localFilesystem(self.state_fd)) return error.LockingUnsupported;
        return self;
    }

    pub fn close(self: *FileLocks) void {
        if (self.state_fd >= 0) file.closeFd(self.state_fd);
        self.state_fd = -1;
    }

    pub fn locks(self: *FileLocks) Locks {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Locks.VTable = .{
        .lock = vLock,
        .unlock = vUnlock,
        .query = vQuery,
        .read = vRead,
        .write = vWrite,
        .owned = vOwned,
        .enforced = vEnforced,
        .random = vRandom,
        .pause = vPause,
        .now = vNow,
    };

    fn cast(ctx: *anyopaque) *FileLocks {
        return @ptrCast(@alignCast(ctx));
    }

    fn vLock(ctx: *anyopaque, start: u64, len: u64, mode: Mode) Error!bool {
        return setLock(cast(ctx).db_fd, start, len, mode) catch return error.Io;
    }

    fn vUnlock(ctx: *anyopaque, start: u64, len: u64) Error!void {
        var fl = flock(F_UNLCK, start, len);
        switch (fcntlLock(cast(ctx).db_fd, SETLK, &fl)) {
            .SUCCESS => {},
            else => return error.Io,
        }
    }

    fn vQuery(ctx: *anyopaque, start: u64, len: u64) Error!?Held {
        var fl = flock(F_WRLCK, start, len);
        if (fcntlLock(cast(ctx).db_fd, GETLK, &fl) != .SUCCESS) return error.Io;
        if (fl.type == F_UNLCK) return null;
        const s: u64 = if (fl.start < 0) 0 else @intCast(fl.start);
        // Length 0 means "to the end of the offset space".
        const n: u64 = if (fl.len <= 0) std.math.maxInt(i64) - s else @intCast(fl.len);
        return .{ .start = s, .len = n, .mode = if (fl.type == F_WRLCK) .exclusive else .shared };
    }

    fn vRead(ctx: *anyopaque, buf: *[state_size]u8) Error!void {
        return file.preadAll(cast(ctx).state_fd, buf, 0) catch error.Io;
    }

    fn vWrite(ctx: *anyopaque, off: u64, bytes: []const u8) Error!void {
        return file.pwriteAll(cast(ctx).state_fd, bytes, off) catch error.Io;
    }

    fn vOwned(ctx: *anyopaque) bool {
        return getpid() == cast(ctx).pid;
    }

    /// Some filesystems accept every lock and enforce none.
    fn vEnforced(ctx: *anyopaque, at: u64) Error!bool {
        const self = cast(ctx);
        const fd = file.openFd(self.path_buf[0..self.path_len], .{}) catch return error.Io;
        defer file.closeFd(fd);
        const got = setLock(fd, at, 1, .exclusive) catch return false;
        return !got;
    }

    fn vRandom(_: *anyopaque) Error!u64 {
        var b: [8]u8 = undefined;
        if (builtin.os.tag == .linux) {
            while (true) {
                const rc = linux.getrandom(&b, b.len, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => if (rc == b.len) break,
                    .INTR => {},
                    else => return error.Io,
                }
            }
        } else c.arc4random_buf(&b, b.len);
        return std.mem.readInt(u64, &b, .little);
    }

    fn vPause(_: *anyopaque, ns: u64) void {
        clock.sleepNs(ns);
    }

    fn vNow(_: *anyopaque) u64 {
        return clock.nowNs();
    }
};

pub fn getpid() i32 {
    if (raw_linux) return @intCast(linux.getpid());
    return @intCast(c.getpid());
}

// ---- fcntl ----------------------------------------------------------------------------

const Flock = if (raw_linux) linux.Flock else c.Flock;
const is_darwin = builtin.os.tag.isDarwin();
// Darwin's <sys/fcntl.h> values; std has only the Linux ones.
const SETLK: i32 = if (is_darwin) 90 else linux.F.OFD_SETLK;
const GETLK: i32 = if (is_darwin) 92 else linux.F.OFD_GETLK;
const F_RDLCK: i16 = if (is_darwin) c.F.RDLCK else linux.F.RDLCK;
const F_WRLCK: i16 = if (is_darwin) c.F.WRLCK else linux.F.WRLCK;
const F_UNLCK: i16 = if (is_darwin) c.F.UNLCK else linux.F.UNLCK;

fn flock(kind: i16, start: u64, len: u64) Flock {
    var fl = std.mem.zeroes(Flock);
    fl.type = kind;
    fl.whence = 0; // SEEK_SET
    fl.start = @intCast(start);
    fl.len = @intCast(len);
    return fl; // OFD commands require pid = 0
}

fn fcntlLock(fd: i32, cmd: i32, fl: *Flock) c.E {
    while (true) {
        const e: c.E = if (raw_linux)
            linux.errno(linux.fcntl(fd, cmd, @intFromPtr(fl)))
        else
            c.errno(c.fcntl(fd, cmd, fl));
        if (e != .INTR) return e;
    }
}

fn setLock(fd: i32, start: u64, len: u64, mode: Mode) error{ Io, LockingUnsupported }!bool {
    var fl = flock(if (mode == .shared) F_RDLCK else F_WRLCK, start, len);
    return switch (fcntlLock(fd, SETLK, &fl)) {
        .SUCCESS => true,
        .AGAIN, .ACCES => false,
        .INVAL, .OPNOTSUPP, .NOSYS => error.LockingUnsupported,
        else => error.Io,
    };
}

// ---- filesystem -------------------------------------------------------------------------

/// Whether every user of this file shares one kernel's page cache and lock table.
fn localFilesystem(fd: i32) error{Io}!bool {
    if (is_darwin) return darwinLocal(fd);
    if (builtin.os.tag != .linux) return false;
    // `struct statfs` begins with the filesystem type on every Linux target; the rest is
    // not looked at, so its layout does not matter here.
    var buf: [64]usize = @splat(0);
    const nr: linux.SYS = if (@hasField(linux.SYS, "fstatfs")) .fstatfs else return false;
    const rc = linux.syscall2(nr, @as(usize, @bitCast(@as(isize, fd))), @intFromPtr(&buf));
    if (linux.errno(rc) != .SUCCESS) return false;
    return linuxLocalType(@truncate(buf[0]));
}

/// Magic numbers from <linux/magic.h> and the filesystems' own headers.
fn linuxLocalType(magic: u32) bool {
    return switch (magic) {
        0xEF53, // ext2, ext3, ext4
        0x58465342, // XFS
        0x9123683E, // Btrfs
        0xF2F52010, // F2FS
        0x01021994, // tmpfs
        0x858458F6, // ramfs
        0x794C7630, // overlayfs
        0x2FC12FC1, // ZFS
        0xCA451A4E, // bcachefs
        0x2011BAB0, // exFAT
        0x4D44, // FAT
        0x5346544E, // NTFS
        0x7366746E, // ntfs3
        => true,
        else => false,
    };
}

const AttrList = extern struct {
    bitmapcount: u16 = 5,
    reserved: u16 = 0,
    commonattr: u32 = 0,
    volattr: u32 = 0,
    dirattr: u32 = 0,
    fileattr: u32 = 0,
    forkattr: u32 = 0,
};
extern "c" fn fgetattrlist(fd: c_int, list: *AttrList, buf: *anyopaque, size: usize, options: c_uint) c_int;

fn darwinLocal(fd: i32) error{Io}!bool {
    const ATTR_VOL_INFO: u32 = 0x80000000;
    const ATTR_VOL_MOUNTFLAGS: u32 = 0x00004000;
    const MNT_LOCAL: u32 = 0x00001000;
    var list: AttrList = .{ .volattr = ATTR_VOL_INFO | ATTR_VOL_MOUNTFLAGS };
    var out: extern struct { len: u32, flags: u32 } = .{ .len = 0, .flags = 0 };
    if (fgetattrlist(fd, &list, &out, @sizeOf(@TypeOf(out)), 0) != 0) return false;
    return out.len == @sizeOf(@TypeOf(out)) and out.flags & MNT_LOCAL != 0;
}

test "locks: network and FUSE filesystem types are refused, local ones accepted" {
    // Linux <linux/magic.h>: NFS, SMB, CIFS, SMB2, FUSE, 9p, Ceph, AFS.
    for ([_]u32{ 0x6969, 0x517B, 0xFF534D42, 0xFE534D42, 0x65735546, 0x01021997, 0x00C36400, 0x5346414F, 0 }) |m|
        try std.testing.expect(!linuxLocalType(m));
    for ([_]u32{ 0xEF53, 0x01021994, 0x58465342 }) |m| try std.testing.expect(linuxLocalType(m));
}
