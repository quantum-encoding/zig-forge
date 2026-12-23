//! The interface between a program and the place its window is shown. A program is an `App`: it
//! is told of events and asked to draw. A backend owns the loop and the pixels. `macos/cocoa.zig`
//! shows a window, `headless.zig` plays a script and keeps the frames; a zwp client for zigix
//! needs the same nine functions.
//!
//! Everything except `Window.wake` happens on the thread that called `run`.

const std = @import("std");
const zr = @import("zraster");
const Event = @import("event.zig").Event;
const metal = @import("macos/metal.zig");

pub const Graphics = enum {
    /// Draw into `Frame.surface`.
    cpu,
    /// Draw into `Frame.metal` with the GPU.
    metal,
};

pub const Options = struct {
    title: []const u8 = "zwin",
    /// Logical pixels.
    width: u32 = 1024,
    height: u32 = 720,
    min_width: u32 = 160,
    min_height: u32 = 120,
    /// Frame pixels for each screen pixel along an axis. Below 1 the frame is smaller than the
    /// window and the system stretches it smoothly.
    render_scale: f32 = 1,
    graphics: Graphics = .cpu,
    /// Show the window without taking the keyboard or a place in the Dock, and print its window
    /// number, for screenshots.
    background: bool = false,
};

pub const Frame = struct {
    /// Premultiplied ARGB. It still holds the previous frame unless `fresh`. No pixels when the
    /// graphics are `.metal`.
    surface: zr.Surface,
    metal: ?metal.Target = null,
    /// Frame pixels for each logical pixel.
    scale: f32,
    /// Since the window opened. Headless frames are exactly 1/60 s apart.
    time_ns: u64,
    index: u64,
    /// Nothing drawn before is in the surface: the first frame, or the size changed.
    fresh: bool,

    pub fn seconds(f: Frame) f32 {
        return @floatCast(@as(f64, @floatFromInt(f.time_ns)) / 1e9);
    }
};

pub const Cursor = enum { arrow, text, hand, crosshair, grab, grabbing, resize_h, resize_v, hidden };

pub const Window = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        requestFrame: *const fn (*anyopaque) void,
        damage: *const fn (*anyopaque, zr.Rect) void,
        close: *const fn (*anyopaque) void,
        wake: *const fn (*anyopaque) void,
        setTitle: *const fn (*anyopaque, []const u8) void,
        setCursor: *const fn (*anyopaque, Cursor) void,
        setRenderScale: *const fn (*anyopaque, f32) void,
        readClipboard: *const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!?[]u8,
        writeClipboard: *const fn (*anyopaque, []const u8) void,
        /// A backend that cannot tell leaves this out and counts as light.
        isDark: *const fn (*anyopaque) bool = neverDark,
    };

    fn neverDark(_: *anyopaque) bool {
        return false;
    }

    /// Ask for one `draw`, at the display's next refresh. An animation asks again in each draw;
    /// a program that does not ask uses no time.
    pub fn requestFrame(w: Window) void {
        w.vtable.requestFrame(w.ptr);
    }
    /// During `draw`: only this rectangle (frame pixels) differs from the last frame. Several
    /// calls add up; without any the whole frame is shown.
    pub fn damage(w: Window, r: zr.Rect) void {
        w.vtable.damage(w.ptr, r);
    }
    /// End `run` after the current callback.
    pub fn close(w: Window) void {
        w.vtable.close(w.ptr);
    }
    /// Deliver a `.wake` event on the window's thread. Safe from any thread while `run` runs.
    pub fn wake(w: Window) void {
        w.vtable.wake(w.ptr);
    }
    /// Whether the system asks for dark windows, as the title bar shows. When that changes a
    /// frame is drawn, so a program that asks in `draw` keeps up.
    pub fn isDark(w: Window) bool {
        return w.vtable.isDark(w.ptr);
    }
    pub fn setTitle(w: Window, title: []const u8) void {
        w.vtable.setTitle(w.ptr, title);
    }
    pub fn setCursor(w: Window, c: Cursor) void {
        w.vtable.setCursor(w.ptr, c);
    }
    /// See `Options.render_scale`. The next frame is `fresh`; no `.resize` event is sent.
    pub fn setRenderScale(w: Window, s: f32) void {
        w.vtable.setRenderScale(w.ptr, s);
    }
    /// The clipboard's text as UTF-8, owned by the caller; null when it holds none.
    pub fn readClipboard(w: Window, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        return w.vtable.readClipboard(w.ptr, allocator);
    }
    pub fn writeClipboard(w: Window, text: []const u8) void {
        w.vtable.writeClipboard(w.ptr, text);
    }
};

/// The program. An error from either function ends `run`, which returns it.
pub const App = struct {
    ptr: *anyopaque,
    eventFn: *const fn (*anyopaque, Window, Event) anyerror!void,
    drawFn: *const fn (*anyopaque, Window, Frame) anyerror!void,

    /// From a pointer to a struct with `event(*T, Window, Event) !void` and
    /// `draw(*T, Window, Frame) !void`.
    pub fn from(p: anytype) App {
        const T = @typeInfo(@TypeOf(p)).pointer.child;
        const thunk = struct {
            fn event(ptr: *anyopaque, w: Window, e: Event) anyerror!void {
                const self: *T = @ptrCast(@alignCast(ptr));
                return self.event(w, e);
            }
            fn draw(ptr: *anyopaque, w: Window, f: Frame) anyerror!void {
                const self: *T = @ptrCast(@alignCast(ptr));
                return self.draw(w, f);
            }
        };
        return .{ .ptr = p, .eventFn = thunk.event, .drawFn = thunk.draw };
    }

    pub fn event(a: App, w: Window, e: Event) anyerror!void {
        return a.eventFn(a.ptr, w, e);
    }
    pub fn draw(a: App, w: Window, f: Frame) anyerror!void {
        return a.drawFn(a.ptr, w, f);
    }
};

/// The frame's size in pixels for a content size. Never zero, never above `Surface.max_dim`.
pub fn pixelSize(width: f32, height: f32, scale: f32) struct { w: u32, h: u32 } {
    const max: f32 = @floatFromInt(zr.Surface.max_dim);
    return .{
        .w = @intFromFloat(std.math.clamp(@round(width * scale), 1, max)),
        .h = @intFromFloat(std.math.clamp(@round(height * scale), 1, max)),
    };
}

test "pixelSize rounds and stays in range" {
    const t = std.testing;
    const a = pixelSize(100.5, 80, 2);
    try t.expect(a.w == 201 and a.h == 160);
    const b = pixelSize(0, 1e9, 2);
    try t.expect(b.w == 1 and b.h == zr.Surface.max_dim);
}
