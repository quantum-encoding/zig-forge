//! zui: the pixel toolkit for zigix apps.
pub const event = @import("event.zig");
pub const layout = @import("layout.zig");
pub const edit = @import("edit.zig");
pub const theme = @import("theme.zig");
pub const widget = @import("widget.zig");
pub const painter = @import("painter.zig");
pub const ui = @import("ui.zig");
pub const widgets = @import("widgets.zig");
pub const elements = @import("elements.zig");
pub const describe = @import("describe.zig");
pub const icons = @import("icons.zig");

pub const Event = event.Event;
pub const Theme = theme.Theme;
pub const Widget = widget.Widget;
pub const Node = widget.Node;
pub const Ui = ui.Ui;
pub const Painter = painter.Painter;
pub const Icon = icons.Icon;

test {
    _ = event;
    _ = layout;
    _ = edit;
    _ = theme;
    _ = ui;
    _ = widgets;
    _ = elements;
    _ = describe;
    _ = icons;
}
