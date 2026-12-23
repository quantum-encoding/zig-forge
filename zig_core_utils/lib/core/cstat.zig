//! File metadata with the calling style of C's stat functions, for utilities that
//! still link libc. The figures come from the platform layer, never from a struct
//! layout declared by hand, so they are right on every processor.

const std = @import("std");
const sys = @import("sys.zig");
const Timespec = std.c.timespec;

pub const Stat = struct {
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    rdev: u64,
    size: i64,
    blksize: i64,
    /// Units of 512 bytes.
    blocks: i64,
    atim: Timespec,
    mtim: Timespec,
    ctim: Timespec,
    /// Zero when the file system does not record it.
    birthtim: Timespec,

    pub fn atime(s: Stat) Timespec {
        return s.atim;
    }
    pub fn mtime(s: Stat) Timespec {
        return s.mtim;
    }
    pub fn ctime(s: Stat) Timespec {
        return s.ctim;
    }
};

pub fn isDir(mode: u32) bool {
    return mode & sys.S.IFMT == sys.S.IFDIR;
}

/// A device number as the system packs it for user programs.
fn pack(major: u32, minor: u32) u64 {
    if (!sys.is_linux) return @as(u64, major) << 24 | minor;
    return (@as(u64, major & 0xfffff000) << 32) | (@as(u64, major & 0xfff) << 8) | (@as(u64, minor & 0xffffff00) << 12) | (minor & 0xff);
}

fn fill(r: sys.Error!sys.Stat, out: *Stat) c_int {
    const s = r catch |e| {
        // Callers look at errno, as after a failed C call.
        std.c._errno().* = switch (e) {
            inline else => |x| if (@hasField(std.c.E, @errorName(x)[1..])) @intCast(@intFromEnum(@field(std.c.E, @errorName(x)[1..]))) else @intCast(@intFromEnum(std.c.E.IO)),
        };
        return -1;
    };
    const t = struct {
        fn f(x: sys.Time) Timespec {
            return .{ .sec = @intCast(x.sec), .nsec = @intCast(x.nsec) };
        }
    }.f;
    out.* = .{
        .dev = pack(s.dev_major, s.dev_minor),
        .ino = s.ino,
        .nlink = s.nlink,
        .mode = s.mode,
        .uid = s.uid,
        .gid = s.gid,
        .rdev = pack(s.rdev_major, s.rdev_minor),
        .size = std.math.lossyCast(i64, s.size),
        .blksize = s.blksize,
        .blocks = std.math.lossyCast(i64, s.blocks),
        .atim = t(s.atime),
        .mtim = t(s.mtime),
        .ctim = t(s.ctime),
        .birthtim = t(s.btime orelse .{}),
    };
    return 0;
}

pub fn stat(path: [*:0]const u8, out: *Stat) c_int {
    return fill(sys.stat(std.mem.span(path)), out);
}
pub fn lstat(path: [*:0]const u8, out: *Stat) c_int {
    return fill(sys.lstat(std.mem.span(path)), out);
}
pub fn fstat(fd: c_int, out: *Stat) c_int {
    return fill(sys.fstat(fd), out);
}
/// Only AT_SYMLINK_NOFOLLOW is known among the flags.
pub fn fstatat(dir: c_int, path: [*:0]const u8, out: *Stat, flags: u32) c_int {
    return fill(sys.statAt(dir, std.mem.span(path), if (flags & std.c.AT.SYMLINK_NOFOLLOW != 0) .nofollow else .follow), out);
}
