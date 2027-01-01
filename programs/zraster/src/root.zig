//! zraster: the 2D renderer for zigix's compositor and toolkit.
pub const color = @import("color.zig");
pub const geom = @import("geom.zig");
pub const surface = @import("surface.zig");
pub const ops = @import("ops.zig");
pub const shape = @import("shape.zig");
pub const scale = @import("scale.zig");
pub const region = @import("region.zig");
pub const damage = @import("damage.zig");
pub const scanout = @import("scanout.zig");
pub const boxdraw = @import("boxdraw.zig");
pub const path = @import("path.zig");
pub const canvas = @import("canvas.zig");

pub const Pixel = color.Pixel;
pub const Rect = geom.Rect;
pub const Surface = surface.Surface;
pub const Mask = ops.Mask;
pub const Impl = ops.Impl;
pub const Region = region.Region;
pub const MemoryScanout = scanout.MemoryScanout;
pub const Canvas = canvas.Canvas;
pub const RectF = shape.RectF;
test {
    _ = color;
    _ = geom;
    _ = surface;
    _ = ops;
    _ = shape;
    _ = scale;
    _ = region;
    _ = damage;
    _ = scanout;
    _ = boxdraw;
    _ = path;
    _ = canvas;
}
