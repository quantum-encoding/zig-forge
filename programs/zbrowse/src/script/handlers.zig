//! `onclick` and its relatives, as properties and as attributes. HTML §8.1.8.
//!
//! An attribute's text becomes a function of `event` when it is first needed. Names in it are looked
//! up in the element, in its form, in the document and then in the page's global scope.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const events = @import("events.zig");
const forms = @import("forms.zig");
const node = @import("node.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const everywhere = [_][]const u8{
    "abort",        "animationend",  "animationiteration", "animationstart", "auxclick",      "beforeinput",  "beforematch",  "beforetoggle", "blur",
    "cancel",       "canplay",       "change",             "click",          "close",         "contextmenu",  "copy",         "cut",
    "dblclick",     "drag",          "dragend",            "dragenter",      "dragleave",     "dragover",     "dragstart",    "drop",
    "ended",        "error",         "focus",              "formdata",       "gotpointercapture", "input",    "invalid",      "keydown",
    "keypress",     "keyup",         "load",               "loadeddata",     "loadedmetadata", "loadstart",   "lostpointercapture", "mousedown",
    "mouseenter",   "mouseleave",    "mousemove",          "mouseout",       "mouseover",     "mouseup",      "paste",        "pause",
    "play",         "playing",       "pointercancel",      "pointerdown",    "pointerenter",  "pointerleave", "pointermove",  "pointerout",
    "pointerover",  "pointerup",     "progress",           "reset",          "resize",        "scroll",       "scrollend",    "select",
    "selectstart",  "slotchange",    "submit",             "timeupdate",     "toggle",
    "transitioncancel", "transitionend",   "transitionrun",  "transitionstart", "volumechange", "wheel",
    "webkitanimationend", "webkitanimationiteration", "webkitanimationstart", "webkittransitionend",
    "canplaythrough", "command", "contextlost", "contextrestored", "cuechange", "durationchange", "emptied", "ratechange",
    "securitypolicyviolation", "seeked", "seeking", "stalled", "suspend", "waiting",
};
const of_window = [_][]const u8{ "afterprint", "beforeprint", "beforeunload", "hashchange", "languagechange", "message", "messageerror", "offline", "online", "pagehide", "pagereveal", "pageshow", "pageswap", "popstate", "rejectionhandled", "storage", "unhandledrejection", "unload" };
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

/// The target whose handler `on<kind>` of element `id` is. Null for a body without a window.
fn owner(w: *World, id: NodeId, kind: []const u8, own: *bind.Base) Error!?*bind.Base {
    if (!w.doc.isHtml(id, .body) and !w.doc.isHtml(id, .frameset)) return own;
    if (!in(&through_body, kind) and !in(&of_window, kind)) return own;
    return if (try node.documentOf(w, id) == dom.Document.root) &w.window else null;
}

fn access(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const at = c.native().magic;
    const own = if (c.this.isNullish()) &w.window else w.baseOf(c.this) orelse return rt.throwType("Illegal invocation", .{});
    const kind = all[at >> 1];
    const b = if (bind.cast(world.Wrap, .{ .object = own.object })) |x| try owner(w, x.id, kind, own) orelse return if (at & 1 == 0) .null else .undefined else own;
    const k = try rt.intern(.{ .latin1 = typeOf(kind) });
    if (at & 1 == 0) return if (try current(w, b, k)) |f| .{ .object = f } else .null;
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
pub const for_slots = table(&.{"slotchange"});
pub const for_body = table(&of_window);
pub const for_document = table(&(everywhere ++ of_document));
pub const for_window = table(&(everywhere ++ of_window));

/// The event an attribute of element `id` is the handler of.
fn kindOf(w: *const World, id: NodeId, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "on")) return null;
    for (everywhere) |n| if (std.mem.eql(u8, n, name[2..])) return typeOf(n);
    if (w.doc.isHtml(id, .body) or w.doc.isHtml(id, .frameset)) for (of_window) |n| if (std.mem.eql(u8, n, name[2..])) return n;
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
    for (w.doc.get(id).attrs) |a| {
        const k = (if (a.ns == .none) kindOf(w, id, a.name) else null) orelse continue;
        if (in(&through_body, k) or in(&of_window, k)) try keep(w, &w.window, k, a.value);
    }
}

/// An element has just got its object: its attributes are handlers.
pub fn adopt(w: *World, id: NodeId, own: *bind.Base) Error!void {
    for (w.doc.get(id).attrs) |a| {
        const k = (if (a.ns == .none) kindOf(w, id, a.name) else null) orelse continue;
        const b = try owner(w, id, k, own) orelse continue;
        if (b == own or w.doc.deref(w.body_told) != id) try keep(w, b, k, a.value);
    }
}

/// An attribute was written, or with null removed.
pub fn changed(w: *World, id: NodeId, name: []const u8, value: ?[]const u8) Error!void {
    const k = kindOf(w, id, name) orelse return;
    // Without an object the attribute is read when the object is made.
    const own = if (id < w.wraps.items.len) &(w.wraps.items[id] orelse return).base else return;
    if (w.doc.isHtml(id, .body)) try ofBody(w);
    const b = try owner(w, id, k, own) orelse return;
    if (value) |v| return keep(w, b, k, v);
    try events.setHandler(w, b, try w.rt.intern(.{ .latin1 = k }), .null);
}

fn keep(w: *World, b: *bind.Base, kind: []const u8, source: []const u8) Error!void {
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    try w.rt.heap.root(&b.object.cell);
    const v = try bind.string(w.rt, source);
    try w.rt.rootValue(v);
    try events.setSource(w, b, try w.rt.intern(.{ .latin1 = kind }), v.string);
}

/// HTML, "get the current value of the event handler".
pub fn current(w: *World, b: *bind.Base, kind: *js.string.String) Error!?*js.Object {
    const rt = w.rt;
    const l = events.handlerOf(b, kind) orelse return null;
    const source = l.source orelse return l.callback;
    const id: ?NodeId = if (bind.cast(world.Wrap, .{ .object = b.object })) |x| x.id else null;
    // Where no scripts run the text stays what it is.
    if (id) |x| if (try node.documentOf(w, x) != dom.Document.root) return null;
    try rt.heap.root(&source.cell);
    l.source = null;
    const f = (compile(w, id, kind, source) catch |e| {
        if (e != error.Throw) return e;
        try w.report(try rt.catchValue());
        return null;
    }).object;
    try rt.heap.root(&f.cell);
    l.callback = f;
    return f;
}

fn compile(w: *World, id: ?NodeId, kind: *js.string.String, source: *js.string.String) Error!Value {
    const rt = w.rt;
    const params = if (id == null and kind.flat().eqlAscii("error")) "event,source,lineno,colno,error" else "event";
    // Not looked up by name, where the page may have put something else.
    const make: Value = .{ .object = try js.function.newNative(rt, js.function.constructor, "", 0, @intFromEnum(js.function.Dynamic.normal), &.{}) };
    try rt.rootValue(make);
    // The text must be a function's body by itself, before anything is put around it.
    _ = try rt.call(make, .undefined, &.{ try bind.name_(rt, params), .{ .string = source } });

    var scopes: [3]Value = undefined;
    var n: usize = 0;
    if (id) |x| {
        const form = switch (w.doc.get(x).tag) {
            .button, .fieldset, .img, .input, .object, .output, .select, .textarea => if (w.doc.get(x).ns == .html) forms.formOf(w.doc, x) else dom.none,
            else => dom.none,
        };
        for ([_]NodeId{ dom.Document.root, form, x }) |s| if (s != dom.none) {
            scopes[n] = try w.value(s);
            try rt.rootValue(scopes[n]);
            n += 1;
        };
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(w.a);
    // Names no page is likely to use: the handler can see them.
    const names = [_][]const u8{ "\u{192}0", "\u{192}1", "\u{192}2" };
    for (names[0..n]) |s| try text.print(w.a, "with({s})", .{s});
    try text.appendSlice(w.a, "return function on");
    for (kind.flat().latin1) |c| try text.append(w.a, std.ascii.toLower(c));
    try text.print(w.a, "({s}) {{\n", .{params});
    const body = try js.string.toUtf8(w.a, try source.view(rt));
    defer w.a.free(body);
    try text.appendSlice(w.a, body);
    try text.appendSlice(w.a, "\n}");
    var args: [4]Value = undefined;
    for (names[0..n], args[0..n]) |s, *a| {
        a.* = try bind.string(rt, s);
        try rt.rootValue(a.*);
    }
    args[n] = try bind.string(rt, text.items);
    try rt.rootValue(args[n]);
    const outer = try rt.call(make, .undefined, args[0 .. n + 1]);
    try rt.rootValue(outer);
    return rt.call(outer, .undefined, scopes[0..n]);
}
