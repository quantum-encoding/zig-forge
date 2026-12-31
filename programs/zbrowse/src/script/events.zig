//! Events and their targets, by the DOM standard §2.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const exception = @import("exception.zig");
const handlers = @import("handlers.zig");
const abort = @import("abort.zig");
const policy = @import("policy.zig");
const world = @import("world.zig");
const shadow = @import("shadow.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

pub const Listener = struct {
    /// Interned, so that names compare by address.
    kind: *js.string.String,
    /// Null for an `onclick` that was set to nothing: it keeps its place in the order.
    callback: ?*js.Object,
    /// Of an attribute: its text, until it is compiled.
    source: ?*js.string.String = null,
    signal: ?*js.Object = null,
    /// Tells listeners apart while an event walks a list that changes.
    serial: u64,
    capture: bool = false,
    once: bool = false,
    passive: bool = false,
    /// Set through an `on…` attribute or property.
    handler: bool = false,

    pub fn trace(l: *Listener, h: *js.Heap) void {
        h.visit(&l.kind.cell);
        if (l.callback) |o| h.visit(&o.cell);
        if (l.source) |s| h.visit(&s.cell);
        if (l.signal) |o| h.visit(&o.cell);
    }
};

// ---- the interfaces and their fields ----------------------------------------------------------------

/// `given` is `undefined` when it was not given, `required` has to be.
const FieldKind = enum { long, double, boolean, string, any, given, required, form, transfer, window, ports, target, element };
const Field = struct { []const u8, FieldKind };
const Shape = struct { id: bind.Id, parent: ?bind.Id = .Event, fields: []const Field = &.{} };

const mouse = [_]Field{
    .{ "screenX", .double }, .{ "screenY", .double }, .{ "clientX", .double }, .{ "clientY", .double }, .{ "movementX", .double }, .{ "movementY", .double },
    .{ "button", .long }, .{ "buttons", .long }, .{ "relatedTarget", .target },
};

/// Parents stand before children.
const shapes = [_]Shape{
    .{ .id = .Event, .parent = null },
    .{ .id = .CustomEvent, .fields = &.{.{ "detail", .any }} },
    .{ .id = .UIEvent, .fields = &.{ .{ "view", .window }, .{ "detail", .long }, .{ "which", .long }, .{ "ctrlKey", .boolean }, .{ "shiftKey", .boolean }, .{ "altKey", .boolean }, .{ "metaKey", .boolean } } },
    .{ .id = .MouseEvent, .parent = .UIEvent, .fields = &mouse },
    .{ .id = .PointerEvent, .parent = .MouseEvent, .fields = &.{ .{ "pointerId", .long }, .{ "width", .double }, .{ "height", .double }, .{ "pressure", .double }, .{ "pointerType", .string }, .{ "isPrimary", .boolean } } },
    .{ .id = .DragEvent, .parent = .MouseEvent, .fields = &.{.{ "dataTransfer", .transfer }} },
    .{ .id = .WheelEvent, .parent = .MouseEvent, .fields = &.{ .{ "deltaX", .double }, .{ "deltaY", .double }, .{ "deltaZ", .double }, .{ "deltaMode", .long } } },
    .{ .id = .KeyboardEvent, .parent = .UIEvent, .fields = &.{ .{ "key", .string }, .{ "code", .string }, .{ "location", .long }, .{ "repeat", .boolean }, .{ "isComposing", .boolean }, .{ "charCode", .long }, .{ "keyCode", .long } } },
    .{ .id = .InputEvent, .parent = .UIEvent, .fields = &.{ .{ "data", .any }, .{ "inputType", .string }, .{ "isComposing", .boolean } } },
    .{ .id = .CompositionEvent, .parent = .UIEvent, .fields = &.{.{ "data", .string }} },
    .{ .id = .FocusEvent, .parent = .UIEvent, .fields = &.{.{ "relatedTarget", .target }} },
    .{ .id = .MessageEvent, .fields = &.{ .{ "data", .any }, .{ "origin", .string }, .{ "lastEventId", .string }, .{ "source", .any }, .{ "ports", .ports } } },
    .{ .id = .ErrorEvent, .fields = &.{ .{ "message", .string }, .{ "filename", .string }, .{ "lineno", .long }, .{ "colno", .long }, .{ "error", .given } } },
    .{ .id = .PromiseRejectionEvent, .fields = &.{ .{ "promise", .required }, .{ "reason", .given } } },
    .{ .id = .PopStateEvent, .fields = &.{.{ "state", .any }} },
    .{ .id = .HashChangeEvent, .fields = &.{ .{ "oldURL", .string }, .{ "newURL", .string } } },
    .{ .id = .PageTransitionEvent, .fields = &.{.{ "persisted", .boolean }} },
    .{ .id = .ProgressEvent, .fields = &.{ .{ "lengthComputable", .boolean }, .{ "loaded", .double }, .{ "total", .double } } },
    .{ .id = .FormDataEvent, .fields = &.{.{ "formData", .form }} },
    // `returnValue` of the event itself is the older one, a boolean.
    .{ .id = .BeforeUnloadEvent },
    .{ .id = .SubmitEvent, .fields = &.{.{ "submitter", .element }} },
    .{ .id = .ToggleEvent, .fields = &.{ .{ "oldState", .string }, .{ "newState", .string } } },
    .{ .id = .MediaQueryListEvent, .fields = &.{ .{ "media", .string }, .{ "matches", .boolean } } },
    .{ .id = .TransitionEvent, .fields = &.{ .{ "propertyName", .string }, .{ "elapsedTime", .double }, .{ "pseudoElement", .string } } },
    .{ .id = .AnimationPlaybackEvent, .fields = &.{ .{ "currentTime", .any }, .{ "timelineTime", .any } } },
    .{ .id = .AnimationEvent, .fields = &.{ .{ "animationName", .string }, .{ "elapsedTime", .double }, .{ "pseudoElement", .string } } },
};

fn shapeIndex(comptime id: bind.Id) usize {
    for (shapes, 0..) |s, i| if (s.id == id) return i;
    unreachable;
}

const parents = blk: {
    var p: [shapes.len]?u8 = undefined;
    for (shapes, 0..) |s, i| p[i] = if (s.parent) |x| shapeIndex(x) else null;
    break :blk p;
};

/// Where the fields of each interface start among all those of an event.
const starts = blk: {
    var s: [shapes.len]u8 = undefined;
    for (shapes, 0..) |_, i| s[i] = if (parents[i]) |p| s[p] + shapes[p].fields.len else 0;
    break :blk s;
};

/// Events that cannot be made without a dictionary.
const has_required = blk: {
    var r: [shapes.len]bool = @splat(false);
    for (shapes, 0..) |s, i| for (s.fields) |f| if (f[1] == .required or f[1] == .form) {
        r[i] = true;
    };
    break :blk r;
};

fn isA(shape: u8, base: u8) bool {
    var s: ?u8 = shape;
    while (s) |x| : (s = parents[x]) if (x == base) return true;
    return false;
}

/// The slot of field `name` in events of `id`.
pub fn slot(comptime id: bind.Id, comptime name: []const u8) usize {
    var i: ?u8 = shapeIndex(id);
    while (i) |x| : (i = parents[x]) {
        for (shapes[x].fields, 0..) |f, k| if (std.mem.eql(u8, f[0], name)) return starts[x] + k;
    }
    @compileError("no field " ++ name);
}

pub const Event = struct {
    world: *World,
    object: *js.Object = undefined,
    shape: u8,
    kind: *js.string.String,
    target: ?*js.Object = null,
    current: ?*js.Object = null,
    fields: []Value,
    /// Objects of the path from the target outwards, while the event is under way.
    path: []const Step = &.{},
    time: f64,
    phase: enum(u8) { none, capturing, at_target, bubbling } = .none,
    bubbles: bool = false,
    cancelable: bool = false,
    composed: bool = false,
    trusted: bool = false,
    stopped: bool = false,
    stopped_now: bool = false,
    canceled: bool = false,
    in_passive: bool = false,
    dispatching: bool = false,
    ready: bool = true,

    pub fn trace(e: *Event, h: *js.Heap) void {
        h.visit(&e.kind.cell);
        if (e.target) |o| h.visit(&o.cell);
        if (e.current) |o| h.visit(&o.cell);
        for (e.fields) |v| h.visitValue(v);
    }

    pub fn deinit(e: *Event) void {
        e.world.a.free(e.fields);
    }

    pub fn set(e: *Event, comptime id: bind.Id, comptime name: []const u8, v: Value) void {
        std.debug.assert(isA(e.shape, comptime shapeIndex(id)));
        e.fields[comptime slot(id, name)] = v;
    }

    pub fn value(e: *const Event) Value {
        return .{ .object = e.object };
    }
};

/// A stop on an event's way.
pub const Step = struct {
    at: union(enum) { node: NodeId, object: *js.Object },
    /// What it takes for the target: what is in a shadow tree looks like the element outside of it.
    target: *js.Object,
    /// It is itself what it takes for the target.
    is_target: bool = false,
    /// It is the top of a closed shadow tree, or a slot in one that the step before is assigned to.
    closed: bool = false,
    closed_slot: bool = false,
    /// What happens there is not shown to code that only looks at the window.
    in_shadow: bool = false,
    /// The same for `relatedTarget`, where the event has one that is a node.
    related: ?Value = null,
};

/// Where each interface keeps its `relatedTarget`.
const related_slots = blk: {
    var r: [shapes.len]?u8 = @splat(null);
    for (shapes, 0..) |_, i| {
        var x: ?u8 = i;
        while (x) |k| : (x = parents[k]) for (shapes[k].fields, 0..) |f, n| if (std.mem.eql(u8, f[0], "relatedTarget")) {
            r[i] = starts[k] + n;
        };
    }
    break :blk r;
};

fn blank(rt: *Runtime, k: FieldKind) Value {
    return switch (k) {
        .long, .double => .{ .number = 0 },
        .boolean => .{ .bool = false },
        .string => .{ .string = rt.empty_string },
        .any, .window, .ports, .transfer, .target, .element => .null,
        .given, .required, .form => .undefined,
    };
}

fn make(w: *World, shape: u8, proto: *js.Object, kind: *js.string.String) Error!*Event {
    try w.rt.heap.root(&kind.cell);
    const no_ports: Value = if (shape == comptime shapeIndex(.MessageEvent)) try bind.frozen(w.rt, &.{}) else .null;
    const fields = try w.a.alloc(Value, starts[shape] + shapes[shape].fields.len);
    var s: ?u8 = shape;
    while (s) |x| : (s = parents[x]) for (shapes[x].fields, 0..) |f, i| {
        fields[starts[x] + i] = if (f[1] == .ports) no_ports else blank(w.rt, f[1]);
    };
    const e = try bind.make(Event, w, proto, .{ .world = w, .shape = shape, .kind = kind, .fields = fields, .time = w.time() });
    const g = w.is_trusted orelse blk2: {
        const f = try js.function.newNative(w.rt, get, "get isTrusted", 0, @intFromEnum(Get.isTrusted), &.{});
        w.is_trusted = f;
        break :blk2 f;
    };
    try e.object.putAccessor(w.rt, try bind.keyOf(w.rt, "isTrusted"), g, null, .{ .enumerable = true });
    return e;
}

/// `v` as a field of kind `k` holds it; not given, it is the kind's nothing.
fn convert(rt: *Runtime, k: FieldKind, v: Value) Error!Value {
    if (v == .undefined) return if (k == .ports) bind.frozen(rt, &.{}) else blank(rt, k);
    return switch (k) {
        .long => bind.number(try bind.long(rt, v)),
        .double => bind.number(try bind.finite(rt, v)),
        .boolean => bind.boolean(rt.toBoolean(v)),
        .string => .{ .string = try rt.toStr(v) },
        .any, .given, .required => v,
        .target => if (v.isNullish()) .null else if (bind.ofRuntime(rt).baseOf(v) != null) v else rt.throwType("member relatedTarget is not of type 'EventTarget'", .{}),
        .element => if (v.isNullish()) .null else if (bind.cast(world.Wrap, v)) |x| (if (bind.ofRuntime(rt).doc.get(x.id).kind == .element) v else rt.throwType("member submitter is not of type 'HTMLElement'", .{})) else rt.throwType("member submitter is not of type 'HTMLElement'", .{}),
        .transfer => if (v.isNullish()) .null else if (@import("transfer.zig").isTransfer(v)) v else rt.throwType("member dataTransfer is not of type 'DataTransfer'", .{}),
        .form => if (@import("blob.zig").isForm(v)) v else rt.throwType("member formData is not of type 'FormData'", .{}),
        .ports => blk: {
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(rt.gpa);
            try bind.sequence(rt, v, &list);
            for (list.items) |x| if (!@import("message.zig").isPort(x)) return rt.throwType("member ports is not of type 'MessagePort'", .{});
            break :blk try bind.frozen(rt, list.items);
        },
        .window => if (v.isNullish()) .null else if (v == .object and (v.object == rt.realm.global or v.object == rt.realm.global_this)) v else rt.throwType("member view is not of type Window", .{}),
    };
}

pub const Init = struct { bubbles: bool = false, cancelable: bool = false, composed: bool = false };

/// An event of the browser's own. Rooted.
pub fn create(w: *World, comptime id: bind.Id, kind: []const u8, o: Init) Error!*Event {
    const k = try w.rt.intern(.{ .latin1 = kind });
    const e = try make(w, comptime shapeIndex(id), w.protos.get(id).?, k);
    e.bubbles = o.bubbles;
    e.cancelable = o.cancelable;
    e.composed = o.composed;
    e.trusted = true;
    return e;
}

/// For `document.createEvent`: an event that `initEvent` has yet to make ready. Null when the
/// standard's list does not have `name`.
pub fn createLegacy(w: *World, name: []const u8) Error!?*Event {
    const map = std.StaticStringMap(bind.Id).initComptime(.{
        .{ "customevent", .CustomEvent },     .{ "event", .Event },             .{ "events", .Event },       .{ "htmlevents", .Event },
        .{ "svgevents", .Event },             .{ "uievent", .UIEvent },         .{ "uievents", .UIEvent },   .{ "mouseevent", .MouseEvent },
        .{ "mouseevents", .MouseEvent },      .{ "keyboardevent", .KeyboardEvent }, .{ "focusevent", .FocusEvent }, .{ "messageevent", .MessageEvent },
        .{ "hashchangeevent", .HashChangeEvent }, .{ "compositionevent", .CompositionEvent },
        .{ "beforeunloadevent", .BeforeUnloadEvent }, .{ "dragevent", .DragEvent },
    });
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    const id = map.get(std.ascii.lowerString(&buf, name)) orelse return null;
    for (shapes, 0..) |s, i| if (s.id == id) {
        const e = try make(w, @intCast(i), w.protos.get(id).?, w.rt.empty_string);
        e.ready = false;
        return e;
    };
    unreachable;
}

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const shape: u8 = @intCast(c.native().magic);
    const proto = try bind.protoFor(w, c, shapes[shape].id);
    try rt.heap.root(&proto.cell);
    try bind.need(rt, c, 1);
    const kind = try rt.internString(try rt.toStr(c.args[0]));
    const e = try make(w, shape, proto, kind);
    const d = c.arg(1);
    if (!d.isNullish() and d != .object) return rt.throwType("The event's init dictionary is not an object", .{});
    if (d != .object and !has_required[shape]) return e.value();
    e.bubbles = try bind.flag(rt, d, "bubbles");
    e.cancelable = try bind.flag(rt, d, "cancelable");
    e.composed = try bind.flag(rt, d, "composed");
    var s: ?u8 = shape;
    while (s) |x| : (s = parents[x]) for (shapes[x].fields, 0..) |f, i| {
        const v = try bind.member(rt, d, f[0]);
        if (v == .undefined) {
            if (f[1] == .required or f[1] == .form) return rt.throwType("required member {s} is undefined", .{f[0]});
            continue;
        }
        e.fields[starts[x] + i] = try convert(rt, f[1], v);
    };
    return e.value();
}

fn getField(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    const m = c.native().magic;
    if (!isA(e.shape, @intCast(m >> 8))) return rt.throwType("Illegal invocation", .{});
    return e.fields[m & 255];
}

const Get = enum { type, target, srcElement, currentTarget, eventPhase, bubbles, cancelable, defaultPrevented, composed, timeStamp, cancelBubble, returnValue, isTrusted };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    return switch (@as(Get, @enumFromInt(c.native().magic))) {
        .type => .{ .string = e.kind },
        .target, .srcElement => if (e.target) |o| .{ .object = o } else .null,
        .currentTarget => if (e.current) |o| .{ .object = o } else .null,
        .eventPhase => bind.number(@intFromEnum(e.phase)),
        .bubbles => bind.boolean(e.bubbles),
        .cancelable => bind.boolean(e.cancelable),
        .defaultPrevented => bind.boolean(e.canceled),
        .composed => bind.boolean(e.composed),
        .isTrusted => bind.boolean(e.trusted),
        .timeStamp => bind.number(e.time),
        .cancelBubble => bind.boolean(e.stopped),
        .returnValue => bind.boolean(!e.canceled),
    };
}

/// Of a mouse, a pointer or a wheel.
pub fn isMouse(e: *const Event) bool {
    return isA(e.shape, comptime shapeIndex(.MouseEvent));
}

const Spot = enum { x, y, pageX, pageY, offsetX, offsetY, layerX, layerY };

/// Places that follow from `clientX` and `clientY`.
fn spot(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    if (!isMouse(e)) return rt.throwType("Illegal invocation", .{});
    const w = e.world;
    const what: Spot = @enumFromInt(c.native().magic);
    const down = @intFromEnum(what) & 1 == 1;
    const at = e.fields[if (down) comptime slot(.MouseEvent, "clientY") else comptime slot(.MouseEvent, "clientX")].number;
    const scrolled = w.scroll[@intFromBool(down)];
    switch (what) {
        .x, .y => return bind.number(at),
        .pageX, .pageY, .layerX, .layerY => return bind.number(at + scrolled),
        .offsetX, .offsetY => {
            const o = e.target orelse return bind.number(at);
            const n = bind.cast(world.Wrap, .{ .object = o }) orelse return bind.number(at);
            const v = w.view orelse return bind.number(at);
            const r = try v.rect(n.id);
            return bind.number(at + scrolled - @as(f64, if (down) r.y else r.x));
        },
    }
}

fn cancel(e: *Event) void {
    if (e.cancelable and !e.in_passive) e.canceled = true;
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    const on = rt.toBoolean(c.arg(0));
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .cancelBubble => if (on) {
            e.stopped = true;
        },
        .returnValue => if (!on) cancel(e),
        else => unreachable,
    }
    return .undefined;
}

const Act = enum { stopPropagation, stopImmediatePropagation, preventDefault };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .stopPropagation => e.stopped = true,
        .stopImmediatePropagation => {
            e.stopped = true;
            e.stopped_now = true;
        },
        .preventDefault => cancel(e),
    }
    return .undefined;
}

fn isAt(e: *const Event, s: Step) bool {
    const o = e.current orelse return false;
    return switch (s.at) {
        .node => |id| if (bind.cast(world.Wrap, .{ .object = o })) |x| x.id == id else false,
        .object => |x| x == o,
    };
}

fn composedPath(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    const out = try rt.newArray(&.{});
    try rt.tick(e.path.len);
    // The trees that are closed to the listener are left out, as they were when the event set off.
    var here: usize = 0;
    var level: isize = 0;
    var i = e.path.len;
    while (i > 0) {
        i -= 1;
        const s = e.path[i];
        if (s.closed) level += 1;
        if (isAt(e, s)) {
            here = i;
            break;
        }
        if (s.closed_slot) level -= 1;
    }
    var first = here;
    var now = level;
    var most = level;
    const seen = try e.world.a.alloc(bool, e.path.len);
    defer e.world.a.free(seen);
    @memset(seen, false);
    if (seen.len > 0) seen[here] = true;
    while (first > 0) {
        first -= 1;
        const s = e.path[first];
        if (s.closed) now += 1;
        if (now <= most) seen[first] = true;
        if (s.closed_slot) {
            now -= 1;
            most = @min(most, now);
        }
    }
    now = level;
    most = level;
    for (e.path, seen, 0..) |s, *x, at| if (at > here) {
        if (s.closed_slot) now += 1;
        if (now <= most) x.* = true;
        if (s.closed) {
            now -= 1;
            most = @min(most, now);
        }
    };
    var n: u32 = 0;
    for (e.path, seen) |s, shown| {
        if (!shown) continue;
        const v: Value = switch (s.at) {
            .node => |id| try e.world.value(id),
            .object => |o| .{ .object = o },
        };
        try out.put(rt, .{ .index = n }, v, .all);
        n += 1;
    }
    return .{ .object = out };
}

fn again(e: *Event, c: *const Call, kind: *js.string.String) void {
    const rt = e.world.rt;
    e.kind = kind;
    e.bubbles = rt.toBoolean(c.arg(1));
    e.cancelable = rt.toBoolean(c.arg(2));
    e.ready = true;
    e.stopped = false;
    e.stopped_now = false;
    e.canceled = false;
    e.trusted = false;
    e.target = null;
}

fn kindOfField(comptime id: bind.Id, comptime name: []const u8) FieldKind {
    var i: ?u8 = shapeIndex(id);
    while (i) |x| : (i = parents[x]) for (shapes[x].fields) |f| if (std.mem.eql(u8, f[0], name)) return f[1];
    unreachable;
}

/// `initMouseEvent` and the like: the event's name, two flags, then `fields`.
fn initLong(comptime id: bind.Id, comptime fields: []const []const u8) js.NativeFn {
    return struct {
        fn f(rt: *Runtime, c: *const Call) Error!Value {
            const e = try bind.self(Event, rt, c);
            if (!isA(e.shape, comptime shapeIndex(id))) return rt.throwType("Illegal invocation", .{});
            try bind.need(rt, c, 1);
            const kind = try rt.internString(try rt.toStr(c.args[0]));
            try rt.heap.root(&kind.cell);
            var v: [fields.len]Value = undefined;
            inline for (fields, 0..) |n, i| {
                v[i] = try convert(rt, comptime kindOfField(id, n), c.arg(i + 3));
                try rt.rootValue(v[i]);
            }
            if (e.dispatching) return .undefined;
            again(e, c, kind);
            inline for (fields, 0..) |n, i| e.set(id, n, v[i]);
            return .undefined;
        }
    }.f;
}

fn initEvent(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    try bind.need(rt, c, 1);
    const kind = try rt.internString(try rt.toStr(c.args[0]));
    if (e.dispatching) return .undefined;
    again(e, c, kind);
    if (c.native().magic == 1) {
        if (!isA(e.shape, comptime shapeIndex(.CustomEvent))) return rt.throwType("Illegal invocation", .{});
        e.set(.CustomEvent, "detail", if (c.args.len > 3) c.args[3] else .null);
    }
    return .undefined;
}

fn getModifierState(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Event, rt, c);
    if (!isA(e.shape, comptime shapeIndex(.UIEvent))) return rt.throwType("Illegal invocation", .{});
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    inline for (.{ .{ "Control", "ctrlKey" }, .{ "Shift", "shiftKey" }, .{ "Alt", "altKey" }, .{ "Meta", "metaKey" } }) |m|
        if (std.mem.eql(u8, t.s, m[0])) return e.fields[comptime slot(.UIEvent, m[1])];
    return bind.boolean(false);
}

// ---- targets ----------------------------------------------------------------------------------------

/// A plain `new EventTarget()`, or a script's class that extends it.
pub const Plain = struct { world: *World, base: bind.Base = .{} };

fn constructTarget(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const p = try bind.make(Plain, w, try bind.protoFor(w, c, .EventTarget), .{ .world = w });
    return .{ .object = p.base.object };
}

fn targetOf(rt: *Runtime, c: *const Call) Error!*bind.Base {
    const w = bind.ofRuntime(rt);
    if (c.this.isNullish()) return &w.window;
    return w.baseOf(c.this) orelse rt.throwType("Illegal invocation", .{});
}

fn isWindowLike(w: *World, b: *const bind.Base) bool {
    if (b == &w.window) return true;
    const x = bind.cast(world.Wrap, .{ .object = b.object }) orelse return false;
    return x.id == dom.Document.root or w.doc.isHtml(x.id, .html) or w.doc.isHtml(x.id, .body);
}

fn addEventListener(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const b = try targetOf(rt, c);
    try bind.need(rt, c, 2);
    const kind = try rt.internString(try rt.toStr(c.args[0]));
    try rt.heap.root(&kind.cell);
    const o = c.arg(2);
    var l: Listener = .{ .kind = kind, .callback = null, .serial = 0 };
    if (o == .object) {
        l.capture = try bind.flag(rt, o, "capture");
        l.once = try bind.flag(rt, o, "once");
        const p = try bind.member(rt, o, "passive");
        l.passive = if (p == .undefined) passiveByDefault(w, b, kind) else rt.toBoolean(p);
        const s = try bind.member(rt, o, "signal");
        if (s != .undefined) {
            const signal = bind.cast(abort.Signal, s) orelse return rt.throwType("member signal is not of type AbortSignal", .{});
            if (signal.aborted) return .undefined;
            l.signal = s.object;
        }
    } else {
        l.capture = rt.toBoolean(o);
        l.passive = passiveByDefault(w, b, kind);
    }
    const f = c.args[1];
    if (f.isNullish()) return .undefined;
    if (f != .object) return rt.throwType("The listener is not an object", .{});
    l.callback = f.object;
    for (b.listeners.items) |x| if (!x.handler and x.kind == kind and x.callback == f.object and x.capture == l.capture and !gone(&x)) return .undefined;
    try rt.tick(b.listeners.items.len / 16);
    try add(w, b, l);
    return .undefined;
}

fn passiveByDefault(w: *World, b: *const bind.Base, kind: *js.string.String) bool {
    for ([_][]const u8{ "touchstart", "touchmove", "wheel", "mousewheel" }) |n| if (kind.flat().eqlAscii(n)) return isWindowLike(w, b);
    return false;
}

/// Whether anyone on the way of a wheel event from `to` could stop it.
pub fn mayCancel(w: *World, e: *const Event, to: dom.NodeId) Error!bool {
    var x = to;
    while (true) {
        if (x != dom.none and w.doc.attr(x, "onwheel") != null) return true;
        const b: *const bind.Base = if (x == dom.none) &w.window else if (x < w.wraps.items.len and w.wraps.items[x] != null) &w.wraps.items[x].?.base else {
            x = shadow.above(w.doc, x);
            continue;
        };
        try w.rt.tick(1 + b.listeners.items.len);
        for (b.listeners.items) |l| if (l.kind == e.kind and !l.passive) return true;
        if (x == dom.none) return false;
        x = shadow.above(w.doc, x);
    }
}

fn gone(l: *const Listener) bool {
    const s = l.signal orelse return false;
    return bind.cast(abort.Signal, .{ .object = s }).?.aborted;
}

fn add(w: *World, b: *bind.Base, l: Listener) Error!void {
    w.serial += 1;
    var x = l;
    x.serial = w.serial;
    try b.listeners.append(w.a, x);
}

fn removeEventListener(rt: *Runtime, c: *const Call) Error!Value {
    const b = try targetOf(rt, c);
    try bind.need(rt, c, 2);
    const kind = try rt.internString(try rt.toStr(c.args[0]));
    const o = c.arg(2);
    const capture = if (o == .object) try bind.flag(rt, o, "capture") else rt.toBoolean(o);
    if (c.args[1] != .object) return .undefined;
    for (b.listeners.items, 0..) |l, i| if (!l.handler and l.kind == kind and l.callback == c.args[1].object and l.capture == capture) {
        _ = b.listeners.orderedRemove(i);
        break;
    };
    return .undefined;
}

fn dispatchEvent(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const b = try targetOf(rt, c);
    const e = bind.cast(Event, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'Event'", .{});
    if (e.dispatching or !e.ready) return exception.throw(w, .InvalidStateError, "The event is already being dispatched", .{});
    e.trusted = false;
    return bind.boolean(try dispatch(w, e, b.object));
}

pub fn handlerOf(b: *const bind.Base, kind: *js.string.String) ?*Listener {
    for (b.listeners.items) |*l| if (l.handler and l.kind == kind) return l;
    return null;
}

/// The value of an `on…` property that has no attribute.
pub fn handler(b: *const bind.Base, kind: *js.string.String) Value {
    const l = handlerOf(b, kind) orelse return .null;
    return if (l.callback) |o| .{ .object = o } else .null;
}

/// Another function takes the place of the one before. Null gives the place up.
pub fn setHandler(w: *World, b: *bind.Base, kind: *js.string.String, v: Value) Error!void {
    if (v == .object) return putHandler(w, b, kind, v.object, null);
    for (b.listeners.items, 0..) |l, i| if (l.handler and l.kind == kind) {
        _ = b.listeners.orderedRemove(i);
        return;
    };
}

/// The same with the text of an attribute.
pub fn setSource(w: *World, b: *bind.Base, kind: *js.string.String, s: *js.string.String) Error!void {
    return putHandler(w, b, kind, null, s);
}

fn putHandler(w: *World, b: *bind.Base, kind: *js.string.String, f: ?*js.Object, s: ?*js.string.String) Error!void {
    if (handlerOf(b, kind)) |l| {
        l.callback = f;
        l.source = s;
        return;
    }
    try add(w, b, .{ .kind = kind, .callback = f, .source = s, .serial = 0, .handler = true, .passive = passiveByDefault(w, b, kind) });
}

// ---- dispatch ---------------------------------------------------------------------------------------

/// Send `e` to `target` and along its path. False when a listener called `preventDefault`.
pub fn dispatch(w: *World, e: *Event, target: *js.Object) Error!bool {
    const rt = w.rt;
    if (w.dispatching >= policy.limits.nested_events) return rt.throwRange("Too many nested events", .{});
    w.dispatching += 1;
    defer w.dispatching -= 1;
    const roots = rt.heap.mark();
    defer rt.heap.release(roots);
    try rt.heap.root(&e.object.cell);
    try rt.heap.root(&target.cell);
    const pinned = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(pinned);

    var path: std.ArrayList(Step) = .empty;
    defer path.deinit(w.a);
    const related = if (related_slots[e.shape]) |i| (if (bind.cast(world.Wrap, e.fields[i])) |x| x.id else dom.none) else dom.none;
    if (related != dom.none) _ = try w.pin(related);
    if (bind.cast(world.Wrap, .{ .object = target })) |x| if (w.doc.shadows.count() > 0) {
        // Moving within an element is nothing to those outside of it.
        if (!try throughTrees(w, e, x.id, related, &path)) {
            if (shadow.isInShadow(w.doc, related)) e.fields[related_slots[e.shape].?] = .null;
            return !e.canceled;
        }
    } else {
        var id = x.id;
        while (id != dom.none) : (id = w.doc.get(id).parent) {
            try rt.tick(1);
            try path.append(w.a, .{ .at = .{ .node = try w.pin(id) }, .target = target, .is_target = id == x.id });
            if (id == dom.Document.root) try window_(w, e, &path, target, null);
        }
    } else try path.append(w.a, .{ .at = .{ .object = target }, .target = target, .is_target = true, .related = if (related == dom.none) null else try w.value(shadow.retarget(w.doc, related, dom.Document.root)) });

    // Who sends an event is not told of what is in a shadow tree.
    const last = path.items[path.items.len - 1];
    const seen = bind.cast(world.Wrap, .{ .object = last.target });
    const hidden = w.doc.shadows.count() > 0 and seen != null and (shadow.isInShadow(w.doc, seen.?.id) or
        if (last.related) |r| (if (bind.cast(world.Wrap, r)) |x| shadow.isInShadow(w.doc, x.id) else false) else false);

    e.dispatching = true;
    e.target = target;
    e.path = path.items;
    defer rest(e);
    const activation = if (w.activation) |a| try a.begin(w, e, path.items) else null;
    try walk(w, e, path.items);
    if (activation) |x| {
        // The event is done, and may be sent again, before its click does anything.
        rest(e);
        settle(e, last, hidden);
        try w.activation.?.end(w, e, x, target);
    } else settle(e, last, hidden);
    return !e.canceled;
}

/// Loading a picture or a script in the page is no news to the window.
fn window_(w: *World, e: *const Event, path: *std.ArrayList(Step), target: *js.Object, related: ?Value) Error!void {
    if (e.kind.flat().eqlAscii("load")) return;
    try path.append(w.a, .{ .at = .{ .object = w.rt.realm.global }, .target = target, .related = related });
}

fn isClosed(d: *const dom.Document, root: NodeId) bool {
    const h = d.hostOf(root);
    return h != dom.none and d.shadows.get(h).?.closed;
}

/// The way of an event through slots and out of shadow trees (DOM §2.9). False when it would not
/// be seen to go anywhere.
fn throughTrees(w: *World, e: *const Event, start: NodeId, related: NodeId, path: *std.ArrayList(Step)) Error!bool {
    const d = w.doc;
    const Seen = struct {
        fn f(x: *World, r: NodeId, from: NodeId) Error!?Value {
            return if (r == dom.none) null else try x.value(shadow.retarget(x.doc, r, from));
        }
    };
    if (related != dom.none and related != start and shadow.retarget(d, related, start) == start) return false;
    const top = d.topOf(start);
    var in_shadow = d.hostOf(top) != dom.none;
    var target = start;
    var object = (try w.wrap(start)).base.object;
    var other = try Seen.f(w, related, start);
    try path.append(w.a, .{ .at = .{ .node = try w.pin(start) }, .target = object, .is_target = true, .related = other, .closed = isClosed(d, start), .in_shadow = in_shadow });
    var at = start;
    while (true) {
        try w.rt.tick(1);
        try w.worked();
        const shown_by = shadow.slotOf(d, at);
        var up = shown_by;
        if (up == dom.none) up = d.get(at).parent;
        const same_tree = shown_by == dom.none and up != dom.none;
        if (up == dom.none) {
            up = d.hostOf(at);
            if (up == dom.none or !e.composed and at == top) return true;
        }
        var is_target = false;
        if (!same_tree) {
            in_shadow = shadow.isInShadow(d, up);
            const r = shadow.retarget(d, target, up);
            if (related != dom.none) other = try Seen.f(w, related, up);
            if (r != target) {
                if (related != dom.none and shadow.retarget(d, related, up) == up) return true;
                target = up;
                object = (try w.wrap(up)).base.object;
                is_target = true;
            }
        }
        try path.append(w.a, .{ .at = .{ .node = try w.pin(up) }, .target = object, .is_target = is_target, .related = other, .closed = isClosed(d, up), .closed_slot = shown_by != dom.none and isClosed(d, d.topOf(up)), .in_shadow = in_shadow });
        if (up == dom.Document.root) try window_(w, e, path, object, other);
        at = up;
    }
}

/// What the event says once it is over.
fn settle(e: *Event, last: Step, hidden: bool) void {
    e.target = if (hidden) null else last.target;
    const i = related_slots[e.shape] orelse return;
    if (hidden) e.fields[i] = .null else if (last.related) |r| e.fields[i] = r;
}

fn rest(e: *Event) void {
    e.dispatching = false;
    e.path = &.{};
    e.current = null;
    e.phase = .none;
    e.stopped = false;
    e.stopped_now = false;
}

fn walk(w: *World, e: *Event, path: []const Step) Error!void {
    var i = path.len;
    while (i > 0) {
        if (e.stopped) return;
        i -= 1;
        e.phase = if (path[i].is_target) .at_target else .capturing;
        try invoke(w, e, path[i], true);
    }
    for (path) |s| {
        if (e.stopped) return;
        if (!s.is_target and !e.bubbles) continue;
        e.phase = if (s.is_target) .at_target else .bubbling;
        try invoke(w, e, s, false);
    }
}

fn invoke(w: *World, e: *Event, at: Step, capture: bool) Error!void {
    if (try listeners(w, e, at, capture) or !e.trusted) return;
    const kind = e.kind;
    const old: []const u8 = inline for (.{
        .{ "animationend", "webkitAnimationEnd" },
        .{ "animationiteration", "webkitAnimationIteration" },
        .{ "animationstart", "webkitAnimationStart" },
        .{ "transitionend", "webkitTransitionEnd" },
    }) |x| {
        if (kind.flat().eqlAscii(x[0])) break x[1];
    } else return;
    const roots = w.rt.heap.mark();
    defer w.rt.heap.release(roots);
    try w.rt.heap.root(&kind.cell);
    e.kind = try w.rt.intern(.{ .latin1 = old });
    defer e.kind = kind;
    _ = try listeners(w, e, at, capture);
}

/// DOM, "inner invoke". Whether any listener there is for events of this type.
fn listeners(w: *World, e: *Event, at: Step, capture: bool) Error!bool {
    const rt = w.rt;
    e.target = at.target;
    if (at.related) |r| e.fields[related_slots[e.shape].?] = r;
    const b: *bind.Base = switch (at.at) {
        // A node no script has seen has no listeners, unless its markup names one.
        .node => |id| if (id < w.wraps.items.len and w.wraps.items[id] != null)
            &w.wraps.items[id].?.base
        else if (handlers.written(w, id, e.kind)) &(try w.wrap(id)).base else return false,
        .object => |o| w.baseOf(.{ .object = o }).?,
    };
    if (b.listeners.items.len == 0) return false;
    const roots = rt.heap.mark();
    defer rt.heap.release(roots);
    try rt.heap.root(&b.object.cell);
    try rt.tick(b.listeners.items.len);

    // Listeners added from here on wait for the next event; removed ones are not called.
    var list: std.ArrayList(Listener) = .empty;
    defer list.deinit(w.a);
    var any = false;
    for (b.listeners.items) |l| if (l.kind == e.kind) {
        any = true;
        if (l.capture != capture) continue;
        if (l.callback) |o| try rt.heap.root(&o.cell);
        try list.append(w.a, l);
    };
    e.current = b.object;
    for (list.items) |was| {
        const i = for (b.listeners.items, 0..) |l, i| {
            if (l.serial == was.serial) break i;
        } else continue;
        try rt.tick(1);
        const l = b.listeners.items[i];
        if (gone(&l)) {
            _ = b.listeners.orderedRemove(i);
            continue;
        }
        const f = (if (l.source != null) try handlers.current(w, b, l.kind) else l.callback) orelse continue;
        try rt.heap.root(&f.cell);
        if (l.once) _ = b.listeners.orderedRemove(i);
        e.in_passive = l.passive;
        defer e.in_passive = false;
        const outer = w.event;
        w.event = if (at.in_shadow) null else e.object;
        defer w.event = outer;
        if (l.handler) {
            try callHandler(w, e, f, b);
        } else if (f.flags.callable) {
            _ = try w.callback(.{ .object = f }, .{ .object = b.object }, &.{e.value()});
        } else {
            _ = try w.callMember(f, "handleEvent", &.{e.value()});
        }
        if (e.stopped_now) break;
    }
    return any;
}

/// HTML §8.1.8.1, the event handler processing algorithm.
fn callHandler(w: *World, e: *Event, f: *js.Object, b: *bind.Base) Error!void {
    if (!f.flags.callable) return;
    const failed = b == &w.window and isA(e.shape, comptime shapeIndex(.ErrorEvent)) and e.kind.flat().eqlAscii("error");
    const args: []const Value = if (failed) &.{
        e.fields[comptime slot(.ErrorEvent, "message")], e.fields[comptime slot(.ErrorEvent, "filename")],
        e.fields[comptime slot(.ErrorEvent, "lineno")],  e.fields[comptime slot(.ErrorEvent, "colno")],
        e.fields[comptime slot(.ErrorEvent, "error")],
    } else &.{e.value()};
    const r = try w.callback(.{ .object = f }, .{ .object = b.object }, args) orelse return;
    if (r == .bool and r.bool == failed) cancel(e);
}

pub const interfaces = blk: {
    @setEvalBranchQuota(20_000);
    const base = [_]bind.Interface{.{
        .id = .EventTarget,
        .construct = constructTarget,
        .methods = &.{
            .{ .name = "addEventListener", .f = addEventListener, .len = 2 },
            .{ .name = "removeEventListener", .f = removeEventListener, .len = 2 },
            .{ .name = "dispatchEvent", .f = dispatchEvent, .len = 1 },
        },
    }};
    var out: [shapes.len]bind.Interface = undefined;
    for (shapes, 0..) |s, i| {
        var fields: [s.fields.len]bind.Attribute = undefined;
        for (s.fields, 0..) |f, k| fields[k] = .{ .name = f[0], .get = getField, .magic = i << 8 | (starts[i] + k) };
        const own = fields ++ if (s.id == .MouseEvent) blk2: {
            var more: [std.enums.values(Spot).len]bind.Attribute = undefined;
            for (std.enums.values(Spot), 0..) |x, k| more[k] = .{ .name = @tagName(x), .get = spot, .magic = @intFromEnum(x) };
            break :blk2 more;
        } else [_]bind.Attribute{};
        out[i] = .{ .id = s.id, .parent = s.parent, .construct = construct, .construct_magic = i, .len = 1, .attributes = &own };
    }
    var attributes: [@typeInfo(Get).@"enum".field_names.len - 1]bind.Attribute = undefined;
    for (@typeInfo(Get).@"enum".field_names[0..attributes.len], 0..) |n, i| {
        const writable = std.mem.eql(u8, n, "cancelBubble") or std.mem.eql(u8, n, "returnValue");
        attributes[i] = .{ .name = n, .get = get, .set = if (writable) set else null, .magic = i };
    }
    const all = attributes;
    out[0].attributes = &all;
    out[0].methods = &.{
        .{ .name = "stopPropagation", .f = act, .magic = @intFromEnum(Act.stopPropagation) },
        .{ .name = "stopImmediatePropagation", .f = act, .magic = @intFromEnum(Act.stopImmediatePropagation) },
        .{ .name = "preventDefault", .f = act, .magic = @intFromEnum(Act.preventDefault) },
        .{ .name = "composedPath", .f = composedPath },
        .{ .name = "initEvent", .f = initEvent, .len = 1 },
    };
    out[0].constants = &.{ .{ "NONE", 0 }, .{ "CAPTURING_PHASE", 1 }, .{ "AT_TARGET", 2 }, .{ "BUBBLING_PHASE", 3 } };
    out[shapeIndex(.CustomEvent)].methods = &.{.{ .name = "initCustomEvent", .f = initEvent, .len = 1, .magic = 1 }};
    const modifier: bind.Method = .{ .name = "getModifierState", .f = getModifierState, .len = 1 };
    const keys = [_][]const u8{ "ctrlKey", "altKey", "shiftKey", "metaKey" };
    out[shapeIndex(.UIEvent)].methods = &.{.{ .name = "initUIEvent", .f = initLong(.UIEvent, &.{ "view", "detail" }), .len = 1 }};
    out[shapeIndex(.MouseEvent)].methods = &.{ modifier, .{ .name = "initMouseEvent", .f = initLong(.MouseEvent, &([_][]const u8{ "view", "detail", "screenX", "screenY", "clientX", "clientY" } ++ keys ++ [_][]const u8{ "button", "relatedTarget" })), .len = 1 } };
    out[shapeIndex(.KeyboardEvent)].methods = &.{ modifier, .{ .name = "initKeyboardEvent", .f = initLong(.KeyboardEvent, &([_][]const u8{ "view", "key", "location" } ++ keys)), .len = 1 } };
    out[shapeIndex(.WheelEvent)].constants = &.{ .{ "DOM_DELTA_PIXEL", 0 }, .{ "DOM_DELTA_LINE", 1 }, .{ "DOM_DELTA_PAGE", 2 } };
    break :blk base ++ out;
};
