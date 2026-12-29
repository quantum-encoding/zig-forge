//! See README.md.

pub const proc = @import("proc.zig");
pub const sample = @import("sample.zig");
pub const table = @import("table.zig");
pub const window = @import("window.zig");
pub const Window = window.Window;
pub const plot = @import("plot.zig");
pub const history = @import("history.zig");
pub const view = @import("view.zig");
pub const tabs = @import("tabs.zig");
/// For zui.Theme.parse.
pub const light_theme = @embedFile("light.toml");

test {
    _ = plot;
    _ = history;
}
