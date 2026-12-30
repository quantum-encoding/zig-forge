//! `onclick` and its relatives, as properties and as attributes. HTML §8.1.8.
//!
//! An attribute's text becomes a function of `event`. Names in it are looked up in the page's
//! global scope, not first in the element, its form and the document as the standard has it.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const events = @import("events.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const everywhere = [_][]const u8{
    "abort",        "animationend",  "animationiteration", "animationstart", "auxclick",      "beforeinput",  "beforetoggle", "blur",
    "cancel",       "canplay",       "change",             "click",          "close",         "contextmenu",  "copy",         "cut",
    "dblclick",     "drag",          "dragend",            "dragenter",      "dragleave",     "dragover",     "dragstart",    "drop",
    "ended",        "error",         "focus",              "formdata",       "gotpointercapture", "input",    "invalid",      "keydown",
    "keypress",     "keyup",         "load",               "loadeddata",     "loadedmetadata", "loadstart",   "lostpointercapture", "mousedown",
    "mouseenter",   "mouseleave",    "mousemove",          "mouseout",       "mouseover",     "mouseup",      "paste",        "pause",
    "play",         "playing",       "pointercancel",      "pointerdown",    "pointerenter",  "pointerleave", "pointermove",  "pointerout",
    "pointerover",  "pointerup",     "progress",           "reset",          "resize",        "scroll",       "scrollend",    "select",
    "selectstart",  "slotchange",    "submit",             "timeupdate",     "toggle",        "touchcancel",  "touchend",     "touchmove",
    "touchstart",   "transitioncancel", "transitionend",   "transitionrun",  "transitionstart", "volumechange", "wheel",
    "webkitanimationend", "webkitanimationiteration", "webkitanimationstart", "webkittransitionend",
};
const of_window = [_][]const u8{ "afterprint", "beforeprint", "beforeunload", "hashchange", "languagechange", "message", "messageerror", "offline", "online", "pagehide", "pageshow", "popstate", "rejectionhandled", "storage", "unhandledrejection", "unload" };
const of_document = [_][]const u8{ "readystatechange", "visibilitychange" };
/// What `body` hands to its window.
const through_body = [_][]const u8{ "blur", "error", "focus", "load", "resize", "scroll" };

const all = everywhere ++ of_window ++ of_document;

/// The type of event a handler is for. Only the prefixed ones have capitals.
fn typeOf(name: []const u8) []const u8 {
    for ([_][]const u8{ "webkitAnimationEnd", "webkitAnimationIteration", "webkitAnimationStart", "webkitTransitionEnd" }) |t| if (std.ascii.eqlIgnoreCase(t, name)) return t;
    return name;
}

fn in(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The target whose handler `on<kind>` of element `id` is.
fn owner(w: *World, id: NodeId, kind: []const u8, own: *bind.Base) *bind.Base {
    if (!w.doc.isHtml(id, .body) and !w.doc.isHtml(id, .frameset)) return own;
    return if (in(&through_body, kind) or in(&of_window, kind)) &w.window else own;
}

fn access(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const at = c.native().magic;
    const own = if (c.this.isNullish()) &w.window else w.baseOf(c.this) orelse return rt.throwType("Illegal invocation", .{});
    const kind = all[at >> 1];
    const b = if (bind.cast(world.Wrap, .{ .object = own.object })) |x| owner(w, x.id, kind, own) else own;
    const k = try rt.intern(.{ .latin1 = typeOf(kind) });
    if (at & 1 == 0) return events.handler(b, k);
    try events.setHandler(w, b, k, c.arg(0));
    return .undefined;
}

fn table(comptime names: []const []const u8) [names.len]bind.Attribute {
    @setEvalBranchQuota(200_000);
    var out: [names.len]bind.Attribute = undefined;
    for (names, 0..) |n, i| {
        const at = for (all, 0..) |m, k| {
            if (std.mem.eql(u8, m, n)) break k;
        } else unreachable;
        out[i] = .{ .name = "on" ++ n, .get = access, .set = access, .magic = at << 1, .set_magic = at << 1 | 1 };
    }
    return out;
}

pub const for_elements = table(&everywhere);
pub const for_body = table(&of_window);
pub const for_document = table(&(everywhere ++ of_document));
pub const for_window = table(&(everywhere ++ of_window));

/// The event an attribute is the handler of.
fn kindOf(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "on")) return null;
    for (all) |n| if (std.mem.eql(u8, n, name[2..])) return typeOf(n);
    return null;
}

/// Whether an event of this kind finds a handler in the markup of an element no script has seen.
pub fn written(w: *World, id: NodeId, kind: *js.string.String) bool {
    const n = w.doc.get(id);
    if (n.kind != .element) return false;
    for (n.attrs) |a| if (a.ns == .none and std.mem.startsWith(u8, a.name, "on") and kind.flat().eqlAscii(typeOf(a.name[2..]))) return true;
    return false;
}

/// The body's attributes give the window handlers, whether or not a script ever looks at the body.
pub fn ofBody(w: *World) Error!void {
    const id = @import("element.zig").bodyOf(w.doc, dom.Document.root);
    if (id == dom.none or w.doc.deref(w.body_told) == id) return;
    w.body_told = w.doc.ref(id);
    var i: usize = 0;
    while (i < w.doc.get(id).attrs.len) : (i += 1) {
        const a = w.doc.get(id).attrs[i];
        const k = (if (a.ns == .none) kindOf(a.name) else null) orelse continue;
        if (in(&through_body, k) or in(&of_window, k)) try compile(w, &w.window, k, a.value);
    }
}

/// An element has just got its object: turn its attributes into handlers.
pub fn adopt(w: *World, id: NodeId, own: *bind.Base) Error!void {
    var i: usize = 0;
    while (i < w.doc.get(id).attrs.len) : (i += 1) {
        const a = w.doc.get(id).attrs[i];
        const k = (if (a.ns == .none) kindOf(a.name) else null) orelse continue;
        const b = owner(w, id, k, own);
        if (b == own or w.doc.deref(w.body_told) != id) try compile(w, b, k, a.value);
    }
}

/// An attribute was written, or with null removed.
pub fn changed(w: *World, id: NodeId, name: []const u8, value: ?[]const u8) Error!void {
    const k = kindOf(name) orelse return;
    // Without an object the attribute is read when the object is made.
    const own = if (id < w.wraps.items.len) &(w.wraps.items[id] orelse return).base else return;
    if (w.doc.isHtml(id, .body)) try ofBody(w);
    const b = owner(w, id, k, own);
    if (value) |v| return compile(w, b, k, v);
    try events.setHandler(w, b, try w.rt.intern(.{ .latin1 = k }), .null);
}

fn compile(w: *World, b: *bind.Base, kind: []const u8, source: []const u8) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    try rt.heap.root(&b.object.cell);
    const failed = b == &w.window and std.mem.eql(u8, kind, "error");
    // Not looked up by name, where the page may have put something else.
    const make = try js.function.newNative(rt, js.function.constructor, "", 0, @intFromEnum(js.function.Dynamic.normal), &.{});
    const f = rt.call(.{ .object = make }, .undefined, &.{ try bind.name_(rt, if (failed) "event,source,lineno,colno,error" else "event"), try bind.string(rt, source) }) catch |e| {
        if (e != error.Throw) return e;
        return w.report(try rt.catchValue());
    };
    try events.setHandler(w, b, try rt.intern(.{ .latin1 = kind }), f);
}
