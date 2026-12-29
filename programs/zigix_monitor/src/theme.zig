//! Of the 256 colours that every terminal has, and otherwise the terminal's own: so it is dark on a
//! dark one and light on a light one. Text has no colour of its own; curves have the window's two,
//! which those who see red and green alike can tell apart.

const tui = @import("zig_tui");
const Color = tui.Color;
const Style = tui.Style;

pub const first = Color.from256(68);
pub const second = Color.from256(208);

pub const text = Style{};
pub const strong = Style{ .attrs = .{ .bold = true } };
pub const faint = Style{ .fg = Color.from256(245) };
pub const chosen = Style{ .attrs = .{ .reverse = true } };
