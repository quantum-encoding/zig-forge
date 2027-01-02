//! zedit_ui: a text editor as a window, over zedit's text, undo, search and way of saving. It makes
//! no system calls: the program that uses it gives it files (`file.Env`) and the rest (`window.Host`).

pub const lines = @import("lines.zig");
pub const area = @import("area.zig");
pub const view = @import("view.zig");
pub const file = @import("file.zig");
pub const window = @import("window.zig");
pub const Window = window.Window;
