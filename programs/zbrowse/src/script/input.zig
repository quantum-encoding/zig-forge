//! What the user does, as events, and what the browser does by itself when no listener objects.
//! UI Events, Pointer Events, HTML §6.6 (focus) and §6.4.

const std = @import("std");
const dom = @import("../html/dom.zig");
const url_mod = @import("../url.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const host = @import("host.zig");
const html = @import("html.zig");
const node = @import("node.zig");
const shadow = @import("shadow.zig");
const reflect = @import("reflect.zig");
const window = @import("window.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Error = bind.Error;
const NodeId = dom.NodeId;
const Document = dom.Document;
const none = dom.none;

/// What outlasts one input.
pub const State = struct {
    at: [2]f32 = .{ 0, 0 },
    /// The last thing the user did was press a key, or nothing yet.
    keys: bool = true,
    /// Buttons that are down, as in `MouseEvent.buttons`.
    buttons: u8 = 0,
    /// Where the main button went down.
    pressed: dom.Ref = .{},
    /// A key that went down on a button, which its release will press.
    armed: dom.Ref = .{},
    /// Where the Tab key goes on from when nothing has the focus.
    start: dom.Ref = .{},
    /// Elements with `autofocus`, in the order in which they came into the document. The last mention
    /// of one counts.
    hopefuls: std.ArrayList(dom.Ref) = .empty,
    /// Whether one got the focus, or none can any more.
    settled: bool = false,
    /// The value of the focused field when it got the focus, or after the last `change`. Owned.
    before: ?[]u8 = null,
    /// `World.version` when `loseFocus` last looked.
    looked: ?u64 = null,

    pub fn deinit(s: *State, w: *World) void {
        if (s.before) |b| w.a.free(b);
        s.hopefuls.deinit(w.a);
    }
};

/// True when the page dealt with it: a listener called `preventDefault`, or something in the page
/// answers to it by itself.
pub fn give(w: *World, i: host.Input) Error!bool {
    const s = &w.input;
    switch (i) {
        .move => |m| {
            s.at = .{ m.x, m.y };
            const t = try hover(w, m.mods);
            if (t == none) return false;
            const p = try pointer(w, "pointermove", t, .{ .button = -1, .mods = m.mods });
            const q = try pointer(w, "mousemove", t, .{ .mods = m.mods });
            return !p or !q;
        },
        .press => |b| {
            s.keys = false;
            s.at = .{ b.x, b.y };
            return press(w, try hover(w, b.mods), b.button, b.clicks, b.mods);
        },
        .release => |b| {
            s.at = .{ b.x, b.y };
            return release(w, try hover(w, b.mods), b.button, b.clicks, b.mods);
        },
        .key_down => |k| {
            s.keys = true;
            return keyDown(w, k);
        },
        .key_up => |k| {
            const t = keyTarget(w);
            const armed = w.doc.deref(s.armed);
            s.armed = .{};
            if (armed != none) {
                w.doc.active_too = .{};
                w.version += 1;
            }
            if (t != none) _ = try w.pin(t);
            const ok = try key(w, "keyup", t, .{ .key = k.key, .code = k.code, .mods = k.mods });
            if (armed != none and armed == t and ok) try click(w, t, .{});
            return !ok or armed != none;
        },
        .text => |x| {
            const t = w.doc.deref(w.doc.focus);
            if (t == none or !takesText(w.doc, t)) return false;
            try insert(w, t, x, "insertText");
            return true;
        },
        .pick => |n| {
            const t = w.doc.deref(w.doc.focus);
            if (t == none or !w.doc.isHtml(t, .select)) return false;
            try pick(w, t, n);
            return true;
        },
        .scroll => |p| {
            if (w.scroll[0] == p.x and w.scroll[1] == p.y) return false;
            w.scroll = .{ p.x, p.y };
            w.scrolled = true;
            return false;
        },
        .wheel => |k| {
            s.at = .{ k.x, k.y };
            return wheel(w, try hover(w, k.mods), k.dx, k.dy, k.mods);
        },
        .go => |by| {
            try window.traverse(w, by, false);
            return true;
        },
    }
}

// ---- the mouse ------------------------------------------------------------------------------------------

const Mouse = struct { button: i32 = 0, clicks: u32 = 0, mods: host.Modifiers = .{}, related: NodeId = none, bubbles: bool = true, plain: bool = false, by_script: bool = false };

/// Send a mouse or pointer event. False when a listener called `preventDefault`.
fn pointer(w: *World, kind: []const u8, to: NodeId, m: Mouse) Error!bool {
    // A button that is off hears nothing of the mouse.
    const off = forms.isDisabled(w.doc, to);
    try w.worked();
    if (off and !std.mem.startsWith(u8, kind, "pointer")) return true;
    const marked = w.rt.heap.mark();
    defer w.rt.heap.release(marked);
    const init: events.Init = .{ .bubbles = m.bubbles, .cancelable = m.bubbles, .composed = true };
    const like_pointer = std.mem.startsWith(u8, kind, "pointer") or std.mem.endsWith(u8, kind, "click") or std.mem.eql(u8, kind, "contextmenu");
    const e = if (like_pointer) try events.create(w, .PointerEvent, kind, init) else try events.create(w, .MouseEvent, kind, init);
    if (m.by_script) e.trusted = false;
    const x = w.input.at;
    for ([_]Value{ bind.number(x[0]), bind.number(x[1]) }, 0..) |v, i| if (i == 0) {
        e.set(.MouseEvent, "clientX", v);
        e.set(.MouseEvent, "screenX", v);
    } else {
        e.set(.MouseEvent, "clientY", v);
        e.set(.MouseEvent, "screenY", v);
    };
    e.set(.MouseEvent, "button", bind.number(m.button));
    e.set(.MouseEvent, "buttons", bind.number(w.input.buttons));
    e.set(.MouseEvent, "detail", bind.number(m.clicks));
    e.set(.MouseEvent, "which", bind.number(m.button + 1));
    if (m.related != none) e.set(.MouseEvent, "relatedTarget", try w.value(m.related));
    setModifiers(e, m.mods);
    e.set(.UIEvent, "view", .{ .object = w.rt.realm.global_this });
    if (like_pointer) {
        e.set(.PointerEvent, "pointerId", bind.number(1));
        e.set(.PointerEvent, "width", bind.number(1));
        e.set(.PointerEvent, "height", bind.number(1));
        e.set(.PointerEvent, "pressure", bind.number(@as(f64, if (w.input.buttons != 0) 0.5 else 0)));
        e.set(.PointerEvent, "pointerType", try bind.name_(w.rt, "mouse"));
        e.set(.PointerEvent, "isPrimary", .{ .bool = true });
    }
    return events.dispatch(w, e, (try w.wrap(to)).base.object);
}

fn wheel(w: *World, to: NodeId, dx: f32, dy: f32, mods: host.Modifiers) Error!bool {
    if (to == none) return false;
    const d = w.doc;
    {
        const marked = w.rt.heap.mark();
        defer w.rt.heap.release(marked);
        const e = try events.create(w, .WheelEvent, "wheel", .{ .bubbles = true, .cancelable = true, .composed = true });
        e.cancelable = try events.mayCancel(w, e, to);
        const at = w.input.at;
        inline for (.{ "clientX", "screenX", "clientY", "screenY" }, 0..) |n, i| e.set(.MouseEvent, n, bind.number(at[i / 2]));
        e.set(.MouseEvent, "buttons", bind.number(w.input.buttons));
        setModifiers(e, mods);
        e.set(.UIEvent, "view", .{ .object = w.rt.realm.global_this });
        e.set(.WheelEvent, "deltaX", bind.number(dx));
        e.set(.WheelEvent, "deltaY", bind.number(dy));
        if (!try events.dispatch(w, e, (try w.wrap(to)).base.object)) return true;
    }
    const v = w.view orelse return false;
    var up = if (d.isConnected(to)) to else none;
    while (up != none and d.get(up).kind == .element) : (up = shadow.above(d, up)) {
        try w.rt.tick(1);
        const s = try v.styleOf(up) orelse continue;
        const by = [2]f32{ if (s.overflow_x == .hidden) 0 else dx, if (s.overflow_y == .hidden) 0 else dy };
        if (up == element.rootOf(d, Document.root) and by[0] == 0 and by[1] == 0) return true;
        const a = (try v.areaOf(up) orelse continue).*;
        try v.scrollBox(up, a.at[0] + by[0], a.at[1] + by[1]);
        if (!std.meta.eql(a.at, (try v.areaOf(up) orelse continue).at)) return true;
    }
    try geometry.scrollTo(w, w.scroll[0] + dx, w.scroll[1] + dy);
    return true;
}

fn setModifiers(e: *events.Event, m: host.Modifiers) void {
    e.set(.UIEvent, "shiftKey", bind.boolean(m.shift));
    e.set(.UIEvent, "ctrlKey", bind.boolean(m.ctrl));
    e.set(.UIEvent, "altKey", bind.boolean(m.alt));
    e.set(.UIEvent, "metaKey", bind.boolean(m.meta));
}

/// Find what is under the mouse and tell the page of the change. The element is pinned for the
/// length of the task.
fn hover(w: *World, mods: host.Modifiers) Error!NodeId {
    const d = w.doc;
    const v = w.view orelse return none;
    const to = try v.elementAt(w.input.at[0], w.input.at[1]);
    if (to != none) _ = try w.pin(to);
    const from = d.deref(d.hover);
    if (from == to) return to;
    if (from != none) _ = try w.pin(from);
    d.hover = d.ref(to);
    w.version += 1;
    const names = [2][4][]const u8{ .{ "pointerout", "pointerleave", "pointerover", "pointerenter" }, .{ "mouseout", "mouseleave", "mouseover", "mouseenter" } };
    var chain: std.ArrayList(NodeId) = .empty;
    defer chain.deinit(w.a);
    for (names) |n| {
        if (from != none and d.isConnected(from)) {
            _ = try pointer(w, n[0], from, .{ .related = to, .mods = mods });
            chain.clearRetainingCapacity();
            var at = from;
            while (at != none and d.get(at).kind == .element) : ({ d.walked(); at = shadow.above(d, at); }) {
                try w.worked();
                if (to == none or !shadow.within(d, to, at)) try chain.append(w.a, try w.pin(at));
            }
            for (chain.items) |x| _ = try pointer(w, n[1], x, .{ .related = to, .mods = mods, .bubbles = false });
        }
        if (to != none and d.isConnected(to)) {
            _ = try pointer(w, n[2], to, .{ .related = from, .mods = mods });
            chain.clearRetainingCapacity();
            var at = to;
            while (at != none and d.get(at).kind == .element) : ({ d.walked(); at = shadow.above(d, at); }) {
                try w.worked();
                if (from == none or !shadow.within(d, from, at)) try chain.append(w.a, try w.pin(at));
            }
            var i = chain.items.len;
            while (i > 0) {
                i -= 1;
                _ = try pointer(w, n[3], chain.items[i], .{ .related = from, .mods = mods, .bubbles = false });
            }
        }
    }
    return to;
}

/// `buttons` counts the right button before the middle one.
fn bitOf(button: u8) u8 {
    return switch (button) {
        0 => 1,
        1 => 4,
        2 => 2,
        else => 8,
    };
}

fn press(w: *World, to: NodeId, button: u8, clicks: u32, mods: host.Modifiers) Error!bool {
    if (to == none) return false;
    const d = w.doc;
    w.input.buttons |= bitOf(button);
    if (button == 0) {
        w.input.pressed = d.ref(to);
        d.active = d.ref(to);
        const too = labelled(d, to);
        d.active_too = if (too != none) d.ref(too) else .{};
        w.version += 1;
    }
    const m: Mouse = .{ .button = button, .clicks = clicks, .mods = mods };
    const wants = try pointer(w, "pointerdown", to, m);
    const ok = !wants or try pointer(w, "mousedown", to, m);
    if (button == 2) {
        const free = try pointer(w, "contextmenu", to, m);
        return !ok or !free;
    }
    if (!ok) return true;
    if (button != 0) return false;
    w.input.start = d.ref(to);
    var at = to;
    while (at != none) : (try w.worked()) {
        if (isFocusable(d, at)) break;
        if (delegates(d, at)) {
            if (try holdsFocus(w, at)) return true;
            const inner = try focusTarget(w, at);
            if (inner != none) {
                at = inner;
                break;
            }
        }
        at = shadow.above(d, at);
    }
    if (at == none) if (labelled(d, to) != none) return false;
    if (at != none) _ = try w.pin(at);
    try focus(w, at);
    if (at != none and d.isConnected(at) and forms.isEditable(d, at)) try forms.enter(w, at, false);
    return at != none;
}

fn release(w: *World, to: NodeId, button: u8, clicks: u32, mods: host.Modifiers) Error!bool {
    const d = w.doc;
    w.input.buttons &= ~bitOf(button);
    const from = d.deref(w.input.pressed);
    if (button == 0) {
        w.input.pressed = .{};
        if (d.active.id != none) {
            d.active = .{};
            d.active_too = .{};
            w.version += 1;
        }
    }
    if (to == none) return false;
    if (from != none) _ = try w.pin(from);
    const m: Mouse = .{ .button = button, .clicks = clicks, .mods = mods };
    var ok = try pointer(w, "pointerup", to, m);
    ok = try pointer(w, "mouseup", to, m) and ok;
    if (button != 0) {
        if (button != 2) _ = try pointer(w, "auxclick", to, m);
        return !ok;
    }
    // A click goes to what holds both the place of the press and that of the release.
    if (from == none or !d.isConnected(from)) return !ok;
    var at = from;
    while (at != none and !shadow.within(d, to, at)) : (try w.worked()) at = shadow.above(d, at);
    if (at == none or d.get(at).kind != .element) return !ok;
    _ = try w.pin(at);
    const answers = activator(d, at) != none;
    const free = try pointer(w, "click", at, m);
    if (clicks == 2 and d.isConnected(at)) _ = try pointer(w, "dblclick", at, m);
    return !ok or !free or answers;
}

/// A click the user did not make with the mouse.
pub fn click(w: *World, id: NodeId, mods: host.Modifiers) Error!void {
    return clickAs(w, id, .{ .mods = mods });
}

/// `element.click()`.
pub fn clickByScript(w: *World, id: NodeId) Error!void {
    return clickAs(w, id, .{ .by_script = true });
}

fn clickAs(w: *World, id: NodeId, m: Mouse) Error!void {
    if (forms.isDisabled(w.doc, id)) return;
    const at = w.input.at;
    w.input.at = .{ 0, 0 };
    defer w.input.at = at;
    _ = try pointer(w, "click", id, m);
}

// ---- focus ------------------------------------------------------------------------------------------------

/// Whether `id` gives the focus on to something in its shadow tree and never has it itself.
fn delegates(d: *const Document, id: NodeId) bool {
    if (d.shadows.count() == 0) return false;
    return if (d.shadows.get(id)) |s| s.delegates_focus else false;
}

pub fn isFocusable(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    if (n.kind != .element or delegates(d, id)) return false;
    if (d.attr(id, "tabindex")) |t| if (reflect.integer(t) != null and !forms.isDisabled(d, id)) return true;
    if (n.ns != .html) return false;
    return switch (n.tag) {
        .a, .area => d.attr(id, "href") != null,
        .button, .select, .textarea => !forms.isDisabled(d, id),
        .input => !forms.isDisabled(d, id) and forms.InputType.of(d, id) != .hidden,
        .summary => d.isHtml(n.parent, .details),
        else => false,
    };
}

fn focusEvent(w: *World, kind: []const u8, to: NodeId, related: NodeId, bubbles: bool) Error!void {
    if (to == none or !w.doc.isConnected(to)) return;
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    const e = try events.create(w, .FocusEvent, kind, .{ .bubbles = bubbles, .composed = true });
    if (related != none) e.set(.FocusEvent, "relatedTarget", try w.value(related));
    e.set(.UIEvent, "view", .{ .object = w.rt.realm.global_this });
    _ = try events.dispatch(w, e, (try w.wrap(to)).base.object);
}

/// Move the focus to `to`, or away from everything with `none`.
pub fn focus(w: *World, to: NodeId) Error!void {
    const d = w.doc;
    const from = d.deref(d.focus);
    if (from == to) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    if (from != none) _ = try w.pin(from);
    if (to != none) _ = try w.pin(to);
    if (from != none) try commit(w, from);
    d.focus = .{};
    d.focus_visible = false;
    if (w.input.armed.id != none) d.active_too = .{};
    w.input.armed = .{};
    w.version += 1;
    try focusEvent(w, "blur", from, to, false);
    try focusEvent(w, "focusout", from, to, true);
    // A listener may have put the focus elsewhere, or taken the element out.
    if (d.deref(d.focus) != none or to == none or !d.isConnected(to)) return;
    d.focus = d.ref(to);
    w.input.start = d.focus;
    d.focus_visible = w.input.keys or forms.isEditable(d, to);
    w.version += 1;
    try remember(w, to);
    try focusEvent(w, "focus", to, from, false);
    if (d.deref(d.focus) != to) return;
    try focusEvent(w, "focusin", to, from, true);
}

/// HTML, "focus fixup": what cannot have the focus any more gives it up when the page is drawn.
pub fn loseFocus(w: *World) Error!void {
    const id = w.doc.deref(w.doc.focus);
    if (id == none) return;
    const v = w.view orelse return;
    _ = try v.fresh();
    w.input.looked = w.version;
    if (!isFocusable(w.doc, id) or !isShown(w, v, id)) try focus(w, none);
}

/// The nodes from `first` to `last` were put in the tree.
pub fn arrived(w: *World, first: NodeId, last: NodeId) Error!void {
    const d = w.doc;
    if (w.input.settled or !d.isConnected(first)) return;
    var top = first;
    while (top != none) : (top = if (top == last) none else d.get(top).next) {
        var x = top;
        while (x != none) : (x = d.nextInAll(x, top)) {
            try w.rt.tick(1);
            try hopes(w, x);
        }
    }
}

/// HTML, "when an element with the autofocus attribute specified is inserted into a document".
pub fn hopes(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    if (w.input.settled or d.get(id).kind != .element or d.attr(id, "autofocus") == null or !d.isConnected(id)) return;
    try w.input.hopefuls.append(w.a, d.ref(id));
}

pub fn wantsFrame(w: *const World) bool {
    const v = w.view orelse return false;
    // What has the focus may be hidden by the last change: see `loseFocus`.
    // A script that read a size since then had it laid out already.
    if ((v.scanned != w.version or w.input.looked != w.version) and w.doc.deref(w.doc.focus) != none) return true;
    return w.input.hopefuls.items.len > 0 and (v.scanned != w.version or v.awaited == 0);
}

/// HTML, "flush autofocus candidates".
pub fn autofocus(w: *World) Error!void {
    const s = &w.input;
    if (s.hopefuls.items.len == 0) return;
    const v = w.view orelse return;
    if (try v.awaitsSheets()) return;
    const d = w.doc;
    var list = s.hopefuls;
    s.hopefuls = .empty;
    defer list.deinit(w.a);
    s.settled = true;
    if (d.deref(d.focus) != none) return;
    if (w.page_url.fragment) |f| {
        const p = try v.fresh();
        if (p.named(try url_mod.percentDecode(p.view.allocator(), f)) != none) return;
    }
    var last: std.AutoHashMapUnmanaged(dom.Ref, usize) = .empty;
    defer last.deinit(w.a);
    for (list.items, 0..) |r, i| try last.put(w.a, r, i);
    for (list.items, 0..) |r, i| {
        try w.rt.tick(1);
        const id = d.deref(r);
        if (last.get(r).? != i or id == none or d.isHtml(id, .label) and !isFocusable(d, id)) continue;
        const to = try focusTarget(w, id);
        if (to == none) continue;
        try focus(w, to);
        return geometry.reveal(w, to);
    }
    // Those that come later still can.
    s.settled = false;
}

/// What `focus()` on `id` gives the focus to: of a label that cannot have it, its control.
pub fn focusTarget(w: *World, id: NodeId) Error!NodeId {
    const d = w.doc;
    if (!d.isConnected(id)) return none;
    const v = w.view orelse return if (isFocusable(d, id)) id else none;
    _ = try v.fresh();
    if (isFocusable(d, id) and isShown(w, v, id)) return id;
    if (delegates(d, id)) return if (try holdsFocus(w, id)) none else delegate(w, v, id);
    if (!d.isHtml(id, .label)) return none;
    const to = forms.controlOf(d, id);
    if (to == none) return none;
    if (delegates(d, to)) return if (try holdsFocus(w, to)) none else delegate(w, v, to);
    return if (isFocusable(d, to) and v.wasRendered(to)) to else none;
}

/// Whether the focus is on `id` or anywhere in it, shadow trees included.
fn holdsFocus(w: *World, id: NodeId) Error!bool {
    var x = w.doc.deref(w.doc.focus);
    while (x != none) : (x = w.doc.parentOrHost(x)) {
        try w.rt.tick(1);
        if (x == id) return true;
    }
    return false;
}

/// HTML, "focus delegate": what in the shadow tree of `at` takes the focus, first what has `autofocus`.
fn delegate(w: *World, v: anytype, at: NodeId) Error!NodeId {
    try w.rt.checkStack();
    const d = w.doc;
    const root = d.shadowOf(at);
    for ([_]bool{ true, false }) |marked| {
        var x = d.nextInTree(root, root);
        while (x != none) : (x = d.nextInTree(x, root)) {
            try w.rt.tick(1);
            if (d.get(x).kind != .element or marked and d.attr(x, "autofocus") == null) continue;
            if (delegates(d, x)) {
                const to = try delegate(w, v, x);
                if (to != none) return to;
            } else if (isFocusable(d, x) and isShown(w, v, x)) return x;
        }
    }
    return none;
}

/// `blur()`: a host that gave the focus on takes it away from what has it in its shadow tree.
pub fn blur(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    const now = d.deref(d.focus);
    if (now == none) return;
    if (now == id or delegates(d, id) and try holdsFocus(w, d.shadowOf(id))) try focus(w, none);
}

fn remember(w: *World, id: NodeId) Error!void {
    if (w.input.before) |b| w.a.free(b);
    w.input.before = null;
    if (forms.isEditable(w.doc, id)) w.input.before = try forms.typedOf(w, id);
}

/// `change`, if what was typed since the field got the focus made a difference.
fn commit(w: *World, id: NodeId) Error!void {
    const was = w.input.before orelse return;
    if (!forms.isEditable(w.doc, id) or !w.input_typed) return;
    const is = try forms.typedOf(w, id);
    defer w.a.free(is);
    w.input_typed = false;
    if (std.mem.eql(u8, was, is)) return;
    try remember(w, id);
    try simple(w, "change", id);
}

fn simple(w: *World, kind: []const u8, id: NodeId) Error!void {
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    const e = try events.create(w, .Event, kind, .{ .bubbles = true, .composed = std.mem.eql(u8, kind, "input") });
    _ = try events.dispatch(w, e, (try w.wrap(id)).base.object);
}

const Stop = struct {
    id: NodeId,
    /// False for where the search starts, when that cannot have the focus itself.
    real: bool,
};

/// The places the Tab key goes to, in its order. A shadow tree and what a slot shows are ordered
/// among themselves and come where their element comes (HTML, "sequential focus navigation").
const Tabs = struct {
    w: *World,
    v: *@import("view.zig").View,
    flat: *const @import("../html/flat.zig").Flat,
    start: NodeId,
    back: bool,
    out: std.ArrayList(Stop) = .empty,

    const Entry = struct { id: NodeId, n: i32, owner: bool, holds: bool };

    fn isOwner(t: *const Tabs, id: NodeId) bool {
        const d = t.w.doc;
        return d.shadowOf(id) != none or t.flat.active and d.isHtml(id, .slot);
    }

    /// The next in the order of the tree under `top`, without what belongs to another owner.
    fn next(t: *Tabs, id: NodeId, top: NodeId) NodeId {
        const inner = if (id != top and t.isOwner(id)) none else t.flat.first(id);
        if (inner != none) return inner;
        var x = id;
        while (x != top and x != none) : ({ t.w.doc.walked(); x = t.flat.parent(x); }) {
            const n = t.flat.next(x);
            if (n != none) return n;
        }
        return none;
    }

    fn holds(t: *Tabs, id: NodeId) Error!bool {
        var x = t.start;
        while (x != none) : (x = t.flat.parent(x)) {
            try t.w.rt.tick(1);
            if (x == id) return true;
        }
        return false;
    }

    fn scope(t: *Tabs, top: NodeId) Error!void {
        const w = t.w;
        const d = w.doc;
        try w.rt.checkStack();
        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(w.a);
        // Where the search starts, when that is no stop: beside its neighbour in the tree.
        var loose: ?Entry = null;
        var near: ?NodeId = null;
        var x = t.next(top, top);
        while (x != none) : (x = t.next(x, top)) {
            try w.rt.tick(1);
            try w.worked();
            if (d.get(x).kind != .element) continue;
            const given = d.attr(x, "tabindex");
            const owner = t.isOwner(x);
            const can = isFocusable(d, x);
            if (!can and !owner and x != t.start) continue;
            const n = reflect.integer(given orelse "0") orelse 0;
            const e: Entry = .{ .id = x, .n = if (n == 0) std.math.maxInt(i32) else n, .owner = owner, .holds = x == t.start or owner and try t.holds(x) };
            if (n < 0 or !can and !owner and given == null) {
                if (e.holds) loose = e;
                continue;
            }
            // Going back, the last one before it; going on, the first one after it.
            if (t.back) {
                if (loose == null) near = x;
            } else if (loose != null and near == null) near = x;
            try list.append(w.a, e);
        }
        std.mem.sort(Entry, list.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return a.n < b.n;
            }
        }.less);
        if (loose) |e| if (near == null and t.back) try t.put(e);
        for (list.items) |e| {
            const beside = loose != null and near != null and near.? == e.id;
            if (beside and !t.back) try t.put(loose.?);
            try t.put(e);
            if (beside and t.back) try t.put(loose.?);
        }
        if (loose) |e| if (near == null and !t.back) try t.put(e);
    }

    fn put(t: *Tabs, e: Entry) Error!void {
        const real = e.n >= 0 and isFocusable(t.w.doc, e.id) and isShown(t.w, t.v, e.id);
        if (real or e.id == t.start) try t.out.append(t.w.a, .{ .id = e.id, .real = real });
        if (e.owner) try t.scope(e.id);
    }

    const Group = struct { form: NodeId, top: NodeId, name: []const u8 };
    const Groups = std.HashMapUnmanaged(Group, usize, struct {
        pub fn hash(_: @This(), g: Group) u64 {
            var h = std.hash.Wyhash.init(g.form);
            h.update(std.mem.asBytes(&g.top));
            h.update(g.name);
            return h.final();
        }
        pub fn eql(_: @This(), a: Group, b: Group) bool {
            return a.form == b.form and a.top == b.top and std.mem.eql(u8, a.name, b.name);
        }
    }, std.hash_map.default_max_load_percentage);

    /// Of a group of radio buttons only the one that is on is a stop, or the first.
    fn radios(t: *Tabs) Error!void {
        const d = t.w.doc;
        var groups: Groups = .empty;
        defer groups.deinit(t.w.a);
        for (t.out.items, 0..) |*s, i| {
            try t.w.rt.tick(1);
            if (!s.real or !forms.isInput(d, s.id, .radio)) continue;
            const name = d.attr(s.id, "name") orelse continue;
            if (name.len == 0) continue;
            const g = try groups.getOrPut(t.w.a, .{ .form = forms.formOf(d, s.id), .top = d.topOf(s.id), .name = name });
            if (g.found_existing) {
                if (!d.isChecked(s.id)) {
                    s.real = false;
                    continue;
                }
                t.out.items[g.value_ptr.*].real = false;
            }
            g.value_ptr.* = i;
        }
    }
};

/// Whether `id` is drawn, or shows its children in its own place. A slot never has the focus then.
fn isShown(w: *const World, v: *const @import("view.zig").View, id: NodeId) bool {
    if (!v.wasRendered(id)) return false;
    if (!w.doc.isHtml(id, .slot)) return true;
    return if (v.lastStyleOf(id)) |s| s.display != .contents else false;
}

/// The next stop of the Tab key, from the focus or from where it was last.
fn nextStop(w: *World, back: bool) Error!NodeId {
    const d = w.doc;
    const v = w.view orelse return none;
    const now = d.deref(d.focus);
    const start = if (now != none) now else d.deref(w.input.start);
    var t: Tabs = .{ .w = w, .v = v, .flat = &(try v.fresh()).styles.flat, .start = start, .back = back };
    defer t.out.deinit(w.a);
    try t.scope(Document.root);
    try t.radios();
    const list = t.out.items;
    var at: usize = for (list, 0..) |s, i| {
        if (s.id == start) break if (back) i else i + 1;
    } else if (back) list.len else 0;
    if (!back) {
        for (list[at..]) |s| if (s.real) return s.id;
        return none;
    }
    while (at > 0) {
        at -= 1;
        if (list[at].real) return list[at].id;
    }
    return none;
}

// ---- keys ---------------------------------------------------------------------------------------------------

fn keyTarget(w: *World) NodeId {
    const d = w.doc;
    const f = d.deref(d.focus);
    if (f != none and d.isConnected(f)) return f;
    const body = element.bodyOf(d, Document.root);
    if (body != none) return body;
    var x = d.get(Document.root).first;
    while (x != none and d.get(x).kind != .element) : (d.walked()) x = d.get(x).next;
    return x;
}

const Key = struct { key: []const u8, code: []const u8, repeat: bool = false, mods: host.Modifiers = .{}, char: u32 = 0 };

/// The numbers of old for keys that type nothing, which old code still goes by.
const numbers = std.StaticStringMap(u16).initComptime(.{
    .{ "Backspace", 8 },   .{ "Tab", 9 },          .{ "Enter", 13 },      .{ "Shift", 16 },     .{ "Control", 17 },   .{ "Alt", 18 },
    .{ "CapsLock", 20 },   .{ "Escape", 27 },      .{ " ", 32 },          .{ "PageUp", 33 },    .{ "PageDown", 34 },  .{ "End", 35 },
    .{ "Home", 36 },       .{ "ArrowLeft", 37 },   .{ "ArrowUp", 38 },    .{ "ArrowRight", 39 }, .{ "ArrowDown", 40 }, .{ "Delete", 46 },
    .{ "Meta", 91 },       .{ "F1", 112 },         .{ "F2", 113 },        .{ "F3", 114 },       .{ "F4", 115 },       .{ "F5", 116 },
    .{ ";", 186 },         .{ "=", 187 },          .{ ",", 188 },         .{ "-", 189 },        .{ ".", 190 },        .{ "/", 191 },
    .{ "`", 192 },         .{ "[", 219 },          .{ "\\", 220 },        .{ "]", 221 },        .{ "'", 222 },
});

fn key(w: *World, kind: []const u8, to: NodeId, k: Key) Error!bool {
    if (to == none) return true;
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    const e = try events.create(w, .KeyboardEvent, kind, .{ .bubbles = true, .cancelable = true, .composed = true });
    e.set(.KeyboardEvent, "key", try bind.string(w.rt, k.key));
    e.set(.KeyboardEvent, "code", try bind.string(w.rt, k.code));
    e.set(.KeyboardEvent, "repeat", bind.boolean(k.repeat));
    const number: u32 = if (k.char != 0) k.char else numbers.get(k.key) orelse if (k.key.len == 1) std.ascii.toUpper(k.key[0]) else 0;
    e.set(.KeyboardEvent, "keyCode", bind.number(number));
    e.set(.KeyboardEvent, "charCode", bind.number(k.char));
    e.set(.UIEvent, "which", bind.number(number));
    e.set(.UIEvent, "view", .{ .object = w.rt.realm.global_this });
    setModifiers(e, k.mods);
    return events.dispatch(w, e, (try w.wrap(to)).base.object);
}

fn takesText(d: *const Document, id: NodeId) bool {
    return forms.isEditable(d, id) and !forms.isDisabled(d, id) and d.attr(id, "readonly") == null;
}

fn keyDown(w: *World, k: anytype) Error!bool {
    const d = w.doc;
    const to = keyTarget(w);
    if (to == none) return false;
    _ = try w.pin(to);
    if (!try key(w, "keydown", to, .{ .key = k.key, .code = k.code, .repeat = k.repeat, .mods = k.mods })) return true;
    // Listeners may have moved the focus; what the key does, it does there.
    const at = d.deref(d.focus);
    if (at != none) _ = try w.pin(at);
    const command = k.mods.ctrl or k.mods.meta;
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (is(k.key, "Tab") and !command) {
        const next = try nextStop(w, k.mods.shift);
        d.active = .{};
        d.active_too = .{};
        try focus(w, next);
        // Past the last stop it begins anew.
        if (next == none) w.input.start = .{};
        const got = d.deref(d.focus);
        if (got != none and got != at) try geometry.reveal(w, got);
        if (got != none and got != at and d.isHtml(got, .input) and forms.isEditable(d, got)) try forms.enter(w, got, true);
        return d.deref(d.focus) != none;
    }
    if (is(k.key, "Escape")) return html.escape(w);
    const enter = is(k.key, "Enter");
    if ((enter or k.text.len > 0) and !command) {
        var it = std.unicode.Utf8View.initUnchecked(if (enter) "\r" else k.text).iterator();
        const hears = keyTarget(w);
        if (hears == none) return false;
        _ = try w.pin(hears);
        if (!try key(w, "keypress", hears, .{ .key = k.key, .code = k.code, .repeat = k.repeat, .mods = k.mods, .char = it.nextCodepoint() orelse 0 })) return true;
    }
    if (at == none) return false;
    if (forms.isEditable(d, at)) return edit(w, at, k, enter, command);
    if (command) return false;
    const space = is(k.key, " ");
    if (d.isHtml(at, .select)) {
        const by: i32 = if (is(k.key, "ArrowDown") or is(k.key, "ArrowRight")) 1 else if (is(k.key, "ArrowUp") or is(k.key, "ArrowLeft")) -1 else return false;
        try pick(w, at, @max(0, try forms.selectedIndex(w, at) + by));
        return true;
    }
    if (forms.isInput(d, at, .radio) and std.mem.startsWith(u8, k.key, "Arrow")) {
        const back = is(k.key, "ArrowUp") or is(k.key, "ArrowLeft");
        const other = try forms.neighbour(w, at, back);
        if (other != none) {
            _ = try w.pin(other);
            try focus(w, other);
            if (d.deref(d.focus) == other) try geometry.reveal(w, other);
            try click(w, other, .{});
        }
        return true;
    }
    if (enter) {
        if (d.isHtml(at, .input) and (activator(d, at) != at or forms.isInput(d, at, .checkbox) or forms.isInput(d, at, .radio))) {
            try submitFrom(w, at);
            return true;
        }
        if (activator(d, at) != at) return false;
        try click(w, at, k.mods);
        return true;
    }
    if (space and !k.repeat and activator(d, at) == at and !d.isHtml(at, .a) and !forms.isDisabled(d, at)) {
        w.input.armed = d.ref(at);
        // HTML has only the pointer make what is around a button `:active` too.
        d.active_too = d.ref(at);
        w.version += 1;
        return true;
    }
    return false;
}

fn edit(w: *World, at: NodeId, k: anytype, enter: bool, command: bool) Error!bool {
    const d = w.doc;
    const is = std.mem.eql;
    const many = d.isHtml(at, .textarea);
    if (enter and !many) {
        try commit(w, at);
        try submitFrom(w, at);
        return true;
    }
    const v = try forms.typedOf(w, at);
    defer w.a.free(v);
    const end = forms.units(v);
    const s = try forms.selection(w, at);
    if (command) {
        if (!is(u8, k.key, "a")) return false;
        try forms.setSelection(w, at, 0, end);
        return true;
    }
    // The end of the selection moves with Shift; without it the cursor goes there alone.
    const left = is(u8, k.key, "ArrowLeft");
    const to: ?u32 = if (is(u8, k.key, "Home")) 0 else if (is(u8, k.key, "End")) end else if (left)
        (if (s[0] != s[1] and !k.mods.shift) s[0] else before(v, if (k.mods.shift) s[1] else s[0]))
    else if (is(u8, k.key, "ArrowRight"))
        (if (s[0] != s[1] and !k.mods.shift) s[1] else after(v, s[1]))
    else
        null;
    if (to) |x| {
        if (!k.mods.shift) try forms.setSelection(w, at, x, x) else if (x < s[0]) try forms.setSelection(w, at, x, s[1]) else try forms.setSelection(w, at, s[0], x);
        return true;
    }
    if (!takesText(d, at)) return false;
    const erase = is(u8, k.key, "Backspace");
    if (erase or is(u8, k.key, "Delete")) {
        if (s[0] == s[1]) {
            const other = if (erase) before(v, s[0]) else after(v, s[0]);
            if (other == s[0]) return true;
            try forms.setSelection(w, at, @min(other, s[0]), @max(other, s[0]));
        }
        try insert(w, at, "", if (erase) "deleteContentBackward" else "deleteContentForward");
        return true;
    }
    if (enter) {
        try insert(w, at, "\n", "insertLineBreak");
        return true;
    }
    if (k.text.len == 0) return false;
    try insert(w, at, k.text, "insertText");
    return true;
}

fn before(v: []const u8, at: u32) u32 {
    if (at == 0) return 0;
    var i = forms.byteAt(v, at);
    while (i > 0) {
        i -= 1;
        if (v[i] & 0xC0 != 0x80) break;
    }
    return forms.units(v[0..i]);
}

fn after(v: []const u8, at: u32) u32 {
    const i = forms.byteAt(v, at);
    if (i >= v.len) return at;
    const n = std.unicode.utf8ByteSequenceLength(v[i]) catch 1;
    return forms.units(v[0..@min(v.len, i + n)]);
}

/// Whether more typing could make a number of `s`: HTML's have no `+` in front.
fn beginsNumber(s: []const u8) bool {
    var i: usize = 0;
    for ([_]bool{ false, true }) |power| {
        if (power) {
            if (i == s.len) return true;
            if (s[i] != 'e' and s[i] != 'E') return false;
            i += 1;
        }
        if (i < s.len and (s[i] == '-' or power and s[i] == '+')) i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (!power and i < s.len and s[i] == '.') {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
    }
    return i == s.len;
}

/// Put `s` in place of the selection, as typing does.
fn insert(w: *World, at: NodeId, s_in: []const u8, how: []const u8) Error!void {
    const d = w.doc;
    _ = try w.pin(at);
    var s = s_in;
    if (!d.isHtml(at, .textarea)) s = s[0 .. std.mem.indexOfAny(u8, s, "\r\n") orelse s.len];
    const field = d.isHtml(at, .input);
    const t = if (field) forms.InputType.of(d, at) else .text;
    if (t == .number and s.len > 0) {
        const v = try forms.typedOf(w, at);
        defer w.a.free(v);
        const x = try forms.selection(w, at);
        const whole = try std.mem.concat(w.a, u8, &.{ v[0..forms.byteAt(v, x[0])], s, v[forms.byteAt(v, x[1])..] });
        defer w.a.free(whole);
        if (!beginsNumber(whole)) return;
    }
    // `maxlength` stops the user, not scripts.
    if (!field or t.isFree()) if (reflect.integer(d.attr(at, "maxlength") orelse "")) |max| if (max >= 0 and s.len > 0) {
        const v = try forms.typedOf(w, at);
        defer w.a.free(v);
        const x = try forms.selection(w, at);
        const kept = forms.units(v) - (x[1] - x[0]);
        const room: u32 = @as(u32, @intCast(max)) -| kept;
        s = s[0..forms.byteAt(s, room)];
        if (s.len == 0 and s_in.len > 0) return;
    };
    if (!try inputEvent(w, "beforeinput", at, s, how, true) or !d.isConnected(at)) return;
    try forms.replaceSelection(w, at, s);
    w.input_typed = true;
    _ = try inputEvent(w, "input", at, s, how, false);
}

fn inputEvent(w: *World, kind: []const u8, at: NodeId, s: []const u8, how: []const u8, cancelable: bool) Error!bool {
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    const e = try events.create(w, .InputEvent, kind, .{ .bubbles = true, .cancelable = cancelable, .composed = true });
    if (s.len > 0 and !std.mem.eql(u8, how, "insertLineBreak")) e.set(.InputEvent, "data", try bind.string(w.rt, s));
    e.set(.InputEvent, "inputType", try bind.name_(w.rt, how));
    e.set(.UIEvent, "view", .{ .object = w.rt.realm.global_this });
    return events.dispatch(w, e, (try w.wrap(at)).base.object);
}

/// The user chose option `n` of a list.
fn pick(w: *World, select: NodeId, n: i32) Error!void {
    const o = try forms.optionAt(w, select, n);
    if (o == none or forms.isDisabled(w.doc, o) or try forms.selectedOption(w, select) == o) return;
    _ = try w.pin(select);
    try forms.choose(w, select, o);
    try simple(w, "input", select);
    try simple(w, "change", select);
}

/// Enter in a field: press the form's first submit button, or submit a form that has none and only
/// this field.
fn submitFrom(w: *World, at: NodeId) Error!void {
    const d = w.doc;
    const form = forms.formOf(d, at);
    if (form == none) return;
    const list = try forms.elementsOf(w, form);
    defer w.a.free(list);
    var fields: usize = 0;
    for (list) |id| {
        if (forms.isSubmit(d, id)) return if (forms.isDisabled(d, id)) {} else click(w, id, .{});
        if (d.isHtml(id, .input) and forms.InputType.of(d, id).isText()) fields += 1;
    }
    if (fields <= 1) try forms.submit(w, form, none);
}

// ---- what a click does ---------------------------------------------------------------------------------------------

/// What a click on `id` sets off: the nearest element around it that does something.
fn activator(d: *const Document, id: NodeId) NodeId {
    var at = id;
    while (at != none) : ({ d.walked(); at = shadow.above(d, at); }) if (acts(d, at)) return at;
    return none;
}

fn acts(d: *const Document, id: NodeId) bool {
    const n = d.get(id);
    if (n.kind != .element or n.ns != .html) return false;
    return switch (n.tag) {
        .a, .area => d.attr(id, "href") != null,
        .button, .label => true,
        .input => switch (forms.InputType.of(d, id)) {
            .checkbox, .radio, .submit, .image, .reset, .button, .file => true,
            else => false,
        },
        .summary => html.isSummary(d, id),
        else => false,
    };
}

fn labelled(d: *const Document, id: NodeId) NodeId {
    var at = id;
    while (at != none) : ({ d.walked(); at = shadow.above(d, at); }) if (d.isHtml(at, .label)) return forms.controlOf(d, at);
    return none;
}

const Pending = packed struct(u64) {
    id: u29 = 0,
    /// The radio button that was on before.
    other: u29 = 0,
    /// Whether `other` counts.
    had: bool = false,
    checked: bool = false,
    indeterminate: bool = false,
    _: u3 = 0,
};

fn beforeClick(w: *World, e: *events.Event, path: []const events.Step) Error!?u64 {
    if (!e.kind.flat().eqlAscii("click") or !events.isMouse(e)) return null;
    const d = w.doc;
    const id = for (path) |s| {
        if (s.at == .node and acts(d, s.at.node)) break s.at.node;
        if (!e.bubbles) break none;
    } else none;
    if (id == none) return null;
    var p: Pending = .{ .id = @intCast(id) };
    const box = forms.isInput(d, id, .checkbox);
    // Only the user cannot click one that is disabled; an event a script sends works.
    if (box or forms.isInput(d, id, .radio)) {
        p.checked = d.isChecked(id);
        if (box) {
            if (d.controls.get(id)) |c| p.indeterminate = c.indeterminate;
            try forms.setChecked(w, id, !p.checked);
            d.controls.getPtr(id).?.indeterminate = false;
        } else {
            const was = try forms.chosen(w, id);
            if (was != none) {
                p.other = @intCast(was);
                p.had = true;
                _ = try w.pin(was);
            }
            try forms.setChecked(w, id, true);
        }
    }
    return @bitCast(p);
}

fn afterClick(w: *World, e: *events.Event, state: u64, from: *js.Object) Error!void {
    const p: Pending = @bitCast(state);
    const d = w.doc;
    const id: NodeId = p.id;
    const box = forms.isInput(d, id, .checkbox);
    const radio = forms.isInput(d, id, .radio);
    if (e.canceled) {
        if (!box and !radio) return;
        try forms.setChecked(w, id, p.checked);
        if (box) (try node.grow(w, d.control(id))).indeterminate = p.indeterminate;
        if (p.had and !p.checked) try forms.setChecked(w, p.other, true);
        return;
    }
    if (box or radio) {
        if (!d.isConnected(id) or radio and p.checked) return;
        try simple(w, "input", id);
        return simple(w, "change", id);
    }
    if (forms.isDisabled(d, id)) return;
    if (forms.isInput(d, id, .image)) {
        const r = if (w.view) |v| try v.rect(id) else null;
        const x = e.fields[comptime events.slot(.MouseEvent, "clientX")].number + w.scroll[0] - if (r) |b| b.x else 0;
        const y = e.fields[comptime events.slot(.MouseEvent, "clientY")].number + w.scroll[1] - if (r) |b| b.y else 0;
        w.spot = .{ .button = d.ref(id), .x = std.math.lossyCast(i32, @round(@max(x, 0))), .y = std.math.lossyCast(i32, @round(@max(y, 0))) };
    }
    switch (d.get(id).tag) {
        .a, .area => try follow(w, id),
        .button, .input => {
            const form = forms.formOf(d, id);
            if (forms.isSubmit(d, id)) {
                if (form != none) try forms.submit(w, form, id);
            } else if (d.isHtml(id, .button) and std.ascii.eqlIgnoreCase(d.attr(id, "type") orelse "", "reset") or forms.isInput(d, id, .reset)) {
                if (form != none) try forms.reset(w, form);
            }
        },
        .label => {
            const to = forms.controlOf(d, id);
            if (to == none or forms.isDisabled(d, to)) return;
            // What stands in the label and does something itself has had the click.
            var at = if (bind.cast(world.Wrap, .{ .object = from })) |x| x.id else none;
            while (at != none and at != id) : (at = shadow.above(d, at)) {
                d.walked();
                if (at == to or isFocusable(d, at) or delegates(d, at)) return;
                try w.worked();
            }
            _ = try w.pin(to);
            if (e.trusted) {
                const inner = if (delegates(d, to)) try focusTarget(w, to) else if (isFocusable(d, to)) to else none;
                if (inner != none) try focus(w, inner);
            }
            try click(w, to, .{});
        },
        .summary => try html.toggle(w, d.get(id).parent),
        else => {},
    }
}

pub const activation: World.Activation = .{ .begin = beforeClick, .end = afterClick };

fn follow(w: *World, id: NodeId) Error!void {
    const href = std.mem.trim(u8, w.doc.attr(id, "href") orelse return, " \t\n\r\x0c");
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    if (std.ascii.startsWithIgnoreCase(href, "javascript:")) {
        const s = try url_mod.percentDecode(a, href["javascript:".len..]);
        try w.loop.post(w, .{ .run = runLink, .a = try bind.string(w.rt, s) });
        return;
    }
    const u = try reflect.resolve(w, a, href) orelse return;
    try window.navigate(w, &u, false);
}

fn runLink(w: *World, source: Value, _: Value) Error!void {
    const t = try bind.text(w.rt, source);
    defer t.deinit();
    w.depth += 1;
    defer w.depth -= 1;
    _ = try w.runSource(t.s, "", 1, "");
}
