//! Memory: a stack allocator whose marks free everything since, and the guard on native
//! stack depth that turns runaway recursion into an error.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Allocations are released together, back to a mark. A command's words live here for as
/// long as the command runs.
pub const Stack = struct {
    gpa: Allocator,
    top: ?*Chunk = null,
    /// One emptied chunk is kept, so a loop at a chunk's edge does not map and unmap.
    spare: ?*Chunk = null,
    held: usize = 0,
    limit: usize = 1 << 30,

    const Chunk = struct {
        prev: ?*Chunk,
        cap: usize,
        end: usize,
        fn bytes(c: *Chunk) [*]u8 {
            return @as([*]u8, @ptrCast(c)) + header;
        }
    };
    const header = std.mem.alignForward(usize, @sizeOf(Chunk), 16);
    const min_chunk = 16 * 1024 - header;

    pub const Mark = struct { chunk: ?*Chunk, end: usize };

    pub fn mark(s: *Stack) Mark {
        return .{ .chunk = s.top, .end = if (s.top) |t| t.end else 0 };
    }

    pub fn release(s: *Stack, m: Mark) void {
        while (s.top != m.chunk) {
            const c = s.top orelse return;
            s.top = c.prev;
            s.drop(c);
        }
        if (s.top) |t| t.end = m.end;
    }

    fn drop(s: *Stack, c: *Chunk) void {
        if (s.spare == null and c.cap == min_chunk) {
            s.spare = c;
            return;
        }
        s.held -= c.cap;
        s.gpa.rawFree(@as([*]u8, @ptrCast(c))[0 .. header + c.cap], .@"16", @returnAddress());
    }

    pub fn deinit(s: *Stack) void {
        s.release(.{ .chunk = null, .end = 0 });
        if (s.spare) |c| {
            s.held -= c.cap;
            s.gpa.rawFree(@as([*]u8, @ptrCast(c))[0 .. header + c.cap], .@"16", @returnAddress());
            s.spare = null;
        }
    }

    pub fn allocator(s: *Stack) Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (s.top) |t| {
            const at = a.forward(t.end);
            if (at <= t.cap and len <= t.cap - at) {
                t.end = at + len;
                return t.bytes() + at;
            }
        }
        if (len > s.limit or @intFromEnum(a) > 4) return null;
        const cap = @max(min_chunk, len);
        const c: *Chunk = if (cap == min_chunk and s.spare != null) blk: {
            const c = s.spare.?;
            s.spare = null;
            break :blk c;
        } else blk: {
            if (s.held + cap > s.limit) return null;
            const p = s.gpa.rawAlloc(header + cap, .@"16", ra) orelse return null;
            s.held += cap;
            const c: *Chunk = @ptrCast(@alignCast(p));
            c.cap = cap;
            break :blk c;
        };
        c.prev = s.top;
        c.end = len;
        s.top = c;
        return c.bytes();
    }

    fn resize(ctx: *anyopaque, m: []u8, _: Alignment, new: usize, _: usize) bool {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (new <= m.len) {
            if (s.isLast(m)) s.top.?.end -= m.len - new;
            return true;
        }
        if (!s.isLast(m)) return false;
        const t = s.top.?;
        if (new - m.len > t.cap - t.end) return false;
        t.end += new - m.len;
        return true;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: Alignment, new: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, m, a, new, ra)) m.ptr else null;
    }

    fn free(ctx: *anyopaque, m: []u8, _: Alignment, _: usize) void {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (s.isLast(m)) s.top.?.end -= m.len;
    }

    fn isLast(s: *Stack, m: []u8) bool {
        const t = s.top orelse return false;
        return @intFromPtr(m.ptr) + m.len == @intFromPtr(t.bytes()) + t.end;
    }
};

/// Recursion follows the input (nested commands, functions, arithmetic), so its depth is
/// held to a share of the native stack.
pub const Guard = struct {
    base: usize = 0,
    budget: usize = 0,

    pub fn init(budget: usize) Guard {
        return .{ .base = @frameAddress(), .budget = budget };
    }

    pub inline fn check(g: Guard) error{TooDeep}!void {
        const here = @frameAddress();
        const used = if (here > g.base) here - g.base else g.base - here;
        if (used > g.budget) return error.TooDeep;
    }
};

test "a mark releases what came after it, across chunks" {
    var s: Stack = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    const a = s.allocator();
    const keep = try a.dupe(u8, "keep");
    const m = s.mark();
    for (0..100) |_| _ = try a.alloc(u8, 1000);
    _ = try a.alloc(u8, 100_000);
    s.release(m);
    try std.testing.expectEqualStrings("keep", keep);
    try std.testing.expect(s.held <= 2 * Stack.min_chunk);
}

test "the limit is a failed allocation" {
    var s: Stack = .{ .gpa = std.testing.allocator, .limit = 100_000 };
    defer s.deinit();
    try std.testing.expectError(error.OutOfMemory, s.allocator().alloc(u8, 100_001));
    var n: usize = 0;
    while (n < 1000) : (n += 1) _ = s.allocator().alloc(u8, 1000) catch break;
    try std.testing.expect(n > 50 and n <= 100);
}
