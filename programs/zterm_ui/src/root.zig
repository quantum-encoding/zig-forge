//! zterm_ui: a terminal as a zui widget. zterm_plex's emulator holds the screen; this draws it,
//! and turns keys, wheel and mouse into what the program in the terminal reads. The program
//! that uses it has the pseudo-terminal and moves the bytes: `View.feed` takes what was
//! printed, `View.out` is what to send, `View.resized` says when the size changed.

pub const keys = @import("keys.zig");
pub const mouse = @import("mouse.zig");
pub const paste = @import("paste.zig");
pub const view = @import("view.zig");
pub const window = @import("window.zig");
pub const View = view.View;
pub const Window = window.Window;
pub const engine = @import("engine");

test {
    _ = keys;
    _ = mouse;
    _ = paste;
    _ = view;
    _ = window;
}
