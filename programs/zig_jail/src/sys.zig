const std = @import("std");
const linux = std.os.linux;

/// The result of a system call, or an error after a line that says what failed.
pub fn check(rc: usize, what: []const u8) error{SyscallFailed}!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    std.debug.print("zig-jail: {s}: {t}\n", .{ what, e });
    return error.SyscallFailed;
}

pub fn fd(rc: usize, what: []const u8) error{SyscallFailed}!i32 {
    return @intCast(try check(rc, what));
}

pub fn readAll(file: i32, buf: []u8) ![]u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(file, buf[n..].ptr, buf.len - n);
        if (linux.errno(rc) == .INTR) continue;
        const got = try check(rc, "read");
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

/// Writes a small file such as those of /proc, which take their text in one call.
pub fn put(path: [*:0]const u8, text: []const u8) !void {
    const f = try fd(linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0), std.mem.span(path));
    defer _ = linux.close(f);
    if (try check(linux.write(f, text.ptr, text.len), std.mem.span(path)) != text.len) return error.ShortWrite;
}
