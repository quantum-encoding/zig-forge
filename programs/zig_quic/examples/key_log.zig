//! SSLKEYLOGFILE support for the example programs.
const std = @import("std");
const quic = @import("zig_quic");

pub const KeyLogFile = struct {
    io: std.Io,
    file: std.Io.File,
    pos: u64 = 0,

    pub fn open(io: std.Io, path: []const u8) !KeyLogFile {
        return .{ .io = io, .file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = .fromMode(0o600) }) };
    }

    /// `f` must stay where it is while the result is in use.
    pub fn keyLog(f: *KeyLogFile) quic.connection.KeyLog {
        return .{ .ctx = f, .writeFn = write };
    }

    fn write(ctx: ?*anyopaque, label: []const u8, random: *const [32]u8, secret: []const u8) void {
        const f: *KeyLogFile = @ptrCast(@alignCast(ctx.?));
        var buf: [300]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} {x} {x}\n", .{ label, random, secret }) catch return;
        f.file.writePositionalAll(f.io, line, f.pos) catch return;
        f.pos += line.len;
    }
};
