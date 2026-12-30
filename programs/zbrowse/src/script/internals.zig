//! `ElementInternals` (HTML §4.13.7): what a custom element tells the browser of itself, and custom
//! elements as form controls.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const custom = @import("custom.zig");
const element = @import("element.zig");
const exception = @import("exception.zig");
const forms = @import("forms.zig");
const reflect = @import("reflect.zig");
const shadow = @import("shadow.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;
const Fault = forms.Fault;

pub const Internals = struct {
    world: *World,
    object: *js.Object = undefined,
    id: NodeId,
    /// A string, a `File`, a `FormData` of its own, or null for nothing to send.
    value: Value = .null,
    faults: std.EnumSet(Fault) = .empty,
    /// Owned, from the world's allocator.
    message: []const u8 = "",
    states: ?*js.Object = null,
    /// `role` and the `aria…` properties: defaults for a reader of the page's meaning.
    aria: [reflect.aria_names.len]Value = @splat(.null),

    pub fn trace(i: *Internals, h: *js.Heap) void {
        h.visitValue(i.value);
        if (i.states) |o| h.visit(&o.cell);
        for (i.aria) |v| h.visitValue(v);
        i.world.keepTree(h, i.id);
    }

    pub fn deinit(i: *Internals) void {
        i.world.a.free(i.message);
    }
};

/// Those of a form-associated custom element, once it has asked for them.
pub fn of(w: *const World, id: NodeId) ?*Internals {
    if (id >= w.wraps.items.len) return null;
    const x = w.wraps.items[id] orelse return null;
    return bind.cast(Internals, .{ .object = x.extra.get(.internals) orelse return null });
}

fn attach(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const d = custom.definitionOf(w, w.doc.get(id).data) orelse
        return exception.throw(w, .NotSupportedError, "Unable to attach ElementInternals to non-custom elements", .{});
    if (d.no_internals) return exception.throw(w, .NotSupportedError, "ElementInternals is disabled by disabledFeatures", .{});
    const x = try w.wrap(id);
    if (x.extra.get(.internals) != null) return exception.throw(w, .NotSupportedError, "ElementInternals for the specified element was already attached", .{});
    if (!x.begun) return exception.throw(w, .NotSupportedError, "The element is not a custom element yet", .{});
    const i = try bind.makeAs(Internals, w, .ElementInternals, .{ .world = w, .id = id });
    x.extra.set(.internals, i.object);
    return .{ .object = i.object };
}

/// `this`, which must be of a form-associated element.
fn control(rt: *Runtime, c: *const Call) Error!*Internals {
    const i = try bind.self(Internals, rt, c);
    if (i.world.doc.associated.contains(i.id)) return i;
    return exception.throw(i.world, .NotSupportedError, "The target element is not a form-associated custom element", .{});
}

fn setFormValue(rt: *Runtime, c: *const Call) Error!Value {
    try bind.need(rt, c, 1);
    const w = bind.ofRuntime(rt);
    _ = try bind.self(Internals, rt, c);
    const v = c.args[0];
    const own: Value = if (v.isNullish())
        .null
    else if (blob.isFile(v))
        v
    else if (bind.cast(blob.FormData, v)) |f| copy: {
        // What the page does to its own later is not sent.
        const mine = try blob.createForm(w);
        try mine.list.appendSlice(w.a, f.list.items);
        break :copy .{ .object = mine.object };
    } else text: {
        const t = try bind.text(rt, v);
        defer t.deinit();
        break :text try bind.string(rt, t.s);
    };
    try rt.rootValue(own);
    (try control(rt, c)).value = own;
    return .undefined;
}

fn setValidity(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    _ = try control(rt, c);
    const o = c.arg(0);
    if (!o.isNullish() and o != .object) return rt.throwType("parameter 1 is not of type 'ValidityStateFlags'", .{});
    var f: std.EnumSet(Fault) = .empty;
    // Read in the order of their names, as every dictionary is.
    inline for (.{ .badInput, .customError, .patternMismatch, .rangeOverflow, .rangeUnderflow, .stepMismatch, .tooLong, .tooShort, .typeMismatch, .valueMissing }) |k|
        if (try bind.flag(rt, o, @tagName(k))) f.insert(k);
    const t = if (c.arg(1) == .undefined) null else try bind.text(rt, c.arg(1));
    defer if (t) |x| x.deinit();
    const said = if (t) |x| x.s else "";
    if (f.count() > 0 and said.len == 0) return rt.throwType("The second argument should not be empty if one or more flags in the first argument are true", .{});
    const i = try control(rt, c);
    if (c.arg(2) != .undefined) {
        const a = bind.cast(world.Wrap, c.arg(2)) orelse return rt.throwType("parameter 3 is not of type 'HTMLElement'", .{});
        const n = w.doc.get(a.id);
        if (n.kind != .element or n.ns != .html) return rt.throwType("parameter 3 is not of type 'HTMLElement'", .{});
        var at = a.id;
        while (at != none and at != i.id) : (at = w.doc.parentOrHost(at)) try rt.tick(1);
        if (at == none) return exception.throw(w, .NotFoundError, "The anchor should be a shadow-including descendant of the target element", .{});
    }
    var one: std.ArrayList(u8) = .empty;
    errdefer one.deinit(w.a);
    if (f.count() > 0) try @import("forms.zig").oneBreak(w, &one, said);
    const own = try one.toOwnedSlice(w.a);
    w.a.free(i.message);
    i.message = own;
    i.faults = f;
    w.version += 1;
    return .undefined;
}

const Get = enum { form, labels, willValidate, validity, validationMessage, shadowRoot, states };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const what: Get = @enumFromInt(c.native().magic);
    switch (what) {
        .shadowRoot => {
            const i = try bind.self(Internals, rt, c);
            const s = w.doc.shadows.get(i.id) orelse return .null;
            return if (s.internal) w.value(s.root) else .null;
        },
        .states => {
            const i = try bind.self(Internals, rt, c);
            if (i.states == null) i.states = try newStates(w);
            return .{ .object = i.states.? };
        },
        else => {},
    }
    const i = try control(rt, c);
    return switch (what) {
        .form => w.value(forms.formOf(w.doc, i.id)),
        .labels => forms.labelsOf(w, i.id),
        .willValidate => bind.boolean(!forms.barred(w.doc, i.id)),
        .validity => forms.validityOf(w, i.id),
        .validationMessage => bind.string(rt, i.message),
        .shadowRoot, .states => unreachable,
    };
}

fn check(rt: *Runtime, c: *const Call) Error!Value {
    return bind.boolean(try forms.check(bind.ofRuntime(rt), (try control(rt, c)).id));
}

fn getAria(rt: *Runtime, c: *const Call) Error!Value {
    return (try bind.self(Internals, rt, c)).aria[c.native().magic];
}

fn setAria(rt: *Runtime, c: *const Call) Error!Value {
    const i = try bind.self(Internals, rt, c);
    const v = c.arg(0);
    if (v.isNullish()) {
        i.aria[c.native().magic] = .null;
        return .undefined;
    }
    const t = try bind.text(rt, v);
    defer t.deinit();
    i.aria[c.native().magic] = try bind.string(rt, t.s);
    return .undefined;
}

// ---- custom states ------------------------------------------------------------------------------------------

/// A `Set` of strings, with methods of its own for what changes it: style rules look at it.
fn newStates(w: *World) Error!*js.Object {
    const rt = w.rt;
    const d = try rt.gpa.create(js.object.MapData);
    d.* = .{};
    return js.Object.create(rt, w.protos.get(.CustomStateSet).?, .{ .set = d }) catch |e| {
        rt.gpa.destroy(d);
        return e;
    };
}

const Change = enum { add, delete, clear };

fn change(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (c.this != .object or c.this.object.data != .set) return rt.throwType("Illegal invocation", .{});
    const set = c.this.object.data.set;
    const what: Change = @enumFromInt(c.native().magic);
    if (what == .clear) {
        set.clear(rt);
        w.version += 1;
        return .undefined;
    }
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const v = try bind.string(rt, t.s);
    try rt.rootValue(v);
    w.version += 1;
    if (what == .delete) return .{ .bool = try set.delete(rt, v) };
    try set.put(rt, v, .undefined);
    return c.this;
}

/// Reading it is what reading any `Set` is.
pub fn install(w: *World) Error!void {
    const rt = w.rt;
    const to = w.protos.get(.CustomStateSet).?;
    const from = rt.realm.get(.set_prototype);
    for ([_][]const u8{ "has", "keys", "values", "entries", "forEach" }) |n| {
        const k = try bind.keyOf(rt, n);
        try to.put(rt, k, try from.get(rt, k), .all);
    }
    const size = (try from.getOwn(rt, try bind.keyOf(rt, "size"))).?;
    try to.putAccessor(rt, try bind.keyOf(rt, "size"), size.get, null, .{ .enumerable = true, .configurable = true });
    try to.put(rt, rt.sym(.iterator), try from.get(rt, rt.sym(.iterator)), .hidden);
}

/// For style rules: `:state(name)`.
pub fn hasState(ctx: *anyopaque, id: NodeId, name: []const u8) bool {
    const w: *World = @ptrCast(@alignCast(ctx));
    const i = of(w, id) orelse return false;
    const set = (i.states orelse return false).data.set;
    for (set.entries.items) |e| {
        w.doc.walked();
        if (!e.live) continue;
        const t = bind.text(w.rt, e.key) catch return false;
        defer t.deinit();
        if (std.mem.eql(u8, t.s, name)) return true;
    }
    return false;
}

// ---- tables -------------------------------------------------------------------------------------------------

fn getter(comptime g: Get) bind.Attribute {
    return .{ .name = @tagName(g), .get = get, .magic = @intFromEnum(g) };
}

const aria = blk: {
    var out: [reflect.aria_names.len]bind.Attribute = undefined;
    for (reflect.aria_names, &out, 0..) |n, *a, i| a.* = .{ .name = n, .get = getAria, .set = setAria, .magic = i };
    const found = out;
    break :blk found;
};

pub const element_methods = [_]bind.Method{.{ .name = "attachInternals", .f = attach }};

pub const interfaces = [_]bind.Interface{
    .{
        .id = .ElementInternals,
        .attributes = &([_]bind.Attribute{ getter(.form), getter(.labels), getter(.willValidate), getter(.validity), getter(.validationMessage), getter(.shadowRoot), getter(.states) } ++ aria),
        .methods = &.{
            .{ .name = "setFormValue", .f = setFormValue, .len = 1 },
            .{ .name = "setValidity", .f = setValidity },
            .{ .name = "checkValidity", .f = check },
            .{ .name = "reportValidity", .f = check },
        },
    },
    .{ .id = .CustomStateSet, .methods = &.{
        .{ .name = "add", .f = change, .len = 1, .magic = @intFromEnum(Change.add) },
        .{ .name = "delete", .f = change, .len = 1, .magic = @intFromEnum(Change.delete) },
        .{ .name = "clear", .f = change, .magic = @intFromEnum(Change.clear) },
    } },
};
