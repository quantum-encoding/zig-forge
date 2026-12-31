//! Builds the intrinsic objects of a realm.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const function = @import("function.zig");
const promise = @import("promise.zig");
const generator = @import("generator.zig");
const proxy = @import("proxy.zig");
const object = @import("object.zig");
const array = @import("array.zig");
const text = @import("text.zig");
const numbers = @import("numbers.zig");
const collections = @import("collections.zig");
const iterators = @import("iterators.zig");
const regexp = @import("regexp.zig");
const json = @import("json.zig");
const date = @import("date.zig");
const base64 = @import("base64.zig");
const binary = @import("binary.zig");
const Kind = @import("typed_array.zig").Kind;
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
        var name: @import("../string.zig").Builder = .init(rt);
        defer name.deinit();
        if (d.kind != .method) try name.latin1(if (d.kind == .getter) "get " else "set ");
        if (std.mem.startsWith(u8, d.name, "@@")) {
            try name.latin1("[Symbol.");
            try name.latin1(d.name[2..]);
            try name.unit(']');
        } else try name.latin1(d.name);
        const f = try function.newNativeNamed(rt, d.f, try rt.internString(try name.finish()), d.len, d.magic, &.{});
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
    for ([_]Realm.Slot{ .array_prototype, .string_prototype }, [_]obj.Data{ .array, .{ .string = rt.empty_string } }) |s, d| {
        const p = r.get(s);
        std.debug.assert(p.shape.count == 0);
        p.data = d;
        p.shape = rt.root_shapes.get(.indexed);
    }
    r.get(.number_prototype).data = .{ .number = 0 };
    r.get(.boolean_prototype).data = .{ .boolean = false };
    inline for (.{ .type_error_prototype, .range_error_prototype, .reference_error_prototype, .syntax_error_prototype, .eval_error_prototype, .uri_error_prototype, .aggregate_error_prototype }) |s|
        _ = try plain(rt, r, s, .error_prototype);
    inline for (.{ .array_iterator_prototype, .map_iterator_prototype, .set_iterator_prototype, .string_iterator_prototype, .regexp_iterator_prototype, .generator_prototype, .iterator_helper_prototype, .iterator_wrap_prototype }) |s|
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
    const it = try class(rt, "Iterator", iterators.constructor, 0, 0, r.get(.iterator_prototype));
    r.slots.set(.iterator, it);
    try methods(rt, it, &iterators.statics);
    try methods(rt, r.get(.iterator_prototype), &iterators.methods);
    try iterators.install(rt, r);
    try methods(rt, r.get(.iterator_helper_prototype), &iterators.helper_methods);
    try tag(rt, r.get(.iterator_helper_prototype), "Iterator Helper");
    try methods(rt, r.get(.iterator_wrap_prototype), &iterators.wrap_methods);
    try methods(rt, r.get(.async_iterator_prototype), &.{.{ .name = "@@asyncIterator", .f = function.returnThis }});

    const oc = try class(rt, "Object", object.constructor, 1, 0, r.get(.object_prototype));
    try methods(rt, oc, &object.statics);
    try methods(rt, r.get(.object_prototype), &object.methods);
    const reflect = try rt.newObject();
    try methods(rt, reflect, &object.reflect);
    try tag(rt, reflect, "Reflect");
    try g.put(rt, try keyOf(rt, "Reflect"), .{ .object = reflect }, .hidden);

    try errors(rt, r);
    try methods(rt, (try g.get(rt, try keyOf(rt, "Error"))).object, &object.error_statics);

    const sc = try class(rt, "Symbol", object.symbolConstructor, 0, 0, r.get(.symbol_prototype));
    try methods(rt, sc, &object.symbol_statics);
    for (std.enums.values(@import("../runtime.zig").WellKnown)) |s|
        try sc.put(rt, .{ .string = try rt.intern(.{ .latin1 = @tagName(s) }) }, .{ .symbol = rt.symbols.get(s) }, .none);
    try methods(rt, r.get(.symbol_prototype), &object.symbol_methods);
    const tp = try function.newNative(rt, object.symbolValueOf, "[Symbol.toPrimitive]", 1, 0, &.{});
    try r.get(.symbol_prototype).put(rt, rt.sym(.toPrimitive), .{ .object = tp }, .config);
    try tag(rt, r.get(.symbol_prototype), "Symbol");

    _ = try class(rt, "Boolean", object.booleanConstructor, 1, 0, r.get(.boolean_prototype));
    try methods(rt, r.get(.boolean_prototype), &object.boolean_methods);

    const ap = r.get(.array_prototype);
    const ac = try class(rt, "Array", array.constructor, 1, 0, ap);
    r.slots.set(.array, ac);
    try methods(rt, ac, &array.statics);
    try methods(rt, ac, &.{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }});
    try methods(rt, ap, &array.methods);
    const values = try ap.get(rt, try keyOf(rt, "values"));
    r.slots.set(.array_values, values.object);
    try ap.put(rt, rt.sym(.iterator), values, .hidden);
    const un = try Object.create(rt, null, .ordinary);
    for ([_][]const u8{ "at", "copyWithin", "entries", "fill", "find", "findIndex", "findLast", "findLastIndex", "flat", "flatMap", "includes", "keys", "toReversed", "toSorted", "toSpliced", "values" }) |n|
        try un.put(rt, try keyOf(rt, n), .{ .bool = true }, .all);
    try ap.put(rt, rt.sym(.unscopables), .{ .object = un }, .config);
    try methods(rt, r.get(.array_iterator_prototype), &.{.{ .name = "next", .f = array.iteratorNext }});
    try tag(rt, r.get(.array_iterator_prototype), "Array Iterator");

    const strings = try class(rt, "String", text.constructor, 1, 0, r.get(.string_prototype));
    try methods(rt, strings, &text.statics);
    try methods(rt, r.get(.string_prototype), &text.methods);
    // Annex B aliases are the same function objects.
    inline for (.{ .{ "trimLeft", "trimStart" }, .{ "trimRight", "trimEnd" } }) |x|
        try r.get(.string_prototype).put(rt, try keyOf(rt, x[0]), try r.get(.string_prototype).get(rt, try keyOf(rt, x[1])), .hidden);
    try methods(rt, r.get(.string_iterator_prototype), &.{.{ .name = "next", .f = text.iteratorNext }});
    try tag(rt, r.get(.string_iterator_prototype), "String Iterator");
    try methods(rt, g, &text.globals);

    const nc = try class(rt, "Number", numbers.constructor, 1, 0, r.get(.number_prototype));
    try methods(rt, nc, &numbers.statics);
    try methods(rt, r.get(.number_prototype), &numbers.methods);
    inline for (numbers.constants) |x| try nc.put(rt, try keyOf(rt, x[0]), .{ .number = x[1] }, .none);
    try methods(rt, g, &numbers.globals);
    try methods(rt, g, &numbers.parsers);
    for (numbers.parsers) |d| try nc.put(rt, try keyOf(rt, d.name), try g.get(rt, try keyOf(rt, d.name)), .hidden);
    const bc = try class(rt, "BigInt", numbers.bigintConstructor, 1, 0, r.get(.bigint_prototype));
    try methods(rt, bc, &numbers.bigint_statics);
    try methods(rt, r.get(.bigint_prototype), &numbers.bigint_methods);
    try tag(rt, r.get(.bigint_prototype), "BigInt");
    const math = try rt.newObject();
    try methods(rt, math, &numbers.math);
    inline for (numbers.math_constants) |x| try math.put(rt, try keyOf(rt, x[0]), .{ .number = x[1] }, .none);
    try tag(rt, math, "Math");
    try g.put(rt, try keyOf(rt, "Math"), .{ .object = math }, .hidden);

    const rc = try class(rt, "RegExp", regexp.constructor, 2, 0, r.get(.regexp_prototype));
    r.slots.set(.regexp, rc);
    try methods(rt, rc, &regexp.statics);
    try methods(rt, rc, &.{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }});
    try methods(rt, r.get(.regexp_prototype), &regexp.methods);
    try methods(rt, r.get(.regexp_iterator_prototype), &.{.{ .name = "next", .f = regexp.iteratorNext }});
    try tag(rt, r.get(.regexp_iterator_prototype), "RegExp String Iterator");
    try binaryTypes(rt, r);
    try @import("../intl/intl.zig").install(rt, r);
    const js = try rt.newObject();
    try methods(rt, js, &json.methods);
    try tag(rt, js, "JSON");
    try g.put(rt, try keyOf(rt, "JSON"), .{ .object = js }, .hidden);
    const dc = try class(rt, "Date", date.constructor, 7, 0, r.get(.date_prototype));
    try methods(rt, dc, &date.statics);
    try methods(rt, r.get(.date_prototype), &date.methods);
    try r.get(.date_prototype).put(rt, try keyOf(rt, "toGMTString"), try r.get(.date_prototype).get(rt, try keyOf(rt, "toUTCString")), .hidden);
    const dp = try function.newNative(rt, date.toPrimitive, "[Symbol.toPrimitive]", 1, 0, &.{});
    try r.get(.date_prototype).put(rt, rt.sym(.toPrimitive), .{ .object = dp }, .config);

    inline for (.{
        .{ "Map", collections.Which.map, Realm.Slot.map_prototype, &collections.map_methods },
        .{ "Set", collections.Which.set, Realm.Slot.set_prototype, &collections.set_methods },
        .{ "WeakMap", collections.Which.weak_map, Realm.Slot.weak_map_prototype, &collections.weak_map_methods },
        .{ "WeakSet", collections.Which.weak_set, Realm.Slot.weak_set_prototype, &collections.weak_set_methods },
    }) |x| {
        const p = r.get(x[2]);
        const c = try class(rt, x[0], collections.constructor, 0, @intFromEnum(x[1]), p);
        try methods(rt, p, x[3]);
        try tag(rt, p, x[0]);
        if (x[1] == .map) try methods(rt, c, &collections.map_statics);
        if (x[1] == .map or x[1] == .set) try methods(rt, c, &.{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }});
    }
    try r.get(.map_prototype).put(rt, rt.sym(.iterator), try r.get(.map_prototype).get(rt, try keyOf(rt, "entries")), .hidden);
    const sv = try r.get(.set_prototype).get(rt, try keyOf(rt, "values"));
    try r.get(.set_prototype).put(rt, try keyOf(rt, "keys"), sv, .hidden);
    try r.get(.set_prototype).put(rt, rt.sym(.iterator), sv, .hidden);
    try methods(rt, r.get(.map_iterator_prototype), &collections.map_iterator);
    try tag(rt, r.get(.map_iterator_prototype), "Map Iterator");
    try methods(rt, r.get(.set_iterator_prototype), &collections.set_iterator);
    try tag(rt, r.get(.set_iterator_prototype), "Set Iterator");
    _ = try class(rt, "WeakRef", collections.weakRefConstructor, 1, 0, r.get(.weak_ref_prototype));
    try methods(rt, r.get(.weak_ref_prototype), &collections.weak_ref_methods);
    try tag(rt, r.get(.weak_ref_prototype), "WeakRef");
    _ = try class(rt, "FinalizationRegistry", collections.registryConstructor, 1, 0, r.get(.fin_reg_prototype));
    try methods(rt, r.get(.fin_reg_prototype), &collections.registry_methods);
    try tag(rt, r.get(.fin_reg_prototype), "FinalizationRegistry");

    const pc = try class(rt, "Promise", promise.constructor, 1, 0, r.get(.promise_prototype));
    r.slots.set(.promise, pc);
    try methods(rt, pc, &promise.statics);
    try methods(rt, pc, &.{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }});
    try methods(rt, r.get(.promise_prototype), &promise.methods);
    try tag(rt, r.get(.promise_prototype), "Promise");

    try generators(rt, r);
    try methods(rt, r.get(.generator_prototype), &generator.methods);
    try methods(rt, r.get(.async_generator_prototype), &generator.async_methods);
    try methods(rt, r.get(.async_from_sync_prototype), &generator.sync_methods);

    const px = try function.newNative(rt, proxy.constructor, "Proxy", 2, 0, &.{});
    px.flags.constructor = true;
    try methods(rt, px, &proxy.statics);
    try g.put(rt, try keyOf(rt, "Proxy"), .{ .object = px }, .hidden);
}

fn binaryTypes(rt: *Runtime, r: *Realm) Error!void {
    const g = r.global;
    const species = [_]Def{.{ .name = "@@species", .f = function.returnThis, .kind = .getter }};
    inline for (.{ .{ "ArrayBuffer", 0, Realm.Slot.array_buffer_prototype }, .{ "SharedArrayBuffer", 1, Realm.Slot.shared_array_buffer_prototype } }) |x| {
        const p = r.get(x[2]);
        const c = try class(rt, x[0], binary.bufferConstructor, 1, x[1], p);
        r.slots.set(if (x[1] == 0) .array_buffer else .shared_array_buffer, c);
        if (x[1] == 0) try methods(rt, c, &binary.buffer_statics);
        if (x[1] == 0) try methods(rt, p, &binary.transfer_methods);
        try methods(rt, c, &species);
        try methods(rt, p, &comptime binary.bufferMethods(x[1]));
        try tag(rt, p, x[0]);
    }

    const tp = r.get(.typed_array_prototype);
    const tc = try function.newNative(rt, binary.abstractConstructor, "TypedArray", 0, 0, &.{});
    tc.flags.constructor = true;
    r.slots.set(.typed_array, tc);
    try tc.put(rt, rt.key(.prototype), .{ .object = tp }, .none);
    try tp.put(rt, rt.key(.constructor), .{ .object = tc }, .hidden);
    try methods(rt, tc, &binary.statics);
    try methods(rt, tp, &binary.methods);
    try tp.put(rt, rt.sym(.iterator), try tp.get(rt, try keyOf(rt, "values")), .hidden);
    try tp.put(rt, rt.key(.toString), try r.get(.array_prototype).get(rt, rt.key(.toString)), .hidden);
    for (std.enums.values(Kind)) |k| {
        const p = try Object.create(rt, tp, .ordinary);
        const c = try class(rt, k.name(), binary.constructor, 3, @intFromEnum(k), p);
        c.proto = tc;
        r.typed[@intFromEnum(k)] = .{ c, p };
        if (k == .u8) {
            try methods(rt, c, &base64.statics);
            try methods(rt, p, &base64.methods);
        }
        for ([_]*Object{ c, p }) |o| try o.put(rt, try keyOf(rt, "BYTES_PER_ELEMENT"), .num(k.size()), .none);
    }

    _ = try class(rt, "DataView", binary.viewConstructor, 1, 0, r.get(.data_view_prototype));
    try methods(rt, r.get(.data_view_prototype), &binary.view_methods);
    try tag(rt, r.get(.data_view_prototype), "DataView");
    const a = try rt.newObject();
    try methods(rt, a, &binary.atomics);
    try tag(rt, a, "Atomics");
    try g.put(rt, try keyOf(rt, "Atomics"), .{ .object = a }, .hidden);
}

fn errors(rt: *Runtime, r: *Realm) Error!void {
    const base = try class(rt, "Error", object.errorConstructor, 1, @intFromEnum(Realm.Slot.error_prototype), r.get(.error_prototype));
    const kinds = .{
        .{ "Error", Realm.Slot.error_prototype },
        .{ "TypeError", Realm.Slot.type_error_prototype },
        .{ "RangeError", Realm.Slot.range_error_prototype },
        .{ "ReferenceError", Realm.Slot.reference_error_prototype },
        .{ "SyntaxError", Realm.Slot.syntax_error_prototype },
        .{ "EvalError", Realm.Slot.eval_error_prototype },
        .{ "URIError", Realm.Slot.uri_error_prototype },
        .{ "AggregateError", Realm.Slot.aggregate_error_prototype },
    };
    inline for (kinds) |k| {
        const p = r.get(k[1]);
        if (k[1] != .error_prototype) {
            const len = if (k[1] == .aggregate_error_prototype) 2 else 1;
            const c = try class(rt, k[0], object.errorConstructor, len, @intFromEnum(k[1]), p);
            c.proto = base;
        }
        try p.put(rt, rt.key(.name), .{ .string = try rt.intern(.{ .latin1 = k[0] }) }, .hidden);
        try p.put(rt, rt.key(.message), .{ .string = rt.empty_string }, .hidden);
    }
    try methods(rt, r.get(.error_prototype), &.{.{ .name = "toString", .f = object.errorToString }});
}

/// The hidden constructors GeneratorFunction, AsyncFunction and AsyncGeneratorFunction, and
/// the prototype links between generator functions and generators.
fn generators(rt: *Runtime, r: *Realm) Error!void {
    const rows = .{
        .{ "GeneratorFunction", Realm.Slot.generator_function_prototype, function.Dynamic.generator, Realm.Slot.generator_prototype, "Generator" },
        .{ "AsyncGeneratorFunction", Realm.Slot.async_generator_function_prototype, function.Dynamic.async_generator, Realm.Slot.async_generator_prototype, "AsyncGenerator" },
        .{ "AsyncFunction", Realm.Slot.async_function_prototype, function.Dynamic.@"async", null, "" },
    };
    const parent = (try r.global.get(rt, try keyOf(rt, "Function"))).object;
    inline for (rows) |row| {
        const p = r.get(row[1]);
        const c = try function.newNative(rt, function.constructor, row[0], 1, @intFromEnum(row[2]), &.{});
        c.flags.constructor = true;
        c.proto = parent;
        try c.put(rt, rt.key(.prototype), .{ .object = p }, .none);
        try p.put(rt, rt.key(.constructor), .{ .object = c }, .config);
        try tag(rt, p, row[0]);
        if (@TypeOf(row[3]) != @TypeOf(null)) {
            const gp = r.get(row[3]);
            try p.put(rt, rt.key(.prototype), .{ .object = gp }, .config);
            try gp.put(rt, rt.key(.constructor), .{ .object = p }, .config);
            try tag(rt, gp, row[4]);
        }
    }
}

fn evalFn(rt: *Runtime, c: *const Call) Error!Value {
    return scope.indirectEval(rt, c.arg(0));
}
