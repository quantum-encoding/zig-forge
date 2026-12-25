//! Proxy exotic objects (ECMA-262 section 10.5) with every invariant check.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Desc = v.Desc;
const Prop = v.Prop;
const Error = v.Error;

const Trap = struct { target: *Object, handler: Value, f: ?*Object };

fn trap(rt: *Runtime, o: *Object, name: []const u8) Error!Trap {
    try rt.checkStack();
    try rt.tick(1);
    const h = o.data.proxy.handler orelse
        return rt.throwType("Cannot perform '{s}' on a proxy that has been revoked", .{name});
    const t = o.data.proxy.target.?;
    // Revocation during the trap must not free either.
    try rt.heap.root(&h.cell);
    try rt.heap.root(&t.cell);
    const k: Key = .{ .string = try rt.intern(.{ .latin1 = name }) };
    return .{ .target = t, .handler = .{ .object = h }, .f = try h.getMethod(rt, k) };
}

fn broken(rt: *Runtime, name: []const u8, k: Key) Error {
    return rt.throwType("'{s}' on proxy: trap result for property '{f}' violates an invariant", .{ name, rt.fmtKey(k) });
}

pub fn getProto(rt: *Runtime, o: *Object) Error!?*Object {
    const t = try trap(rt, o, "getPrototypeOf");
    const f = t.f orelse return t.target.getProto(rt);
    const r = try rt.call(.{ .object = f }, t.handler, &.{.{ .object = t.target }});
    if (r != .object and r != .null) return rt.throwType("'getPrototypeOf' on proxy: trap returned neither object nor null", .{});
    if (try t.target.isExtensible(rt)) return r.asObject();
    if (try t.target.getProto(rt) != r.asObject()) return rt.throwType("'getPrototypeOf' on proxy: proxy target is non-extensible but the trap did not return its actual prototype", .{});
    return r.asObject();
}

pub fn setProto(rt: *Runtime, o: *Object, p: ?*Object) Error!bool {
    const t = try trap(rt, o, "setPrototypeOf");
    const f = t.f orelse return t.target.setProto(rt, p);
    if (!rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, Value.from(p) }))) return false;
    if (try t.target.isExtensible(rt)) return true;
    if (try t.target.getProto(rt) != p) return rt.throwType("'setPrototypeOf' on proxy: trap returned truish for setting a new prototype on the non-extensible proxy target", .{});
    return true;
}

pub fn isExtensible(rt: *Runtime, o: *Object) Error!bool {
    const t = try trap(rt, o, "isExtensible");
    const f = t.f orelse return t.target.isExtensible(rt);
    const r = rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{.{ .object = t.target }}));
    if (r != try t.target.isExtensible(rt)) return rt.throwType("'isExtensible' on proxy: trap result does not reflect extensibility of proxy target", .{});
    return r;
}

pub fn preventExtensions(rt: *Runtime, o: *Object) Error!bool {
    const t = try trap(rt, o, "preventExtensions");
    const f = t.f orelse return t.target.preventExtensions(rt);
    const r = rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{.{ .object = t.target }}));
    if (r and try t.target.isExtensible(rt)) return rt.throwType("'preventExtensions' on proxy: trap returned truish but the proxy target is extensible", .{});
    return r;
}

/// Flatten string values so descriptor comparison needs no allocation.
fn flatten(rt: *Runtime, x: ?Value) Error!void {
    if (x) |y| if (y == .string) {
        _ = try y.string.view(rt);
    };
}

pub fn getOwn(rt: *Runtime, o: *Object, k: Key) Error!?Prop {
    const t = try trap(rt, o, "getOwnPropertyDescriptor");
    const f = t.f orelse return t.target.getOwn(rt, k);
    const r = try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k) });
    if (r != .object and r != .undefined) return rt.throwType("'getOwnPropertyDescriptor' on proxy: trap returned neither object nor undefined for property '{f}'", .{rt.fmtKey(k)});
    const cur = try t.target.getOwn(rt, k);
    if (r == .undefined) {
        const c = cur orelse return null;
        if (!c.attr.configurable or !try t.target.isExtensible(rt)) return broken(rt, "getOwnPropertyDescriptor", k);
        return null;
    }
    // Reading the descriptor runs script, which may delete the property from the target.
    if (cur) |c| try rt.rootValue(c.value);
    const ext = try t.target.isExtensible(rt);
    const d = try toDescriptor(rt, r);
    // CompletePropertyDescriptor.
    const p: Prop = if (d.isAccessor()) .{
        .get = if (d.get) |g| g.asObject() else null,
        .set = if (d.set) |s| s.asObject() else null,
        .attr = .{ .accessor = true, .enumerable = d.enumerable orelse false, .configurable = d.configurable orelse false },
    } else .{
        .value = d.value orelse .undefined,
        .attr = .{ .writable = d.writable orelse false, .enumerable = d.enumerable orelse false, .configurable = d.configurable orelse false },
    };
    try flatten(rt, p.value);
    if (cur) |c| try flatten(rt, c.value);
    if (!Object.compatible(ext, p.desc(), cur)) return broken(rt, "getOwnPropertyDescriptor", k);
    if (!p.attr.configurable) {
        const c = cur orelse return broken(rt, "getOwnPropertyDescriptor", k);
        if (c.attr.configurable) return broken(rt, "getOwnPropertyDescriptor", k);
        if (!p.attr.accessor and !p.attr.writable and c.attr.writable) return broken(rt, "getOwnPropertyDescriptor", k);
    }
    return p;
}

pub fn defineOwn(rt: *Runtime, o: *Object, k: Key, d: Desc) Error!bool {
    const t = try trap(rt, o, "defineProperty");
    const f = t.f orelse return t.target.defineOwn(rt, k, d);
    const desc: Value = .{ .object = try fromDescriptor(rt, d) };
    if (!rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k), desc }))) return false;
    const cur = try t.target.getOwn(rt, k);
    const ext = try t.target.isExtensible(rt);
    const fixed = d.configurable == false;
    const c = cur orelse {
        if (!ext or fixed) return broken(rt, "defineProperty", k);
        return true;
    };
    try flatten(rt, d.value);
    try flatten(rt, c.value);
    if (!Object.compatible(ext, d, cur)) return broken(rt, "defineProperty", k);
    if (fixed and c.attr.configurable) return broken(rt, "defineProperty", k);
    if (!c.attr.accessor and !c.attr.configurable and c.attr.writable and d.writable == false) return broken(rt, "defineProperty", k);
    return true;
}

pub fn has(rt: *Runtime, o: *Object, k: Key) Error!bool {
    const t = try trap(rt, o, "has");
    const f = t.f orelse return t.target.has(rt, k);
    if (rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k) }))) return true;
    if (try t.target.getOwn(rt, k)) |c| if (!c.attr.configurable or !try t.target.isExtensible(rt)) return broken(rt, "has", k);
    return false;
}

pub fn get(rt: *Runtime, o: *Object, k: Key, receiver: Value) Error!Value {
    const t = try trap(rt, o, "get");
    const f = t.f orelse return t.target.getWith(rt, k, receiver);
    const r = try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k), receiver });
    if (try t.target.getOwn(rt, k)) |c| if (!c.attr.configurable) {
        if (!c.attr.accessor and !c.attr.writable and !try rt.sameValue(r, c.value)) return broken(rt, "get", k);
        if (c.attr.accessor and c.get == null and r != .undefined) return broken(rt, "get", k);
    };
    return r;
}

pub fn set(rt: *Runtime, o: *Object, k: Key, x: Value, receiver: Value) Error!bool {
    const t = try trap(rt, o, "set");
    const f = t.f orelse return t.target.setWith(rt, k, x, receiver);
    if (!rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k), x, receiver }))) return false;
    if (try t.target.getOwn(rt, k)) |c| if (!c.attr.configurable) {
        if (!c.attr.accessor and !c.attr.writable and !try rt.sameValue(x, c.value)) return broken(rt, "set", k);
        if (c.attr.accessor and c.set == null) return broken(rt, "set", k);
    };
    return true;
}

pub fn delete(rt: *Runtime, o: *Object, k: Key) Error!bool {
    const t = try trap(rt, o, "deleteProperty");
    const f = t.f orelse return t.target.delete(rt, k);
    if (!rt.toBoolean(try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, try rt.keyToValue(k) }))) return false;
    const c = (try t.target.getOwn(rt, k)) orelse return true;
    if (!c.attr.configurable or !try t.target.isExtensible(rt)) return broken(rt, "deleteProperty", k);
    return true;
}

pub fn ownKeys(rt: *Runtime, o: *Object) Error!std.ArrayList(Key) {
    const gpa = rt.gpa;
    const t = try trap(rt, o, "ownKeys");
    const f = t.f orelse return t.target.ownKeys(rt);
    const r = try rt.call(.{ .object = f }, t.handler, &.{.{ .object = t.target }});
    var list = try function.listFromArrayLike(rt, r);
    defer list.deinit(gpa);
    var out: std.ArrayList(Key) = .empty;
    errdefer out.deinit(gpa);
    var seen: std.HashMapUnmanaged(Key, void, Key.Context, 75) = .empty;
    defer seen.deinit(gpa);
    for (list.items) |x| {
        if (x != .string and x != .symbol) return rt.throwType("{f} is not a valid property name", .{rt.fmtValue(x)});
        const k = try rt.toKey(x);
        if ((try seen.getOrPutContext(gpa, k, .{ .seed = rt.atoms.seed })).found_existing)
            return rt.throwType("'ownKeys' on proxy: trap returned duplicate entries", .{});
        try out.append(gpa, k);
    }
    const ext = try t.target.isExtensible(rt);
    var keys = try t.target.ownKeys(rt);
    defer keys.deinit(gpa);
    var configurable: std.ArrayList(Key) = .empty;
    defer configurable.deinit(gpa);
    for (keys.items) |k| {
        const p = try t.target.getOwn(rt, k);
        if (p != null and !p.?.attr.configurable) {
            if (!seen.removeContext(k, .{ .seed = rt.atoms.seed })) return rt.throwType("'ownKeys' on proxy: trap result did not include '{f}'", .{rt.fmtKey(k)});
        } else try configurable.append(gpa, k);
    }
    if (ext) return out;
    for (configurable.items) |k| if (!seen.removeContext(k, .{ .seed = rt.atoms.seed }))
        return rt.throwType("'ownKeys' on proxy: trap result did not include '{f}'", .{rt.fmtKey(k)});
    if (seen.size != 0) return rt.throwType("'ownKeys' on proxy: trap returned extra keys but proxy target is non-extensible", .{});
    return out;
}

pub fn call(rt: *Runtime, o: *Object, this: Value, args: []const Value) Error!Value {
    const t = try trap(rt, o, "apply");
    const f = t.f orelse return rt.call(.{ .object = t.target }, this, args);
    return rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, this, .{ .object = try rt.newArray(args) } });
}

pub fn construct(rt: *Runtime, o: *Object, args: []const Value, nt: *Object) Error!Value {
    const t = try trap(rt, o, "construct");
    const f = t.f orelse return rt.construct(t.target, args, nt);
    const r = try rt.call(.{ .object = f }, t.handler, &.{ .{ .object = t.target }, .{ .object = try rt.newArray(args) }, .{ .object = nt } });
    if (r != .object) return rt.throwType("proxy [[Construct]] must return an object", .{});
    return r;
}

// Descriptors as objects ------------------------------------------------------------------

pub fn toDescriptor(rt: *Runtime, x: Value) Error!Desc {
    if (x != .object) return rt.throwType("Property description must be an object: {f}", .{rt.fmtValue(x)});
    const o = x.object;
    var d: Desc = .{};
    if (try o.has(rt, rt.key(.enumerable))) d.enumerable = rt.toBoolean(try o.get(rt, rt.key(.enumerable)));
    if (try o.has(rt, rt.key(.configurable))) d.configurable = rt.toBoolean(try o.get(rt, rt.key(.configurable)));
    if (try o.has(rt, rt.key(.value))) d.value = try o.get(rt, rt.key(.value));
    if (try o.has(rt, rt.key(.writable))) d.writable = rt.toBoolean(try o.get(rt, rt.key(.writable)));
    if (try o.has(rt, rt.key(.get))) {
        d.get = try o.get(rt, rt.key(.get));
        if (!d.get.?.isCallable() and d.get.? != .undefined) return rt.throwType("Getter must be a function: {f}", .{rt.fmtValue(d.get.?)});
    }
    if (try o.has(rt, rt.key(.set))) {
        d.set = try o.get(rt, rt.key(.set));
        if (!d.set.?.isCallable() and d.set.? != .undefined) return rt.throwType("Setter must be a function: {f}", .{rt.fmtValue(d.set.?)});
    }
    if (d.isAccessor() and d.isData()) return rt.throwType("Invalid property descriptor. Cannot both specify accessors and a value or writable attribute", .{});
    return d;
}

pub fn fromDescriptor(rt: *Runtime, d: Desc) Error!*Object {
    const o = try rt.newObject();
    if (d.value) |x| try o.put(rt, rt.key(.value), x, .all);
    if (d.writable) |x| try o.put(rt, rt.key(.writable), .{ .bool = x }, .all);
    if (d.get) |x| try o.put(rt, rt.key(.get), x, .all);
    if (d.set) |x| try o.put(rt, rt.key(.set), x, .all);
    if (d.enumerable) |x| try o.put(rt, rt.key(.enumerable), .{ .bool = x }, .all);
    if (d.configurable) |x| try o.put(rt, rt.key(.configurable), .{ .bool = x }, .all);
    return o;
}

// Constructor -----------------------------------------------------------------------------

fn create(rt: *Runtime, target: Value, handler: Value) Error!*Object {
    if (target != .object or handler != .object) return rt.throwType("Cannot create proxy with a non-object as target or handler", .{});
    const o = try Object.create(rt, null, .{ .proxy = .{ .target = target.object, .handler = handler.object } });
    o.flags.callable = target.object.flags.callable;
    o.flags.constructor = target.object.flags.constructor;
    return o;
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.new_target == null) return rt.throwType("Constructor Proxy requires 'new'", .{});
    return .{ .object = try create(rt, c.arg(0), c.arg(1)) };
}

fn revocable(rt: *Runtime, c: *const Call) Error!Value {
    const p: Value = .{ .object = try create(rt, c.arg(0), c.arg(1)) };
    const r = try rt.newObject();
    try r.put(rt, rt.key(.proxy), p, .all);
    try r.put(rt, rt.key(.revoke), .{ .object = try function.newNative(rt, revoke, "", 0, 0, &.{p}) }, .all);
    return .{ .object = r };
}

fn revoke(_: *Runtime, c: *const Call) Error!Value {
    const s = &c.native().slots[0];
    if (s.* == .object) {
        s.object.data.proxy = .{ .target = null, .handler = null };
        s.* = .null;
    }
    return .undefined;
}

pub const statics = [_]function.Def{.{ .name = "revocable", .f = revocable, .len = 2 }};
