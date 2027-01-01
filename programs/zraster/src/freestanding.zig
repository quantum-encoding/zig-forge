//! Root for the freestanding compile check (`zig build freestanding`): every public operation
//! is called with runtime values from an exported function, so its code is generated for
//! x86_64-freestanding and aarch64-freestanding. An OS call, libc or `std.fs` in the core
//! fails here.

const std = @import("std");
const zr = @import("root.zig");

const Args = struct {
    alloc: std.mem.Allocator,
    s: zr.Surface,
    t: zr.Surface,
    r: zr.Rect,
    f: zr.RectF,
    m: zr.Mask,
    p: zr.Pixel,
    x: i32,
    y: i32,
    n: u32,
    k: u16,
    v: f32,
    cp: u21,
    bytes: []u8,
    g: *zr.Region,
    h: *zr.damage.History,
    cache: *zr.shape.ShadowCache,
    out: *zr.MemoryScanout,
};

fn each(comptime impl: zr.Impl, a: *Args) void {
    zr.ops.fill(impl, a.s, a.r, a.r, a.p, .over);
    zr.ops.fill(impl, a.s, a.r, a.r, a.p, .src);
    zr.ops.blit(impl, a.s, a.x, a.y, a.t, a.r, a.r, .over);
    zr.ops.blit(impl, a.s, a.x, a.y, a.t, a.r, a.r, .src);
    zr.ops.maskBlend(impl, a.s, a.x, a.y, a.m, a.r, a.p);
    zr.shape.roundedRect(impl, a.s, a.f, a.v, a.r, a.p);
    zr.shape.roundedBorder(impl, a.s, a.f, a.v, a.v, a.r, a.p);
    if (zr.shape.shadowMask(impl, a.alloc, .{ .w = a.k, .h = a.k, .radius = a.k, .sigma = a.k })) |m| a.alloc.free(m.data) else |_| {}
    zr.scale.scaleImage(impl, a.s, a.r, a.t, a.r, a.r, .nearest, .over);
    zr.scale.scaleImage(impl, a.s, a.r, a.t, a.r, a.r, .bilinear, .src);
    _ = zr.boxdraw.draw(impl, a.s, a.x, a.y, a.cp, a.n, a.n, a.k, a.p, a.r, a.bytes);
}

export fn zraster_freestanding_check(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    each(.scalar, a);
    each(.simd, a);
    var s = zr.Surface.init(a.alloc, a.n, a.n) catch return;
    s.deinit(a.alloc);
    _ = zr.Surface.fromSlice(a.s.pixels, a.n, a.n, a.n) catch {};
    a.g.add(a.r);
    a.g.clip(a.r);
    _ = a.g.scaled(a.k).translated(a.x, a.y);
    const rep = a.h.repaint(a.g, @truncate(a.n), a.r);
    a.h.push(&rep);
    const back = a.out.acquire();
    _ = back;
    a.out.present(a.g);
    a.out.resize(a.n, a.n) catch {};
    _ = zr.boxdraw.render(a.cp, a.n, a.n, a.k, a.bytes);
    _ = zr.boxdraw.metrics(a.n, a.n, a.k);
    const c = zr.Canvas.init(a.s).clipped(a.r);
    c.fill(a.r, a.p);
    c.fillSrc(a.r, a.p);
    c.roundedRect(a.f, a.v, a.p);
    c.border(a.f, a.v, a.v, a.p);
    c.blit(a.x, a.y, a.t, a.r);
    c.mask(a.x, a.y, a.m, a.p);
    c.image(a.r, a.t, a.r, .bilinear);
    c.shadow(a.cache, a.alloc, a.r, a.k, a.k, a.x, a.y, a.p) catch {};
    _ = c.boxChar(a.x, a.y, a.cp, a.n, a.n, a.k, a.p, a.bytes);
    c.polygons(&.{&.{ .{ a.v, a.v }, .{ 1, a.v }, .{ a.v, 1 } }}, .{ .x = a.v, .y = a.v, .scale = a.v }, a.p);
    c.stroke(&.{ .{ a.v, a.v }, .{ 1, a.v } }, .{ .x = a.v, .y = a.v, .scale = a.v }, a.v, a.p);
    a.cache.deinit(a.alloc);
    _ = zr.color.over(a.p, zr.color.scale(a.p, @truncate(a.n)));
    _ = zr.color.unpremultiply(zr.color.rgba(@truncate(a.n), @truncate(a.n)));
}
