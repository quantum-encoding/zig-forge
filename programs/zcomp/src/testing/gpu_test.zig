//! The gpu backend against a device that behaves as zigix-os `docs/abi/gpu.md` says, and keeps
//! the host's copy of every buffer apart from the guest's: only the rectangles of a present
//! reach it. What it shows must still be every window composed from scratch.

const std = @import("std");
const zcomp = @import("zcomp");
const zr = @import("zraster");
const world = @import("world.zig");
const quick = @import("build_options").quick;
const gpu = zcomp.gpu;
const abi = gpu.abi;
const testing = std.testing;
const alloc = testing.allocator;

const Fake = struct {
    w: u32,
    h: u32,
    enabled: bool = true,
    version: u32 = 1,
    caps: u32 = 1,
    mems: std.ArrayList([]align(4096) u8) = .empty,
    buffers: std.AutoHashMapUnmanaged(u32, Buf) = .empty,
    next_handle: u32 = 1,
    shown: u32 = 0,
    flips: u64 = 0,
    presents: u64 = 0,
    transferred: u64 = 0,
    busy: bool = false,
    revoked: bool = false,
    refused: u32 = 0,
    cursor: ?[64 * 64]u32 = null,
    cursor_pos: abi.CursorPos = .{ .scanout = 0, .x = 0, .y = 0 },
    /// Fail the import after this many.
    imports_left: u32 = 1000,

    const Buf = struct { guest: []align(4096) u8, host: []u32, w: u32, h: u32, stride: u32, format: u32 };

    fn deinit(f: *Fake) !void {
        const leaked = f.buffers.count();
        var it = f.buffers.valueIterator();
        while (it.next()) |b| alloc.free(b.host);
        f.buffers.deinit(alloc);
        var live: usize = 0;
        for (f.mems.items) |m| live += @intFromBool(m.len > 0);
        for (f.mems.items) |m| if (m.len > 0) alloc.free(m);
        f.mems.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), live);
        try testing.expectEqual(@as(u32, 0), leaked);
        try testing.expectEqual(@as(u32, 0), f.refused);
    }

    fn device(f: *Fake) gpu.Device {
        return .{ .ptr = f, .vtable = &.{ .ioctl = ioctl, .alloc = allocMem, .free = freeMem } };
    }

    fn allocMem(ptr: *anyopaque, len: usize) error{OutOfMemory}!gpu.Memory {
        const f: *Fake = @ptrCast(@alignCast(ptr));
        const m = try alloc.alignedAlloc(u8, .fromByteUnits(4096), std.mem.alignForward(usize, len, 4096));
        @memset(m, 0);
        try f.mems.append(alloc, m);
        return .{ .fd = @intCast(f.mems.items.len - 1), .bytes = m };
    }

    fn freeMem(ptr: *anyopaque, m: gpu.Memory) void {
        const f: *Fake = @ptrCast(@alignCast(ptr));
        alloc.free(f.mems.items[@intCast(m.fd)]);
        f.mems.items[@intCast(m.fd)] = &.{};
    }

    fn ioctl(ptr: *anyopaque, request: u32, arg: *anyopaque) gpu.IoError!void {
        const f: *Fake = @ptrCast(@alignCast(ptr));
        if (f.revoked) return error.NoDevice;
        f.handle(request, arg) catch |e| {
            if (e == error.Refused) f.refused += 1;
            return e;
        };
    }

    fn at(comptime T: type, arg: *anyopaque) *T {
        return @ptrCast(@alignCast(arg));
    }

    /// Each arm checks what the document says the kernel checks.
    fn handle(f: *Fake, request: u32, arg: *anyopaque) gpu.IoError!void {
        switch (request) {
            abi.get_info => at(abi.Info, arg).* = .{ .version = f.version, .scanouts = 1, .caps = f.caps },
            abi.get_display => {
                const d = at(abi.Display, arg);
                if (d.scanout != 0) return error.Refused;
                d.* = .{ .scanout = 0, .enabled = @intFromBool(f.enabled), .width = f.w, .height = f.h };
            },
            abi.import_memfd => {
                const m = at(abi.Import, arg);
                const mem = f.mems.items[@intCast(m.fd)];
                if (m.format < 1 or m.format > 2 or m.width == 0 or m.width > 16384 or m.height == 0 or m.height > 16384) return error.Refused;
                if (m.stride < m.width * 4 or m.offset % 4 != 0) return error.Refused;
                if (m.offset + @as(u64, m.stride) * m.height > mem.len) return error.Refused;
                if (f.imports_left == 0) return error.NoDevice;
                f.imports_left -= 1;
                const host = alloc.alloc(u32, @as(usize, m.width) * m.height) catch return error.Again;
                @memset(host, 0xdead_beef);
                m.handle = f.next_handle;
                f.next_handle += 1;
                f.buffers.put(alloc, m.handle, .{ .guest = mem, .host = host, .w = m.width, .h = m.height, .stride = m.stride, .format = m.format }) catch return error.Again;
            },
            abi.release => {
                const h = at(u32, arg).*;
                const b = f.buffers.fetchRemove(h) orelse return error.Refused;
                alloc.free(b.value.host);
                if (f.shown == h) f.shown = 0;
            },
            abi.present => {
                const m = at(abi.Present, arg);
                const b = f.buffers.getPtr(m.handle) orelse return error.Refused;
                if (m.scanout != 0 or m.nrects > 64 or m.reserved != 0 or b.format != 2) return error.Refused;
                if (f.busy) return error.Again;
                if (m.nrects == 0) f.transfer(b, .{ .x = 0, .y = 0, .width = b.w, .height = b.h });
                const rects: [*]const abi.Rect = @ptrFromInt(@as(usize, @intCast(m.rects)));
                for (rects[0..m.nrects]) |r| f.transfer(b, r);
                f.presents += 1;
                if (f.shown != m.handle) f.flips += 1;
                f.shown = m.handle;
            },
            abi.cursor_set => {
                const m = at(abi.Cursor, arg);
                if (f.busy) return error.Again;
                if (m.handle == 0) {
                    f.cursor = null;
                    return;
                }
                const b = f.buffers.getPtr(m.handle) orelse return error.Refused;
                if (b.w != 64 or b.h != 64 or b.format != 1 or m.hot_x > 63 or m.hot_y > 63) return error.Refused;
                const px: []const u32 = @ptrCast(b.guest);
                f.cursor = px[0 .. 64 * 64].*;
            },
            abi.cursor_move => {
                if (f.busy) return error.Again;
                f.cursor_pos = at(abi.CursorPos, arg).*;
            },
            else => return error.Refused,
        }
    }

    fn transfer(f: *Fake, b: *Buf, r: abi.Rect) void {
        const x1 = @min(@as(u64, r.x) + r.width, b.w);
        const y1 = @min(@as(u64, r.y) + r.height, b.h);
        const px: []const u32 = @ptrCast(b.guest);
        var y: usize = r.y;
        while (y < y1) : (y += 1) {
            if (r.x >= x1) break;
            const n: usize = @intCast(x1 - r.x);
            @memcpy(b.host[y * b.w + r.x ..][0..n], px[y * (b.stride / 4) + r.x ..][0..n]);
            f.transferred += n;
        }
    }

    fn expectShows(f: *Fake, w: *world.World) !void {
        const b = f.buffers.get(f.shown) orelse return error.NothingShown;
        var full = try zr.Surface.init(alloc, b.w, b.h);
        defer full.deinit(alloc);
        w.comp.paintReference(full);
        try testing.expectEqualSlices(u32, full.pixels, b.host);
    }
};

test "gpu: the host shows every window composed from scratch, from damage-only presents, across a display resize" {
    var seed: u64 = 1;
    while (seed <= if (quick) 3 else 12) : (seed += 1) {
        var f = Fake{ .w = 320, .h = 240 };
        var g = try gpu.Gpu.init(f.device(), 0);
        var w: world.World = undefined;
        try w.init(.{ .w = 320, .h = 240, .backend = g.backend() });
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        const a = try w.peer();
        const b = try w.peer();
        _ = try a.window(1, 90, 70, zr.color.rgb(0x884422));
        _ = try b.window(1, 80, 60, zr.color.rgb(0x226688));
        for (0..80) |k| {
            const c = if (r.boolean()) a else b;
            const file = c.files.get(101).?;
            const win = c.win(1);
            const x = r.uintLessThan(u32, win.w);
            const y = r.uintLessThan(u32, win.h);
            const color = r.int(u32);
            file.pixels()[y * win.w + x] = color;
            try c.show(1, 101, .{ .x = @intCast(x), .y = @intCast(y), .width = 1, .height = 1 });
            if (r.uintLessThan(u8, 3) == 0) {
                // Drag a title bar.
                try w.point(win.x + 5, win.y - 5);
                try w.key(zcomp.input.btn_left, true);
                try w.point(r.uintLessThan(u16, 300), r.uintLessThan(u16, 220));
                try w.key(zcomp.input.btn_left, false);
            }
            if (k == 40) {
                f.w = 280;
                f.h = 260;
                try testing.expect(try g.refresh());
                try testing.expect(!try g.refresh());
                w.comp.outputResized();
            }
            f.busy = r.uintLessThan(u8, 6) == 0;
            try w.step();
            f.busy = false;
            // Busy is not lost: the process exits only for the latter.
            try testing.expect(!w.comp.lost and !g.lost);
            try w.step();
            try f.expectShows(&w);
        }
        // Each present flips to the other buffer, and most of the screen never travels.
        try testing.expectEqual(f.presents, f.flips);
        try testing.expect(f.transferred < f.presents * 320 * 240 / 4);
        w.deinit();
        g.deinit();
        try f.deinit();
    }
}

test "gpu: the cursor is the hardware plane's, moved without a present" {
    var f = Fake{ .w = 320, .h = 240 };
    var g = try gpu.Gpu.init(f.device(), 0);
    var w: world.World = undefined;
    try w.init(.{ .w = 320, .h = 240, .backend = g.backend() });
    try w.step();
    try w.step();
    const n = f.presents;
    f.busy = true;
    try w.point(100, 50);
    try w.step();
    f.busy = false;
    try testing.expect(w.comp.deadline() != null);
    try w.step();
    try testing.expect(f.cursor_pos.x == 100 and f.cursor_pos.y == 50);
    try testing.expectEqual(zcomp.backend.arrow(1).pixels, f.cursor.?);
    try testing.expectEqual(n, f.presents);
    w.deinit();
    g.deinit();
    try f.deinit();
}

test "gpu: a revoked device is reported as lost" {
    var f = Fake{ .w = 320, .h = 240 };
    var g = try gpu.Gpu.init(f.device(), 0);
    var w: world.World = undefined;
    try w.init(.{ .w = 320, .h = 240, .backend = g.backend() });
    f.revoked = true;
    try w.step();
    try testing.expect(w.comp.lost and g.lost);
    w.deinit();
    g.deinit();
    f.revoked = false;
    // The kernel released everything at the revoke.
    var it = f.buffers.valueIterator();
    while (it.next()) |b| alloc.free(b.host);
    f.buffers.clearRetainingCapacity();
    try f.deinit();
}

test "gpu: an unknown ABI version, no cursor plane or no display is refused, and nothing leaks" {
    const cases = [_]struct { f: Fake, e: gpu.InitError }{
        .{ .f = .{ .w = 8, .h = 8, .version = 2 }, .e = error.WrongVersion },
        .{ .f = .{ .w = 8, .h = 8, .caps = 0 }, .e = error.NoCursor },
        .{ .f = .{ .w = 8, .h = 8, .enabled = false }, .e = error.NoDisplay },
        .{ .f = .{ .w = 8, .h = 8, .imports_left = 1 }, .e = error.NoDevice },
        .{ .f = .{ .w = 8, .h = 8, .imports_left = 3 }, .e = error.NoDevice },
    };
    for (cases) |c| {
        var f = c.f;
        try testing.expectError(c.e, gpu.Gpu.init(f.device(), 0));
        try f.deinit();
    }
}

test "gpu: a failed resize keeps the buffers there were" {
    var f = Fake{ .w = 64, .h = 64 };
    var g = try gpu.Gpu.init(f.device(), 0);
    f.w = 128;
    f.imports_left = 1;
    try testing.expectError(error.NoDevice, g.refresh());
    try testing.expectEqual(@as(u32, 64), g.size.w);
    f.imports_left = 9;
    try testing.expect(try g.refresh());
    f.enabled = false;
    try testing.expect(!try g.refresh());
    g.deinit();
    try f.deinit();
}

test "gpu: given away and taken back: no memory is kept meanwhile, and a try without memory changes nothing" {
    var f = Fake{ .w = 320, .h = 240 };
    var g = try gpu.Gpu.init(f.device(), 0);
    var w: world.World = undefined;
    try w.init(.{ .w = 320, .h = 240, .backend = g.backend() });
    const a = try w.peer();
    _ = try a.window(1, 90, 70, zr.color.rgb(0x884422));
    try w.step();
    for ([_][2]u32{ .{ 320, 240 }, .{ 280, 260 } }) |size| {
        w.comp.pause(w.now);
        g.letGo();
        g.letGo();
        try testing.expectEqual(0, f.buffers.count());
        for (f.mems.items) |m| try testing.expectEqual(0, m.len);
        // Nothing reaches the device, whoever has it now, and it is not taken for lost.
        const n = f.presents;
        f.revoked = true;
        f.cursor = null;
        var all: zr.Region = .{};
        all.add(zr.Rect.init(0, 0, 9, 9));
        const b = g.backend();
        try testing.expectError(error.Busy, b.present(&all));
        try testing.expect(!b.setCursor(null) and !b.moveCursor(1, 1));
        for (0..5) |_| try w.step();
        try testing.expect(!try g.refresh());
        f.revoked = false;
        f.w = size[0];
        f.h = size[1];
        for ([_]u32{ 0, 1, 3 }) |k| {
            f.imports_left = k;
            try testing.expect(if (g.takeBack()) |_| false else |_| true);
            try testing.expectEqual(0, f.buffers.count());
        }
        f.refused = 0;
        f.imports_left = 1000;
        try testing.expect(f.presents == n and !g.lost and !w.comp.lost);
        try g.takeBack();
        try g.takeBack();
        w.comp.goOn(&.{}, w.now);
        try w.step();
        try w.step();
        try testing.expect(f.presents > n);
        try testing.expectEqual(zcomp.backend.arrow(1).pixels, f.cursor.?);
        try f.expectShows(&w);
    }
    g.letGo();
    w.deinit();
    g.deinit();
    try f.deinit();
}
