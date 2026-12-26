//! /dev/trial, by which Zigix's kernel is told that the update it runs was confirmed: until then it
//! starts the machine again after a panic or a standstill.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Device = struct {
    path: [*:0]const u8 = "/dev/trial",
    major: u32 = 10,
    minor: u32 = 240,

    pub const Error = error{ NotTheDevice, NotPermitted, Refused };

    /// A kernel without the device has nothing to end.
    ///
    /// Written to only if what is open is that character device: a file, a link or a pipe in its
    /// place is left as it is, and none of them is waited for.
    pub fn end(d: Device) Error!void {
        const opened = linux.open(d.path, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0);
        const fd: linux.fd_t = switch (linux.errno(opened)) {
            .SUCCESS => @intCast(opened),
            .NOENT => return,
            .ACCES, .PERM => return error.NotPermitted,
            // A link, a directory, a pipe that nobody reads.
            .LOOP, .ISDIR, .NXIO => return error.NotTheDevice,
            else => return error.Refused,
        };
        defer _ = linux.close(fd);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS) return error.Refused;
        if (st.mode & linux.S.IFMT != linux.S.IFCHR) return error.NotTheDevice;
        if (st.rdev_major != d.major or st.rdev_minor != d.minor) return error.NotTheDevice;
        const written = linux.write(fd, "0", 1);
        switch (linux.errno(written)) {
            .SUCCESS => if (written != 1) return error.Refused,
            .PERM => return error.NotPermitted,
            else => return error.Refused,
        }
    }
};

const testing = std.testing;

/// Linux's own devices stand for it: /dev/null takes what is written, /dev/full refuses it.
const null_device: Device = .{ .path = "/dev/null", .major = 1, .minor = 3 };

test "the trial device: the one with its number is written to, and none is no error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try null_device.end();
    try (Device{ .path = "/dev/there-is-none" }).end();
    try testing.expectError(error.Refused, (Device{ .path = "/dev/full", .major = 1, .minor = 7 }).end());
}

test "the trial device: another device in its place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Written to, /dev/full would have said Refused.
    try testing.expectError(error.NotTheDevice, (Device{ .path = "/dev/full", .major = 1, .minor = 3 }).end());
    try testing.expectError(error.NotTheDevice, (Device{ .path = "/dev/full", .major = 10, .minor = 7 }).end());
}

test "the trial device: a file, a link, a pipe and a directory in its place" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/tmp/zpkg-trial-{d}", .{linux.getpid()}, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(dir, 0o700)));
    defer _ = linux.rmdir(dir);
    var path_buf: [80]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/trial", .{dir}, 0);
    const planted: Device = .{ .path = path, .major = 1, .minor = 3 };

    try testing.expectEqual(.SUCCESS, linux.errno(linux.symlink("/dev/null", path)));
    try testing.expectError(error.NotTheDevice, planted.end());
    _ = linux.unlink(path);

    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(path, 0o700)));
    try testing.expectError(error.NotTheDevice, planted.end());
    _ = linux.rmdir(path);

    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknod(path, linux.S.IFIFO | 0o600, 0)));
    try testing.expectError(error.NotTheDevice, planted.end());
    // One that somebody reads can be opened.
    const pipe = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(pipe));
    var got: [4]u8 = undefined;
    const in_pipe = planted.end();
    const read_pipe = linux.read(@intCast(pipe), &got, got.len);
    _ = linux.close(@intCast(pipe));
    _ = linux.unlink(path);
    try testing.expectError(error.NotTheDevice, in_pipe);
    try testing.expectEqual(0, read_pipe);

    const file = linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o600);
    try testing.expectEqual(.SUCCESS, linux.errno(file));
    defer _ = linux.close(@intCast(file));
    const in_file = planted.end();
    _ = linux.unlink(path);
    try testing.expectError(error.NotTheDevice, in_file);
    try testing.expectEqual(0, linux.read(@intCast(file), &got, got.len));
}
