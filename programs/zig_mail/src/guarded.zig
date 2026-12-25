//! Memory that ends at an unreadable page, for tests.

const std = @import("std");

pub const Guarded = struct {
    map: []align(std.heap.page_size_min) u8,
    page: usize,

    pub fn init(size: usize) !Guarded {
        const page = std.heap.pageSize();
        const len = std.mem.alignForward(usize, size, page) + page;
        const map = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (std.c.mprotect(@ptrCast(@alignCast(map.ptr + len - page)), page, .{}) != 0) return error.Unexpected;
        return .{ .map = map, .page = page };
    }

    /// The last `len` bytes before the unreadable page.
    pub fn end(g: Guarded, len: usize) []u8 {
        const all = g.map[0 .. g.map.len - g.page];
        return all[all.len - len ..];
    }

    pub fn put(g: Guarded, s: []const u8) []const u8 {
        const to = g.end(s.len);
        @memcpy(to, s);
        return to;
    }

    pub fn deinit(g: Guarded) void {
        std.posix.munmap(g.map);
    }
};
