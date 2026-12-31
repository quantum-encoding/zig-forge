//! The retained widget interface: the concept of programs/zig_tui/src/widget/widget.zig, drawn
//! in pixels. A widget embeds a `Node` (its bounds in logical pixels, focus and hover state, the
//! `Ui` it belongs to) and implements whichever of `measure`, `layout`, `paint`, `event`,
//! `children`, `focusable` and `describe` it needs; `make` fills in the rest.

const zr = @import("zraster");
const Rect = zr.Rect;
const Event = @import("event.zig").Event;
const Ui = @import("ui.zig").Ui;
const Painter = @import("painter.zig").Painter;
const View = @import("describe.zig").View;

pub const Size = struct { w: u32 = 0, h: u32 = 0 };

pub const Node = struct {
    bounds: Rect = .{},
    ui: ?*Ui = null,
    hovered: bool = false,
    focused: bool = false,
    /// Logical pixels the widget draws outside its bounds: a shadow, a focus ring.
    overflow: u16 = 0,

    /// Everything the widget may draw on: its bounds and its overflow.
    pub fn ink(n: *const Node) Rect {
        return n.bounds.inset(-@as(i32, n.overflow));
    }

    /// Mark what this widget draws for repaint: the damage a change of its own causes.
    pub fn invalidate(n: *const Node) void {
        if (n.ui) |u| u.damage(n.ink());
    }
};

pub const Widget = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        node: *const fn (*anyopaque) *Node,
        measure: *const fn (*anyopaque, *Ui) Size,
        layout: *const fn (*anyopaque, *Ui, Rect) void,
        paint: *const fn (*anyopaque, *Painter) void,
        event: *const fn (*anyopaque, *Ui, Event) bool,
        children: *const fn (*anyopaque) []const Widget,
        focusable: *const fn (*anyopaque) bool,
        describe: *const fn (*anyopaque, View) View,
    };

    pub fn node(w: Widget) *Node {
        return w.vtable.node(w.ptr);
    }
    pub fn measure(w: Widget, ui: *Ui) Size {
        return w.vtable.measure(w.ptr, ui);
    }
    pub fn layout(w: Widget, ui: *Ui, r: Rect) void {
        w.vtable.layout(w.ptr, ui, r);
    }
    pub fn paint(w: Widget, p: *Painter) void {
        w.vtable.paint(w.ptr, p);
    }
    /// True when the widget handled the event.
    pub fn event(w: Widget, ui: *Ui, ev: Event) bool {
        return w.vtable.event(w.ptr, ui, ev);
    }
    pub fn children(w: Widget) []const Widget {
        return w.vtable.children(w.ptr);
    }
    pub fn focusable(w: Widget) bool {
        return w.vtable.focusable(w.ptr);
    }
    /// Say what it is; the view for its children (`describe.zig`).
    pub fn describe(w: Widget, v: View) View {
        return w.vtable.describe(w.ptr, v);
    }
    pub fn eql(a: Widget, b: Widget) bool {
        return a.ptr == b.ptr;
    }
};

/// The `Widget` for `self`, a `T` with a `node: Node` field.
pub fn make(comptime T: type, self: *T) Widget {
    const gen = struct {
        fn cast(p: *anyopaque) *T {
            return @ptrCast(@alignCast(p));
        }
        fn node(p: *anyopaque) *Node {
            return &cast(p).node;
        }
        fn measure(p: *anyopaque, ui: *Ui) Size {
            return if (@hasDecl(T, "measure")) cast(p).measure(ui) else .{};
        }
        fn layout(p: *anyopaque, ui: *Ui, r: Rect) void {
            if (@hasDecl(T, "layout")) cast(p).layout(ui, r) else cast(p).node.bounds = r;
        }
        fn paint(p: *anyopaque, painter: *Painter) void {
            if (@hasDecl(T, "paint")) cast(p).paint(painter);
        }
        fn event(p: *anyopaque, ui: *Ui, ev: Event) bool {
            return if (@hasDecl(T, "event")) cast(p).event(ui, ev) else false;
        }
        fn children(p: *anyopaque) []const Widget {
            return if (@hasDecl(T, "children")) cast(p).children() else &.{};
        }
        fn focusable(p: *anyopaque) bool {
            return if (@hasDecl(T, "focusable")) cast(p).focusable() else false;
        }
        fn describe(p: *anyopaque, v: View) View {
            return if (@hasDecl(T, "describe")) cast(p).describe(v) else v;
        }
        const vtable = Widget.VTable{
            .node = node,
            .measure = measure,
            .layout = layout,
            .paint = paint,
            .event = event,
            .children = children,
            .focusable = focusable,
            .describe = describe,
        };
    };
    return .{ .ptr = self, .vtable = &gen.vtable };
}

/// A callback with a context pointer.
pub const Callback = struct {
    ctx: ?*anyopaque = null,
    f: *const fn (?*anyopaque, *Ui, usize) void,

    pub fn call(c: Callback, ui: *Ui, arg: usize) void {
        c.f(c.ctx, ui, arg);
    }
};
