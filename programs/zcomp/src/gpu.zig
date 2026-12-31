//! The `gpu` backend: `/dev/gpu0` (zigix-os `docs/abi/gpu.md`, version 1). Two sealed memfds
//! are the scanout buffers; a present sends the damage rectangles of the buffer it flips to;
//! the cursor is the hardware plane. System calls go through `Device`, so the tests run this
//! file against a fake that keeps the host's copy of every buffer.

const std = @import("std");
const zr = @import("zraster");
const platform = @import("platform.zig");
const backend_mod = @import("backend.zig");
const Backend = backend_mod.Backend;
const Size = backend_mod.Size;
const CursorImage = backend_mod.CursorImage;
const PresentError = backend_mod.PresentError;
const cursor_dim = backend_mod.cursor_dim;

pub const abi = struct {
    pub const Info = extern struct { version: u32 = 0, scanouts: u32 = 0, caps: u32 = 0, reserved: u32 = 0 };
    pub const Display = extern struct { scanout: u32, enabled: u32 = 0, width: u32 = 0, height: u32 = 0 };
    pub const Import = extern struct { fd: i32, format: u32, offset: u64 = 0, width: u32, height: u32, stride: u32, handle: u32 = 0 };
    pub const Rect = extern struct { x: u32, y: u32, width: u32, height: u32 };
    pub const Present = extern struct { scanout: u32, handle: u32, nrects: u32, reserved: u32 = 0, rects: u64 };
    pub const Cursor = extern struct { scanout: u32, handle: u32, hot_x: u32 = 0, hot_y: u32 = 0 };
    pub const CursorPos = extern struct { scanout: u32, x: i32, y: i32, reserved: u32 = 0 };
    pub const Event = extern struct { type: u32, scanout: u32, seq: u64, sec: i64, nsec: i64 };

    /// Linux's _IOC with type 'G'.
    fn ioc(dir: u32, nr: u32, size: u32) u32 {
        return dir << 30 | size << 16 | 'G' << 8 | nr;
    }
    pub const get_info = ioc(2, 0, @sizeOf(Info));
    pub const get_display = ioc(3, 1, @sizeOf(Display));
    pub const import_memfd = ioc(3, 2, @sizeOf(Import));
    pub const release = ioc(1, 3, 4);
    pub const present = ioc(1, 4, @sizeOf(Present));
    pub const cursor_set = ioc(1, 5, @sizeOf(Cursor));
    pub const cursor_move = ioc(1, 6, @sizeOf(CursorPos));

    pub const version = 1;
    pub const cap_cursor: u32 = 1;
    pub const format_argb: u32 = 1;
    pub const format_xrgb: u32 = 2;
    pub const max_rects = 64;
    pub const ev_flip_done: u32 = 1;
    pub const ev_display: u32 = 2;
};

pub const IoError = error{ Again, NoDevice, Refused };

/// A shrink-sealed memfd mapped writable.
pub const Memory = struct { fd: platform.Fd, bytes: []align(platform.page_size) u8 };

pub const Device = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        ioctl: *const fn (*anyopaque, request: u32, arg: *anyopaque) IoError!void,
        alloc: *const fn (*anyopaque, len: usize) error{OutOfMemory}!Memory,
        free: *const fn (*anyopaque, Memory) void,
    };

    fn ioctl(d: Device, request: u32, arg: *anyopaque) IoError!void {
        return d.vtable.ioctl(d.ptr, request, arg);
    }
};

const Buffer = struct {
    mem: Memory,
    handle: u32,
    surface: zr.Surface,
    /// Frames old, as `zraster.damage` counts: 0 unknown, 1 shown last.
    age: u8 = 0,
};

pub const InitError = IoError || error{ OutOfMemory, WrongVersion, NoCursor, NoDisplay };

pub const Gpu = struct {
    dev: Device,
    scanout: u32,
    buffers: [2]Buffer,
    back: u1 = 0,
    /// Two images, so the one the plane shows is never written.
    cursors: [2]Buffer,
    cursor_next: u1 = 0,
    size: Size,
    lost: bool = false,
    /// Between `letGo` and `takeBack`: there are no buffers.
    away: bool = false,

    pub fn init(dev: Device, scanout: u32) InitError!Gpu {
        var info: abi.Info = .{};
        try dev.ioctl(abi.get_info, &info);
        if (info.version != abi.version) return error.WrongVersion;
        if (info.caps & abi.cap_cursor == 0) return error.NoCursor;
        const size = (try displaySize(dev, scanout)) orelse return error.NoDisplay;
        const buffers = try pair(dev, size, abi.format_xrgb);
        errdefer for (buffers) |b| drop(dev, b);
        return .{
            .dev = dev,
            .scanout = scanout,
            .buffers = buffers,
            .cursors = try pair(dev, .{ .w = cursor_dim, .h = cursor_dim }, abi.format_argb),
            .size = size,
        };
    }

    /// Give all the memory back: another program has the display now. The size stays the one that was.
    pub fn letGo(g: *Gpu) void {
        if (g.away) return;
        g.deinit();
        g.away = true;
    }

    /// Start anew on the device, which the caller has opened again. On an error nothing has changed, and it can be
    /// tried again.
    pub fn takeBack(g: *Gpu) InitError!void {
        if (g.away) g.* = try init(g.dev, g.scanout);
    }

    pub fn deinit(g: *Gpu) void {
        if (g.away) return;
        for (g.buffers) |b| drop(g.dev, b);
        for (g.cursors) |b| drop(g.dev, b);
    }

    fn displaySize(dev: Device, scanout: u32) IoError!?Size {
        var d: abi.Display = .{ .scanout = scanout };
        try dev.ioctl(abi.get_display, &d);
        if (d.enabled == 0 or d.width == 0 or d.height == 0) return null;
        return .{ .w = @min(d.width, zr.Surface.max_dim), .h = @min(d.height, zr.Surface.max_dim) };
    }

    fn pair(dev: Device, size: Size, format: u32) InitError![2]Buffer {
        const a = try create(dev, size, format);
        errdefer drop(dev, a);
        return .{ a, try create(dev, size, format) };
    }

    fn create(dev: Device, size: Size, format: u32) InitError!Buffer {
        const px = @as(usize, size.w) * size.h;
        const mem = try dev.vtable.alloc(dev.ptr, px * 4);
        errdefer dev.vtable.free(dev.ptr, mem);
        var im: abi.Import = .{ .fd = mem.fd, .format = format, .width = size.w, .height = size.h, .stride = size.w * 4 };
        try dev.ioctl(abi.import_memfd, &im);
        const pixels: []zr.Pixel = @ptrCast(mem.bytes[0 .. px * 4]);
        return .{ .mem = mem, .handle = im.handle, .surface = .{ .pixels = pixels, .width = size.w, .height = size.h, .stride = size.w } };
    }

    fn drop(dev: Device, b: Buffer) void {
        var handle = b.handle;
        dev.ioctl(abi.release, &handle) catch {};
        dev.vtable.free(dev.ptr, b.mem);
    }

    /// After a display-changed event, with no flip in flight: take the display's new size.
    /// True when it differs; the buffers are then new, of age 0. A display that went away
    /// keeps the old size.
    pub fn refresh(g: *Gpu) InitError!bool {
        if (g.away) return false;
        const size = (try displaySize(g.dev, g.scanout)) orelse return false;
        if (size.w == g.size.w and size.h == g.size.h) return false;
        const fresh = try pair(g.dev, size, abi.format_xrgb);
        const old = g.buffers;
        g.buffers = fresh;
        g.back = 0;
        g.size = size;
        for (old) |b| drop(g.dev, b);
        return true;
    }

    pub fn backend(g: *Gpu) Backend {
        return .{ .ptr = g, .vtable = &vtable };
    }

    const vtable = Backend.VTable{
        .size = getSize,
        .acquire = acquire,
        .present = present,
        .setCursor = setCursor,
        .moveCursor = moveCursor,
    };

    fn cast(p: *anyopaque) *Gpu {
        return @ptrCast(@alignCast(p));
    }
    fn getSize(p: *anyopaque) Size {
        return cast(p).size;
    }
    fn acquire(p: *anyopaque) backend_mod.Frame {
        const g = cast(p);
        const b = &g.buffers[g.back];
        return .{ .surface = b.surface, .age = b.age };
    }

    fn present(p: *anyopaque, region: *const zr.Region) PresentError!void {
        const g = cast(p);
        if (g.away) return error.Busy;
        var rects: [abi.max_rects]abi.Rect = undefined;
        comptime std.debug.assert(zr.Region.capacity <= abi.max_rects);
        const screen = g.buffers[g.back].surface.bounds();
        var n: u32 = 0;
        for (region.slice()) |r0| {
            const r = r0.intersect(screen);
            if (r.isEmpty()) continue;
            rects[n] = .{ .x = @intCast(r.x), .y = @intCast(r.y), .width = @intCast(r.w), .height = @intCast(r.h) };
            n += 1;
        }
        // No rectangles would mean the whole buffer to the device.
        if (n == 0) return;
        var arg: abi.Present = .{ .scanout = g.scanout, .handle = g.buffers[g.back].handle, .nrects = n, .rects = @intFromPtr(&rects) };
        g.dev.ioctl(abi.present, &arg) catch |e| switch (e) {
            error.Again => return error.Busy,
            else => {
                g.lost = true;
                return error.Lost;
            },
        };
        const shown = g.back;
        const other = shown ^ 1;
        if (g.buffers[other].age != 0) g.buffers[other].age +|= 1;
        g.buffers[shown].age = 1;
        g.back = other;
    }

    fn setCursor(p: *anyopaque, image: ?*const CursorImage) bool {
        const g = cast(p);
        if (g.away) return false;
        var arg: abi.Cursor = .{ .scanout = g.scanout, .handle = 0 };
        if (image) |i| {
            const b = &g.cursors[g.cursor_next];
            @memcpy(b.surface.pixels, &i.pixels);
            arg.handle = b.handle;
            arg.hot_x = i.hot_x;
            arg.hot_y = i.hot_y;
        }
        if (!g.cursorIoctl(abi.cursor_set, &arg)) return false;
        if (image != null) g.cursor_next ^= 1;
        return true;
    }

    /// False when the device's queue is full. A refusal for any other reason is final.
    fn cursorIoctl(g: *Gpu, request: u32, arg: *anyopaque) bool {
        g.dev.ioctl(request, arg) catch |e| switch (e) {
            error.Again => return false,
            error.NoDevice => g.lost = true,
            error.Refused => {},
        };
        return true;
    }

    fn moveCursor(p: *anyopaque, x: i32, y: i32) bool {
        const g = cast(p);
        if (g.away) return false;
        var arg: abi.CursorPos = .{ .scanout = g.scanout, .x = x, .y = y };
        return g.cursorIoctl(abi.cursor_move, &arg);
    }
};

pub const Notice = struct {
    /// CLOCK_MONOTONIC of the last completed flip, if one completed.
    flip_ns: ?u64 = null,
    display_changed: bool = false,
};

/// What a `read` of the device returned: whole 32-byte records.
pub fn parseEvents(bytes: []const u8) Notice {
    var n: Notice = .{};
    var i: usize = 0;
    while (i + @sizeOf(abi.Event) <= bytes.len) : (i += @sizeOf(abi.Event)) {
        const e = std.mem.bytesToValue(abi.Event, bytes[i..][0..@sizeOf(abi.Event)]);
        switch (e.type) {
            abi.ev_flip_done => n.flip_ns = @as(u64, @intCast(std.math.clamp(e.sec, 0, 1 << 32))) * std.time.ns_per_s + @as(u64, @intCast(std.math.clamp(e.nsec, 0, std.time.ns_per_s - 1))),
            abi.ev_display => n.display_changed = true,
            else => {},
        }
    }
    return n;
}

test "the ABI's sizes and ioctl numbers are docs/abi/gpu.md's" {
    const expectEqual = std.testing.expectEqual;
    // _IOC(dir, 'G', nr, size): the sizes are the document's struct comments.
    try expectEqual(@as(u32, 0x8010_4700), abi.get_info);
    try expectEqual(@as(u32, 0xC010_4701), abi.get_display);
    try expectEqual(@as(u32, 0xC020_4702), abi.import_memfd);
    try expectEqual(@as(u32, 0x4004_4703), abi.release);
    try expectEqual(@as(u32, 0x4018_4704), abi.present);
    try expectEqual(@as(u32, 0x4010_4705), abi.cursor_set);
    try expectEqual(@as(u32, 0x4010_4706), abi.cursor_move);
    try expectEqual(@as(usize, 32), @sizeOf(abi.Event));
    try expectEqual(@as(usize, 16), @sizeOf(abi.Rect));
}

test "events: the last flip's time, display changes, unknown types and short tails" {
    var bytes: [3 * 32 + 7]u8 = @splat(0);
    const ev = [_]abi.Event{
        .{ .type = 1, .scanout = 0, .seq = 1, .sec = 2, .nsec = 5 },
        .{ .type = 9, .scanout = 0, .seq = 0, .sec = -1, .nsec = -1 },
        .{ .type = 2, .scanout = 0, .seq = 0, .sec = 0, .nsec = 0 },
    };
    @memcpy(bytes[0..96], std.mem.asBytes(&ev));
    const n = parseEvents(&bytes);
    try std.testing.expectEqual(@as(?u64, 2_000_000_005), n.flip_ns);
    try std.testing.expect(n.display_changed);
    try std.testing.expectEqual(Notice{}, parseEvents(bytes[0..31]));
}
