//! zwin: a window for a Zig program. See `window.zig` for the interface, README.md for an
//! example.

const std = @import("std");
const builtin = @import("builtin");
const window = @import("window.zig");
pub const event = @import("event.zig");
pub const headless = @import("headless.zig");
pub const png = @import("png.zig");
pub const pad = @import("pad.zig");
pub const metal = @import("macos/metal.zig");
pub const objc = @import("macos/objc.zig");

pub const Window = window.Window;
pub const App = window.App;
pub const Options = window.Options;
pub const Frame = window.Frame;
pub const Cursor = window.Cursor;
pub const Graphics = window.Graphics;
pub const Event = event.Event;
pub const Key = event.Key;
pub const Mods = event.Mods;
pub const sym = event.sym;

/// Open a window and serve `app` until it calls `Window.close` or returns an error. Call it
/// from the main thread; one window at a time.
pub fn run(gpa: std.mem.Allocator, options: Options, app: App) !void {
    if (builtin.os.tag != .macos) return error.Unsupported;
    return @import("macos/cocoa.zig").run(gpa, options, app);
}

test {
    _ = window;
    _ = event;
    _ = headless;
    _ = png;
    _ = pad;
    if (builtin.os.tag == .macos) {
        _ = objc;
        _ = metal;
        _ = @import("macos/cocoa.zig");
    }
}
