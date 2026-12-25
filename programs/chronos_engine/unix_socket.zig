//! Unix domain stream sockets for chronosd and its client, over the C library.

const std = @import("std");
const c = std.c;
const posix = std.posix;

pub const Stream = struct {
    handle: posix.fd_t,

    pub fn connect(path: []const u8) !Stream {
        const s = try open();
        errdefer s.close();
        const address = try addressOf(path);
        if (c.connect(s.handle, @ptrCast(&address), @sizeOf(posix.sockaddr.un)) != 0) return switch (posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .CONNREFUSED => error.ConnectionRefused,
            .ACCES, .PERM => error.PermissionDenied,
            else => error.ConnectFailed,
        };
        return s;
    }

    pub fn listen(path: []const u8, backlog: c_uint) !Stream {
        const s = try open();
        errdefer s.close();
        const address = try addressOf(path);
        if (c.bind(s.handle, @ptrCast(&address), @sizeOf(posix.sockaddr.un)) != 0) return error.BindFailed;
        if (c.listen(s.handle, backlog) != 0) return error.ListenFailed;
        return s;
    }

    pub fn accept(s: Stream) !Stream {
        while (true) {
            const fd = c.accept(s.handle, null, null);
            if (fd >= 0) return .{ .handle = fd };
            if (posix.errno(fd) != .INTR) return error.AcceptFailed;
        }
    }

    /// 0 at the end of the stream.
    pub fn read(s: Stream, buf: []u8) !usize {
        while (true) {
            const n = c.read(s.handle, buf.ptr, buf.len);
            if (n >= 0) return @intCast(n);
            if (posix.errno(n) != .INTR) return error.ReadFailed;
        }
    }

    pub fn writeAll(s: Stream, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = c.write(s.handle, rest.ptr, rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
            } else if (n == 0 or posix.errno(n) != .INTR) return error.WriteFailed;
        }
    }

    pub fn close(s: Stream) void {
        _ = c.close(s.handle);
    }

    fn open() !Stream {
        const fd = c.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;
        return .{ .handle = fd };
    }
};

fn addressOf(path: []const u8) !posix.sockaddr.un {
    var address: posix.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..path.len], path);
    return address;
}
