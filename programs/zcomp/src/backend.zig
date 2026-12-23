//! Where frames go (GUI_SPEC §3.3). A backend hands out the buffer to render next with its
//! age, shows it with the rectangles that changed, and moves a cursor that is not part of the
//! frame. `Memory` renders into zraster's two-buffer memory scanout; `gpu.zig` drives
//! `/dev/gpu0`.

const std = @import("std");
const zr = @import("zraster");

pub const cursor_dim = 64;

pub const Size = struct { w: u32, h: u32 };
pub const Frame = struct { surface: zr.Surface, age: u8 };

pub const CursorImage = struct {
    /// Premultiplied ARGB, row by row.
    pixels: [cursor_dim * cursor_dim]zr.Pixel = @splat(0),
    hot_x: u32 = 0,
    hot_y: u32 = 0,
};

pub const PresentError = error{
    /// The device cannot take it now; the same frame may be tried again.
    Busy,
    /// The device is gone (revoked): nothing will be shown again.
    Lost,
};

pub const Backend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        size: *const fn (*anyopaque) Size,
        acquire: *const fn (*anyopaque) Frame,
        /// Show the acquired buffer. `rects` is never empty and lies inside the output. The
        /// flip is complete when the process reports it with `Compositor.flipDone`.
        present: *const fn (*anyopaque, rects: *const zr.Region) PresentError!void,
        /// Null hides the cursor. False: the device could not take it now, try again.
        setCursor: *const fn (*anyopaque, image: ?*const CursorImage) bool,
        moveCursor: *const fn (*anyopaque, x: i32, y: i32) bool,
    };

    pub fn size(b: Backend) Size {
        return b.vtable.size(b.ptr);
    }
    pub fn acquire(b: Backend) Frame {
        return b.vtable.acquire(b.ptr);
    }
    pub fn present(b: Backend, rects: *const zr.Region) PresentError!void {
        return b.vtable.present(b.ptr, rects);
    }
    pub fn setCursor(b: Backend, image: ?*const CursorImage) bool {
        return b.vtable.setCursor(b.ptr, image);
    }
    pub fn moveCursor(b: Backend, x: i32, y: i32) bool {
        return b.vtable.moveCursor(b.ptr, x, y);
    }
};

/// The headless backend. The cursor is recorded, never drawn, as on a hardware plane.
pub const Memory = struct {
    scanout: zr.MemoryScanout,
    cursor: ?CursorImage = null,
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    cursor_sets: u64 = 0,
    cursor_moves: u64 = 0,
    /// What the next presents answer, for tests.
    fail: ?PresentError = null,
    cursor_busy: bool = false,

    pub fn init(allocator: std.mem.Allocator, w: u32, h: u32) !Memory {
        return .{ .scanout = try zr.MemoryScanout.init(allocator, w, h) };
    }

    pub fn deinit(m: *Memory) void {
        m.scanout.deinit();
    }

    pub fn backend(m: *Memory) Backend {
        return .{ .ptr = m, .vtable = &vtable };
    }

    const vtable = Backend.VTable{
        .size = size,
        .acquire = acquire,
        .present = present,
        .setCursor = setCursor,
        .moveCursor = moveCursor,
    };

    fn cast(p: *anyopaque) *Memory {
        return @ptrCast(@alignCast(p));
    }
    fn size(p: *anyopaque) Size {
        const s = cast(p).scanout.buffers[0];
        return .{ .w = s.width, .h = s.height };
    }
    fn acquire(p: *anyopaque) Frame {
        const f = cast(p).scanout.acquire();
        return .{ .surface = f.surface, .age = f.age };
    }
    fn present(p: *anyopaque, rects: *const zr.Region) PresentError!void {
        const m = cast(p);
        if (m.fail) |e| return e;
        m.scanout.present(rects);
    }
    fn setCursor(p: *anyopaque, image: ?*const CursorImage) bool {
        const m = cast(p);
        if (m.cursor_busy) return false;
        m.cursor = if (image) |i| i.* else null;
        m.cursor_sets += 1;
        return true;
    }
    fn moveCursor(p: *anyopaque, x: i32, y: i32) bool {
        const m = cast(p);
        if (m.cursor_busy) return false;
        m.cursor_x = x;
        m.cursor_y = y;
        m.cursor_moves += 1;
        return true;
    }
};

/// The arrow shown over the ground, title bars and clients that set no cursor of their own.
pub fn arrow(scale: u16) CursorImage {
    const art = [_][]const u8{
        "X           ",
        "XX          ",
        "X.X         ",
        "X..X        ",
        "X...X       ",
        "X....X      ",
        "X.....X     ",
        "X......X    ",
        "X.......X   ",
        "X........X  ",
        "X.....XXXXX ",
        "X..X..X     ",
        "X.X X..X    ",
        "XX  X..X    ",
        "X    X..X   ",
        "     X..X   ",
        "      XX    ",
    };
    var img: CursorImage = .{};
    const s: usize = @max(1, @min(scale, 3));
    for (art, 0..) |line, y| for (line, 0..) |c, x| {
        const p: zr.Pixel = switch (c) {
            'X' => zr.color.rgb(0x000000),
            '.' => zr.color.rgb(0xffffff),
            else => continue,
        };
        for (0..s) |dy| for (0..s) |dx| {
            img.pixels[(y * s + dy) * cursor_dim + x * s + dx] = p;
        };
    };
    return img;
}

test "the arrow fits the 64x64 plane at every scale, its tip at the hotspot" {
    for (1..9) |s| {
        const a = arrow(@intCast(s));
        try std.testing.expectEqual(zr.color.rgb(0), a.pixels[0]);
        try std.testing.expect(a.hot_x == 0 and a.hot_y == 0);
    }
}
