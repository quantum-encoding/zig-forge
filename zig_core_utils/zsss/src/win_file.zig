//! The zsss CLI's file I/O on Windows, which has none of the POSIX calls the
//! other platforms' branches use (open/read/write/mkdir/clock_gettime).
//!
//! The POSIX branch opens with O_NOFOLLOW so a symlink planted at an input or
//! output path is never read or written through. The same guarantee here: each
//! file is opened with FILE_FLAG_OPEN_REPARSE_POINT, which opens a symlink (or
//! junction, or any reparse point) itself rather than its target, and the
//! handle's attributes are then checked, so a reparse point is refused before a
//! byte moves. The check is on the open handle, not the path, so nothing can be
//! swapped in between the check and the I/O.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const HANDLE = *anyopaque;
const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);

const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const FILE_SHARE_READ: u32 = 0x0000_0001;
const OPEN_EXISTING: u32 = 3;
const CREATE_NEW: u32 = 1;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x0000_0080;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0000_0400;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x0000_0010;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const ERROR_ALREADY_EXISTS: u32 = 183;
const ERROR_FILE_EXISTS: u32 = 80;
const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_PATH_NOT_FOUND: u32 = 3;
const ERROR_HANDLE_EOF: u32 = 38;
const ERROR_BROKEN_PIPE: u32 = 109;
const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;
const STD_INPUT_HANDLE: u32 = 0xFFFF_FFF6;

const FILETIME = extern struct { low: u32, high: u32 };

const BY_HANDLE_FILE_INFORMATION = extern struct {
    attributes: u32,
    creation_time: FILETIME,
    last_access_time: FILETIME,
    last_write_time: FILETIME,
    volume_serial_number: u32,
    file_size_high: u32,
    file_size_low: u32,
    number_of_links: u32,
    file_index_high: u32,
    file_index_low: u32,
};

extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*anyopaque,
    disposition: u32,
    flags: u32,
    template: ?HANDLE,
) callconv(.winapi) usize;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn FlushFileBuffers(h: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetFileInformationByHandle(h: HANDLE, info: *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) i32;
extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetSystemTimeAsFileTime(time: *FILETIME) callconv(.winapi) void;

/// Opens `path` without following a reparse point, then refuses one: the handle is
/// returned only for a plain file. Null when it cannot be opened or is refused.
fn openPlainFile(allocator: Allocator, path: []const u8, access: u32, share: u32, disposition: u32) !?HANDLE {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.InvalidUtf8 => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer allocator.free(wide);

    const raw = CreateFileW(wide.ptr, access, share, null, disposition, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, null);
    if (raw == INVALID_HANDLE_VALUE) return null;
    const h: HANDLE = @ptrFromInt(raw);

    var info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(h, &info) == 0 or
        info.attributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) != 0)
    {
        _ = CloseHandle(h);
        return null;
    }
    return h;
}

/// An input file, or standard input for "-", with the errors of the POSIX branch.
pub const Reader = struct {
    handle: HANDLE,
    owned: bool,

    pub fn open(allocator: Allocator, path: []const u8) !Reader {
        if (std.mem.eql(u8, path, "-"))
            return .{ .handle = GetStdHandle(STD_INPUT_HANDLE) orelse return error.FileNotFound, .owned = false };
        const h = (try openPlainFile(allocator, path, GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING)) orelse
            return error.FileNotFound;
        return .{ .handle = h, .owned = true };
    }

    pub fn close(self: *Reader) void {
        if (self.owned) _ = CloseHandle(self.handle);
    }

    /// 0 only at the end of the file.
    pub fn read(self: *Reader, buffer: []u8) error{ReadFailed}!usize {
        var n: u32 = 0;
        if (ReadFile(self.handle, buffer.ptr, @intCast(@min(buffer.len, 1 << 30)), &n, null) != 0) return n;
        return switch (GetLastError()) {
            ERROR_HANDLE_EOF, ERROR_BROKEN_PIPE => 0,
            else => error.ReadFailed,
        };
    }
};

fn widePath(allocator: Allocator, path: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.InvalidUtf8 => error.CreateFileFailed,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `createFile` for Windows. Who may read it follows from the folder, which in a
/// person's profile is that person.
pub fn createFile(allocator: Allocator, path: []const u8, data: []const u8) !void {
    const wide = try widePath(allocator, path);
    defer allocator.free(wide);
    const raw = CreateFileW(wide.ptr, GENERIC_WRITE, 0, null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, null);
    if (raw == INVALID_HANDLE_VALUE) return switch (GetLastError()) {
        ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS => error.FileExists,
        else => error.CreateFileFailed,
    };
    const h: HANDLE = @ptrFromInt(raw);
    errdefer _ = DeleteFileW(wide.ptr);
    defer _ = CloseHandle(h);

    var written: usize = 0;
    while (written < data.len) {
        const chunk: u32 = @intCast(@min(data.len - written, 1 << 30));
        var n: u32 = 0;
        if (WriteFile(h, data.ptr + written, chunk, &n, null) == 0 or n == 0) return error.WriteFailed;
        written += n;
    }
    if (FlushFileBuffers(h) == 0) return error.WriteFailed;
}

pub fn nameTaken(allocator: Allocator, path: []const u8) !bool {
    const wide = try widePath(allocator, path);
    defer allocator.free(wide);
    if (GetFileAttributesW(wide.ptr) != INVALID_FILE_ATTRIBUTES) return true;
    return switch (GetLastError()) {
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => false,
        else => true,
    };
}

pub fn removeFile(allocator: Allocator, path: []const u8) bool {
    const wide = widePath(allocator, path) catch return false;
    defer allocator.free(wide);
    return DeleteFileW(wide.ptr) != 0;
}

/// `makeDirectory` for Windows: an existing directory is not an error.
pub fn makeDirectory(allocator: Allocator, path: []const u8) !void {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.InvalidUtf8 => return error.MkdirFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer allocator.free(wide);
    if (CreateDirectoryW(wide.ptr, null) == 0 and GetLastError() != ERROR_ALREADY_EXISTS) {
        return error.MkdirFailed;
    }
}

/// Wall-clock seconds since the Unix epoch. FILETIME counts 100 ns intervals since
/// 1601-01-01; 11 644 473 600 s separate the two epochs.
pub fn wallClockSeconds() i64 {
    var ft: FILETIME = undefined;
    GetSystemTimeAsFileTime(&ft);
    const ticks = (@as(u64, ft.high) << 32) | ft.low;
    return @as(i64, @intCast(ticks / 10_000_000)) - 11_644_473_600;
}
