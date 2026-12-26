//! What the host says about a file, with what std.Io leaves out: owner, links, device numbers and
//! extended attributes.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;

pub const Stat = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    links: u64,
    size: u64,
    /// As SquashFS has it: 12 bits for the major number, and 20 for the minor.
    rdev: u32,
    mtime: i64,
};

fn pack(major: u32, minor: u32) error{StatFailed}!u32 {
    if (major > 0xfff or minor > 0xfffff) return error.StatFailed;
    return (minor & 0xff) | major << 8 | (minor & 0xfff00) << 12;
}

pub fn lstat(path: [:0]const u8) error{ StatFailed, FileNotFound }!Stat {
    if (is_linux) {
        var s: linux.Statx = undefined;
        const want: linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .GID = true, .MTIME = true, .INO = true, .SIZE = true };
        switch (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, want, &s))) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return error.FileNotFound,
            else => return error.StatFailed,
        }
        return .{
            .dev = @as(u64, s.dev_major) << 32 | s.dev_minor,
            .ino = s.ino,
            .mode = s.mode,
            .uid = s.uid,
            .gid = s.gid,
            .links = s.nlink,
            .size = s.size,
            .rdev = try pack(s.rdev_major, s.rdev_minor),
            .mtime = s.mtime.sec,
        };
    }
    var s: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &s, std.c.AT.SYMLINK_NOFOLLOW) != 0) return switch (std.c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.FileNotFound,
        else => error.StatFailed,
    };
    const rdev: u32 = @bitCast(s.rdev);
    return .{
        .dev = @as(u32, @bitCast(s.dev)),
        .ino = s.ino,
        .mode = s.mode,
        .uid = s.uid,
        .gid = s.gid,
        .links = s.nlink,
        .size = @intCast(@max(s.size, 0)),
        // Darwin: 8 bits and 24.
        .rdev = if (s.mode & 0o170000 == 0o020000 or s.mode & 0o170000 == 0o060000) try pack(rdev >> 24, rdev & 0xffffff) else 0,
        .mtime = s.mtime().sec,
    };
}

/// Each with a zero behind it. Only on Linux; elsewhere there are none that Linux would know.
pub fn xattrNames(a: std.mem.Allocator, path: [:0]const u8) error{ OutOfMemory, StatFailed }![]const u8 {
    if (!is_linux) return "";
    // The most that Linux gives.
    const buf = try a.alloc(u8, 65536);
    const n = linux.llistxattr(path, buf.ptr, buf.len);
    return switch (linux.errno(n)) {
        .SUCCESS => buf[0..n],
        .OPNOTSUPP => "",
        else => error.StatFailed,
    };
}

/// Null if there is none of that name.
pub fn xattr(a: std.mem.Allocator, path: [:0]const u8, name: [:0]const u8) error{ OutOfMemory, StatFailed }!?[]const u8 {
    if (!is_linux) return null;
    const buf = try a.alloc(u8, 65536);
    const n = linux.lgetxattr(path, name, buf.ptr, buf.len);
    return switch (linux.errno(n)) {
        .SUCCESS => buf[0..n],
        .NODATA, .OPNOTSUPP => null,
        else => error.StatFailed,
    };
}
