//! zfiles_ui: a file browser as a window. It shows folders, asks, and says what is to be done; the
//! program that uses it reads folders and has a process of its own for the doing (`jobs`).

pub const names = @import("names.zig");
pub const trash = @import("trash.zig");
pub const jobs = @import("jobs.zig");
pub const rows = @import("rows.zig");
pub const address = @import("address.zig");
pub const reader = @import("reader.zig");
pub const window = @import("window.zig");
pub const Window = window.Window;
