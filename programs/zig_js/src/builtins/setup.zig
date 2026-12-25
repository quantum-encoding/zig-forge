//! Builds the intrinsic objects of a realm.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const function = @import("function.zig");
const promise = @import("promise.zig");
const generator = @import("generator.zig");
const proxy = @import("proxy.zig");
const scope = @import("../scope.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;
const Def = function.Def;

/// The key a table entry names; `@@x` is the well-known symbol.
pub fn keyOf(rt: *Runtime, name: []const u8) Error!Key {
    if (std.mem.startsWith(u8, name, "@@"))
        return rt.sym(std.meta.stringToEnum(@import("../runtime.zig").WellKnown, name[2..]).?);
    return rt.toKeyString(try rt.intern(.{ .latin1 = name }));
}

pub fn methods(rt: *Runtime, o: *Object, defs: []const Def) Error!void {
    for (defs) |d| {
        const k = try keyOf(rt, d.name);
        var buf: [64]u8 = undefined;
        const base = if (std.mem.startsWith(u8, d.name, "@@")) std.fmt.bufPrint(&buf, "[Symbol.{s}]", .{d.name[2..]}) catch unreachable else d.name;
        var full: [80]u8 = undefined;
        const name = switch (d.kind) {
            .method => base,
            .getter => std.fmt.bufPrint(&full, "get {s}", .{base}) catch unreachable,
            .setter => std.fmt.bufPrint(&full, "set {s}", .{base}) catch unreachable,
        };
        const f = try function.newNative(rt, d.f, name, d.len, d.magic, &.{});
        if (d.kind == .method) {
            try o.put(rt, k, .{ .object = f }, .hidden);
            continue;
        }
        var get: ?*Object = if (d.kind == .getter) f else null;
        var set: ?*Object = if (d.kind == .setter) f else null;
        if (o.privateGet(k)) |p| {
            get = get orelse p.get;
            set = set orelse p.set;
        }
        try o.putAccessor(rt, k, get, set, .config);
    }
}

pub fn tag(rt: *Runtime, o: *Object, name: []const u8) Error!void {
    try o.put(rt, rt.sym(.toStringTag), .{ .string = try rt.intern(.{ .latin1 = name }) }, .config);
}

/// A constructor function linked to its prototype and installed on the global object.
pub fn class(rt: *Runtime, name: []const u8, f: obj.NativeFn, len: u32, magic: u32, proto: *Object) Error!*Object {
    const c = try function.newNative(rt, f, name, len, magic, &.{});
    c.flags.constructor = true;
    try c.put(rt, rt.key(.prototype), .{ .object = proto }, .none);
    try proto.put(rt, rt.key(.constructor), .{ .object = c }, .hidden);
    try rt.realm.global.put(rt, try keyOf(rt, name), .{ .object = c }, .hidden);
    return c;
}

fn plain(rt: *Runtime, r: *Realm, s: Realm.Slot, parent: Realm.Slot) Error!*Object {
    const o = try Object.create(rt, r.get(parent), .ordinary);
    r.slots.set(s, o);
    return o;
}

pub fn install(rt: *Runtime, r: *Realm) Error!void {
    const saved = if (rt.nframes == 0 and !rt.has_realm) r else rt.realm;
    rt.realm = r;
    rt.has_realm = true;
    defer rt.realm = saved;
    const g = r.global;

    const fp = try Object.create(rt, r.get(.object_prototype), .{ .native = .{ .f = function.returnUndefined, .realm = r } });
    fp.flags.callable = true;
    r.slots.set(.function_prototype, fp);
    try fp.put(rt, rt.key(.length), .zero, .config);
    try fp.put(rt, rt.key(.name), .{ .string = rt.empty_string }, .config);
    try methods(rt, fp, &function.methods);
    const hi = try function.newNative(rt, function.has_instance, "[Symbol.hasInstance]", 1, 0, &.{});
    try fp.put(rt, rt.sym(.hasInstance), .{ .object = hi }, .none);
    const thrower = try function.newNative(rt, function.throwTypeError, "", 0, 0, &.{});
    try thrower.put(rt, rt.key(.length), .zero, .none);
    try thrower.put(rt, rt.key(.name), .{ .string = rt.empty_string }, .none);
    thrower.flags.extensible = false;
    r.slots.set(.throw_type_error, thrower);
    try fp.putAccessor(rt, rt.key(.caller), thrower, thrower, .config);
    try fp.putAccessor(rt, rt.key(.arguments), thrower, thrower, .config);
    _ = try class(rt, "Function", function.constructor, 1, 0, fp);

    inline for (.{
        .array_prototype,         .string_prototype,           .number_prototype,           .boolean_prototype,        .symbol_prototype,
        .bigint_prototype,        .error_prototype,            .iterator_prototype,         .async_iterator_prototype, .promise_prototype,
        .regexp_prototype,        .date_prototype,             .map_prototype,              .set_prototype,            .weak_map_prototype,
        .weak_set_prototype,      .weak_ref_prototype,         .fin_reg_prototype,          .array_buffer_prototype,   .shared_array_buffer_prototype,
        .typed_array_prototype,   .data_view_prototype,
    }) |s| _ = try plain(rt, r, s, .object_prototype);
    r.get(.array_prototype).data = .array;
    r.get(.string_prototype).data = .{ .string = rt.empty_string };
    r.get(.number_prototype).data = .{ .number = 0 };
    r.get(.boolean_prototype).data = .{ .boolean = false };
    inline for (.{ .type_error_prototype, .range_error_prototype, .reference_error_prototype, .syntax_error_prototype, .eval_error_prototype, .uri_error_prototype, .aggregate_error_prototype }) |s|
        _ = try plain(rt, r, s, .error_prototype);
    inline for (.{ .array_iterator_prototype, .map_iterator_prototype, .set_iterator_prototype, .string_iterator_prototype, .regexp_iterator_prototype, .generator_prototype }) |s|
        _ = try plain(rt, r, s, .iterator_prototype);
    inline for (.{ .async_from_sync_prototype, .async_generator_prototype }) |s| _ = try plain(rt, r, s, .async_iterator_prototype);
    inline for (.{ .generator_function_prototype, .async_function_prototype, .async_generator_function_prototype }) |s|
        _ = try plain(rt, r, s, .function_prototype);

    const ev = try function.newNative(rt, evalFn, "eval", 1, 0, &.{});
    r.slots.set(.eval, ev);
    try g.put(rt, rt.key(.eval), .{ .object = ev }, .hidden);
    try g.put(rt, rt.key(.globalThis), .{ .object = r.global_this }, .hidden);
    try g.put(rt, rt.key(.undefined), .undefined, .none);
    try g.put(rt, try keyOf(rt, "NaN"), .nan, .none);
    try g.put(rt, try keyOf(rt, "Infinity"), .{ .number = std.math.inf(f64) }, .none);

    try methods(rt, r.get(.iterator_prototype), &.{.{ .name = "@@iterator", .f = function.returnThis }});
    try methods(rt, r.get(.async_iterator_prototype), &.{.{ .name = "@@asyncIterator", .f = function.returnThis }});
    const values = try function.newNative(rt, function.returnUndefined, "values", 0, 0, &.{});
    r.slots.set(.array_values, values);

    const pc = try class(rt, "Promise", promise.constructor, 1, 0, r.get(.promise_prototype));
    r.slots.set(.promise, pc);
    try methods(rt, pc, &promise.statics);
    try methods(rt, pc, &.{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }});
    try methods(rt, r.get(.promise_prototype), &promise.methods);
    try tag(rt, r.get(.promise_prototype), "Promise");

    try methods(rt, r.get(.generator_prototype), &generator.methods);
    try methods(rt, r.get(.async_generator_prototype), &generator.async_methods);
    try methods(rt, r.get(.async_from_sync_prototype), &generator.sync_methods);

    const px = try function.newNative(rt, proxy.constructor, "Proxy", 2, 0, &.{});
    px.flags.constructor = true;
    try methods(rt, px, &proxy.statics);
    try g.put(rt, try keyOf(rt, "Proxy"), .{ .object = px }, .hidden);
}

fn evalFn(rt: *Runtime, c: *const Call) Error!Value {
    return scope.indirectEval(rt, c.arg(0));
}
