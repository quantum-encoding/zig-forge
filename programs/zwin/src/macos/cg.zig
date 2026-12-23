//! CoreGraphics, CoreFoundation and IOSurface: the C functions the window needs.

pub const Point = extern struct { x: f64, y: f64 };
pub const Size = extern struct { width: f64, height: f64 };
pub const Rect = extern struct { origin: Point, size: Size };

pub fn rect(x: f64, y: f64, w: f64, h: f64) Rect {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

pub extern "c" fn CFRelease(o: *anyopaque) void;

pub extern "c" const kCGColorSpaceSRGB: *anyopaque;
pub extern "c" fn CGColorSpaceCreateWithName(name: *anyopaque) ?*anyopaque;
pub extern "c" fn CGColorSpaceCopyPropertyList(space: *anyopaque) ?*anyopaque;

pub const IOSurface = *anyopaque;
pub extern "c" fn IOSurfaceCreate(properties: *anyopaque) ?IOSurface;
pub extern "c" fn IOSurfaceLock(s: IOSurface, options: u32, seed: ?*u32) i32;
pub extern "c" fn IOSurfaceUnlock(s: IOSurface, options: u32, seed: ?*u32) i32;
pub extern "c" fn IOSurfaceGetBaseAddress(s: IOSurface) [*]align(16) u8;
pub extern "c" fn IOSurfaceGetBytesPerRow(s: IOSurface) usize;
pub extern "c" fn IOSurfaceIsInUse(s: IOSurface) bool;
pub extern "c" fn IOSurfaceSetValue(s: IOSurface, key: *anyopaque, value: *anyopaque) void;
pub extern "c" const kIOSurfaceWidth: *anyopaque;
pub extern "c" const kIOSurfaceHeight: *anyopaque;
pub extern "c" const kIOSurfaceBytesPerElement: *anyopaque;
pub extern "c" const kIOSurfacePixelFormat: *anyopaque;
pub extern "c" const kIOSurfaceColorSpace: *anyopaque;
