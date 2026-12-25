//! An allocator for tests: before and after the pages of every allocation lie pages that
//! fault when touched. What is unchecked in the code, or in a build without checks, shows.

const std = @import("std");
const posix = std.posix;

pub const supported = switch (@import("builtin").os.tag) {
    .linux, .macos => true,
    else => false,
};

pub const Place = enum {
    /// The last byte lies directly before a guard, as far as the alignment allows.
    end,
    /// The first byte lies directly after a guard.
    start,

    pub fn allocator(comptime p: Place) std.mem.Allocator {
        const V = struct {
            fn alloc(_: *anyopaque, n: usize, a: std.mem.Alignment, _: usize) ?[*]u8 {
                const page = std.heap.pageSize();
                std.debug.assert(a.toByteUnits() <= page);
                const inner = std.mem.alignForward(usize, n, page);
                const all = posix.mmap(null, inner + 2 * page, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return null;
                const b = posix.mmap(@alignCast(all.ptr + page), inner, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0) catch {
                    posix.munmap(all);
                    return null;
                };
                return b.ptr + if (p == .end) a.backward(inner - n) else 0;
            }
            fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
                return false;
            }
            fn free(_: *anyopaque, b: []u8, _: std.mem.Alignment, _: usize) void {
                const page = std.heap.pageSize();
                const before = @intFromPtr(b.ptr) % page;
                const first: [*]align(std.heap.page_size_min) u8 = @alignCast(b.ptr - before - page);
                posix.munmap(first[0 .. std.mem.alignForward(usize, before + b.len, page) + 2 * page]);
            }
        };
        return .{ .ptr = undefined, .vtable = &.{ .alloc = V.alloc, .resize = V.resize, .remap = std.mem.Allocator.noRemap, .free = V.free } };
    }
};
