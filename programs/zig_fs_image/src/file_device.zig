//! A `Device` over an open file, for hosts with an operating system.

const std = @import("std");
const dev = @import("zig_fs_image").device;

pub const FileDevice = struct {
    io: std.Io,
    file: std.Io.File,
    size: u64,
    writable: bool,

    pub fn device(d: *FileDevice) dev.Device {
        return .{ .ptr = d, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = d.size };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) dev.Error!void {
        const d: *FileDevice = @ptrCast(@alignCast(ptr));
        const n = d.file.readPositionalAll(d.io, buf, off) catch return error.InputOutput;
        // The size was fixed at open; a file that shrank since is an error, not zeros.
        if (n != buf.len) return error.InputOutput;
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) dev.Error!void {
        const d: *FileDevice = @ptrCast(@alignCast(ptr));
        if (!d.writable) return error.ReadOnly;
        d.file.writePositionalAll(d.io, buf, off) catch return error.InputOutput;
    }

    fn flush(ptr: *anyopaque) dev.Error!void {
        const d: *FileDevice = @ptrCast(@alignCast(ptr));
        d.file.sync(d.io) catch return error.InputOutput;
    }
};
