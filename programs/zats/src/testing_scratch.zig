//! A directory for one test, outside of the repository, gone afterwards.

const std = @import("std");
const c = std.c;

pub const Scratch = struct {
    path: [:0]const u8,

    pub fn init() !Scratch {
        const base = if (c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
        var id: [8]u8 = undefined;
        try @import("random.zig").fill(&id);
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/zats-test-{s}", .{ base, &std.fmt.bytesToHex(id, .lower) }, 0);
        if (c.mkdir(path.ptr, 0o700) != 0) return error.MakeDirFailed;
        return .{ .path = path };
    }

    pub fn deinit(s: Scratch) void {
        empty(s.path);
        std.testing.allocator.free(s.path);
    }

    /// Links are not followed.
    fn empty(path: [:0]const u8) void {
        if (c.unlink(path.ptr) == 0) return;
        if (c.opendir(path.ptr)) |dir| {
            defer _ = c.closedir(dir);
            while (c.readdir(dir)) |e| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ path, name }, 0) catch return;
                defer std.testing.allocator.free(child);
                empty(child);
            }
        }
        _ = c.rmdir(path.ptr);
    }

    pub fn file(s: Scratch, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ s.path, name }, 0);
    }

    pub fn write(s: Scratch, name: []const u8, data: []const u8) !void {
        const p = try s.file(name);
        defer std.testing.allocator.free(p);
        const fd = c.open(p.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = c.close(fd);
        if (c.write(fd, data.ptr, data.len) != data.len) return error.WriteFailed;
    }

    /// Null when there is no such file. The caller frees it.
    pub fn read(s: Scratch, name: []const u8) !?[]u8 {
        const p = try s.file(name);
        defer std.testing.allocator.free(p);
        const fd = c.open(p.ptr, .{}, @as(c.mode_t, 0));
        if (fd < 0) return null;
        defer _ = c.close(fd);
        const size: usize = @intCast(c.lseek(fd, 0, c.SEEK.END));
        const buf = try std.testing.allocator.alloc(u8, size);
        if (c.pread(fd, buf.ptr, size, 0) != size) return error.ReadFailed;
        return buf;
    }
};
