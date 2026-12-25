//! Two small allocators: a budget over the caller's allocator, and a bump allocator for
//! values that live for one row.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Passes requests on until `limit` bytes are in use.
pub const Budget = struct {
    child: Allocator,
    limit: usize,
    used: usize = 0,

    pub fn allocator(b: *Budget) Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn cast(ctx: *anyopaque) *Budget {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, al: Alignment, ra: usize) ?[*]u8 {
        const b = cast(ctx);
        if (len > b.limit - b.used) return null;
        const p = b.child.rawAlloc(len, al, ra) orelse return null;
        b.used += len;
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, al: Alignment, new: usize, ra: usize) bool {
        const b = cast(ctx);
        if (new > mem.len and new - mem.len > b.limit - b.used) return false;
        if (!b.child.rawResize(mem, al, new, ra)) return false;
        b.used = b.used - mem.len + new;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, al: Alignment, new: usize, ra: usize) ?[*]u8 {
        const b = cast(ctx);
        if (new > mem.len and new - mem.len > b.limit - b.used) return null;
        const p = b.child.rawRemap(mem, al, new, ra) orelse return null;
        b.used = b.used - mem.len + new;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, al: Alignment, ra: usize) void {
        const b = cast(ctx);
        b.child.rawFree(mem, al, ra);
        b.used -= mem.len;
    }
};

/// Memory for the values of one row: allocating moves a pointer, `reset` forgets it all.
pub const Scratch = struct {
    child: Allocator,
    first: [512]u8 align(16) = undefined,
    chunks: std.ArrayList([]align(16) u8) = .empty,
    /// Bytes used in the newest chunk (or in `first`).
    at: usize = 0,

    pub fn init(child: Allocator) Scratch {
        return .{ .child = child };
    }

    pub fn deinit(s: *Scratch) void {
        for (s.chunks.items) |c| s.child.free(c);
        s.chunks.deinit(s.child);
        s.* = .{ .child = s.child };
    }

    pub fn reset(s: *Scratch) void {
        s.at = 0;
        // Keep one ordinary chunk; give the big and the many back.
        while (s.chunks.items.len > 1 or (s.chunks.items.len == 1 and s.chunks.items[0].len > 1 << 16)) s.child.free(s.chunks.pop().?);
    }

    pub fn allocator(s: *Scratch) Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = Allocator.noFree } };
    }

    fn space(s: *Scratch) []align(16) u8 {
        return if (s.chunks.items.len == 0) &s.first else s.chunks.items[s.chunks.items.len - 1];
    }

    fn alloc(ctx: *anyopaque, len: usize, al: Alignment, _: usize) ?[*]u8 {
        const s: *Scratch = @ptrCast(@alignCast(ctx));
        if (al.toByteUnits() > 16) return null;
        const cur = s.space();
        const from = al.forward(s.at);
        if (from <= cur.len and len <= cur.len - from) {
            s.at = from + len;
            return cur.ptr + from;
        }
        const size = @max(cur.len * 2, std.math.add(usize, len, 16) catch return null);
        const chunk = s.child.alignedAlloc(u8, .@"16", size) catch return null;
        s.chunks.append(s.child, chunk) catch {
            s.child.free(chunk);
            return null;
        };
        s.at = len;
        return chunk.ptr;
    }

    fn resize(ctx: *anyopaque, mem: []u8, _: Alignment, new: usize, _: usize) bool {
        const s: *Scratch = @ptrCast(@alignCast(ctx));
        if (new <= mem.len) return true;
        const cur = s.space();
        // Only the newest allocation can grow in place.
        if (mem.ptr + mem.len != cur.ptr + s.at) return false;
        if (new - mem.len > cur.len - s.at) return false;
        s.at += new - mem.len;
        return true;
    }
};

test "scratch: contents survive growth, reset reuses" {
    var s = Scratch.init(std.testing.allocator);
    defer s.deinit();
    for (0..3) |_| {
        const a = s.allocator();
        var list: std.ArrayList(u8) = .empty;
        const other = try a.dupe(u8, "neighbour");
        for (0..5000) |i| try list.append(a, @truncate(i));
        for (list.items, 0..) |c, i| try std.testing.expectEqual(@as(u8, @truncate(i)), c);
        try std.testing.expectEqualStrings("neighbour", other);
        s.reset();
    }
}

test "budget: refuses past the limit and gives memory back" {
    var b: Budget = .{ .child = std.testing.allocator, .limit = 100 };
    const a = b.allocator();
    const x = try a.alloc(u8, 60);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 41));
    a.free(x);
    a.free(try a.alloc(u8, 100));
}
