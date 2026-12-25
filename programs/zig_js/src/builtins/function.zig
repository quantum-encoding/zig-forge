//! Function objects: native function creation, the Function constructor and prototype, and
//! `arguments` objects.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const compiler = @import("../compiler.zig");
const convert = @import("../convert.zig");
const vm = @import("../vm.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Call = obj.Call;
const String = string.String;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

/// One row of a built-in method table.
pub const Def = struct {
    /// `@@name` means the well-known symbol.
    name: []const u8,
    f: obj.NativeFn,
    len: u32 = 0,
    magic: u32 = 0,
    kind: enum { method, getter, setter } = .method,
};

pub fn newNative(rt: *Runtime, f: obj.NativeFn, name: []const u8, len: u32, magic: u32, slots: []const Value) Error!*Object {
    return newNativeNamed(rt, f, try rt.intern(.{ .latin1 = name }), len, magic, slots);
}

pub fn newNativeNamed(rt: *Runtime, f: obj.NativeFn, name: *String, len: u32, magic: u32, slots: []const Value) Error!*Object {
    const o = try Object.create(rt, rt.realm.get(.function_prototype), .{ .native = .{ .f = f, .realm = rt.realm, .magic = magic } });
    o.data.native.slots = try rt.gpa.dupe(Value, slots);
    o.flags.callable = true;
    try o.put(rt, rt.key(.length), .num(len), .config);
    try o.put(rt, rt.key(.name), .{ .string = name }, .config);
    return o;
}

/// GetPrototypeFromConstructor.
pub fn prototypeFor(rt: *Runtime, c: *Object, default: Realm.Slot) Error!*Object {
    const p = try rt.prototype_cache.load(rt, c, rt.key(.prototype));
    if (p == .object) return p.object;
    return (try c.realmOf(rt)).get(default);
}

/// Which grammar CreateDynamicFunction uses.
pub const Dynamic = enum(u32) { normal, generator, @"async", async_generator };

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const kind: Dynamic = @enumFromInt(c.native().magic);
    var b: string.Builder = .init(rt);
    defer b.deinit();
    try b.latin1(switch (kind) {
        .normal => "function",
        .generator => "function*",
        .@"async" => "async function",
        .async_generator => "async function*",
    });
    try b.latin1(" anonymous(");
    const nparams = c.args.len -| 1;
    var params: string.Builder = .init(rt);
    defer params.deinit();
    for (c.args[0..nparams], 0..) |a, i| {
        if (i > 0) try params.unit(',');
        try params.string(try rt.toStr(a));
    }
    const ps = try params.finish();
    const body = if (c.args.len == 0) rt.empty_string else try rt.toStr(c.args[c.args.len - 1]);
    try b.string(ps);
    try b.latin1("\n) {\n");
    try b.string(body);
    try b.latin1("\n}");
    // Parameters and body must each parse alone, so `*/` or `}` tricks cannot join them.
    const head = switch (kind) {
        .normal => "(function anonymous(",
        .generator => "(function* anonymous(",
        .@"async" => "(async function anonymous(",
        .async_generator => "(async function* anonymous(",
    };
    if (nparams > 0) try checkAlone(rt, &.{ .{ .latin1 = head }, try ps.view(rt), .{ .latin1 = "\n) {\n})" } });
    const code = try compiler.compile(rt, try b.finish(), .{ .mode = .function_params });
    const f = try vm.newClosure(rt, code.codes[0], null);
    f.data.closure.code.name = rt.atom(.anonymous);
    try f.put(rt, rt.key(.name), .{ .string = rt.atom(.anonymous) }, .config);
    const nt = c.new_target orelse c.func;
    f.proto = try prototypeFor(rt, nt, switch (kind) {
        .normal => .function_prototype,
        .generator => .generator_function_prototype,
        .@"async" => .async_function_prototype,
        .async_generator => .async_generator_function_prototype,
    });
    return .{ .object = f };
}

fn checkAlone(rt: *Runtime, parts: []const string.View) Error!void {
    var b: string.Builder = .init(rt);
    defer b.deinit();
    for (parts) |p| try b.view(p);
    _ = try compiler.compile(rt, try b.finish(), .{});
}

fn callFn(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.this.isCallable()) return rt.throwType("Function.prototype.call was called on {f}, which is not a function", .{rt.fmtValue(c.this)});
    return rt.call(c.this, c.arg(0), if (c.args.len > 1) c.args[1..] else &.{});
}

fn applyFn(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.this.isCallable()) return rt.throwType("Function.prototype.apply was called on {f}, which is not a function", .{rt.fmtValue(c.this)});
    if (c.arg(1).isNullish()) return rt.call(c.this, c.arg(0), &.{});
    var list = try listFromArrayLike(rt, c.arg(1));
    defer list.deinit(rt.gpa);
    return rt.call(c.this, c.arg(0), list.items);
}

/// CreateListFromArrayLike. Elements are rooted in temps.
pub fn listFromArrayLike(rt: *Runtime, x: Value) Error!std.ArrayList(Value) {
    if (x != .object) return rt.throwType("CreateListFromArrayLike called on non-object", .{});
    const n = try rt.toLength(try x.object.get(rt, rt.key(.length)));
    if (n > rt.stack.len) return rt.stackOverflow();
    var list: std.ArrayList(Value) = .empty;
    errdefer list.deinit(rt.gpa);
    try rt.tick(n);
    for (0..n) |i| try list.append(rt.gpa, try x.object.get(rt, .{ .index = @intCast(i) }));
    return list;
}

fn bind(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.this.isCallable()) return rt.throwType("Bind must be called on a function", .{});
    const target = c.this.object;
    const args = if (c.args.len > 1) c.args[1..] else &.{};
    const b = try rt.gpa.create(obj.Bound);
    b.* = .{ .target = target, .this = c.arg(0), .args = rt.gpa.dupe(Value, args) catch |e| {
        rt.gpa.destroy(b);
        return e;
    } };
    const o = Object.create(rt, null, .{ .bound = b }) catch |e| {
        rt.gpa.free(b.args);
        rt.gpa.destroy(b);
        return e;
    };
    o.proto = try target.getProto(rt);
    o.flags.callable = true;
    o.flags.constructor = target.flags.constructor;
    var len: f64 = 0;
    if (try target.hasOwn(rt, rt.key(.length))) {
        const l = try target.get(rt, rt.key(.length));
        if (l == .number) len = @max(0, (try rt.toInteger(l)) - @as(f64, @floatFromInt(args.len)));
    }
    try o.put(rt, rt.key(.length), .{ .number = len }, .config);
    const n = try target.get(rt, rt.key(.name));
    const s = try string.concat(rt, try string.fromLatin1(rt, "bound "), if (n == .string) n.string else rt.empty_string);
    try o.put(rt, rt.key(.name), .{ .string = s }, .config);
    return .{ .object = o };
}

fn toString(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this == .object) {
        const o = c.this.object;
        if (o.data == .closure) {
            const code = o.data.closure.code;
            return .{ .string = try string.substring(rt, code.source, code.src_start, code.src_end) };
        }
        if (o.flags.callable) {
            var b: string.Builder = .init(rt);
            defer b.deinit();
            try b.latin1("function ");
            if (o.data == .native) if (o.privateGet(rt.key(.name))) |p| if (!p.attr.accessor and p.value == .string) {
                // Only names that keep the text a valid NativeFunction.
                const n = try p.value.string.view(rt);
                if (nativeName(n)) try b.view(n);
            };
            try b.latin1("() { [native code] }");
            return .{ .string = try b.finish() };
        }
    }
    return rt.throwType("Function.prototype.toString requires that 'this' be a Function", .{});
}

fn nativeName(n: string.View) bool {
    for (0..n.len()) |i| {
        const c = n.at(i);
        const ok = (c >= '0' and c <= '9' and i > 0) or (c | 0x20 >= 'a' and c | 0x20 <= 'z') or c == '_' or c == '$';
        if (!ok) return false;
    }
    return true;
}

pub fn hasInstance(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = try convert.ordinaryHasInstance(rt, c.this, c.arg(0)) };
}

pub fn returnThis(_: *Runtime, c: *const Call) Error!Value {
    return c.this;
}

pub fn returnUndefined(_: *Runtime, _: *const Call) Error!Value {
    return .undefined;
}

pub fn throwTypeError(rt: *Runtime, c: *const Call) Error!Value {
    // Sloppy plain functions have no `caller` or `arguments` of their own to report.
    if (c.this == .object and c.this.object.data == .closure) {
        const k = c.this.object.data.closure.code.kind;
        if (!k.strict and !k.arrow and !k.method and !k.generator and !k.is_async) return .undefined;
    }
    return rt.throwType("'caller', 'callee', and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them", .{});
}

pub const methods = [_]Def{
    .{ .name = "apply", .f = applyFn, .len = 2 },
    .{ .name = "bind", .f = bind, .len = 1 },
    .{ .name = "call", .f = callFn, .len = 1 },
    .{ .name = "toString", .f = toString },
};
pub const has_instance = hasInstance;

/// The `arguments` object. A mapped one reads and writes the parameters' environment slots.
pub fn makeArguments(rt: *Runtime, args: []const Value, f: *vm.Frame, mapped: bool) Error!*Object {
    const o = try Object.create(rt, rt.realm.get(.object_prototype), .arguments);
    try o.elements.appendSlice(rt.gpa, args);
    if (mapped) if (rt.arguments_shape) |s| {
        try o.slots.ensureTotalCapacityPrecise(rt.gpa, 3);
        // zig-lens-ignore: ASSUME-CAPACITY reserved on the line above
        o.slots.appendSliceAssumeCapacity(&.{ .num(args.len), .{ .object = rt.realm.get(.array_values) }, .{ .object = f.func } });
        o.shape = s;
        return mapArguments(rt, o, args, f);
    };
    try o.put(rt, rt.key(.length), .num(args.len), .hidden);
    try o.put(rt, rt.sym(.iterator), .{ .object = rt.realm.get(.array_values) }, .hidden);
    if (!mapped) {
        const t = rt.realm.get(.throw_type_error);
        try o.putAccessor(rt, rt.key(.callee), t, t, .none);
        return o;
    }
    try o.put(rt, rt.key(.callee), .{ .object = f.func }, .hidden);
    rt.arguments_shape = o.shape;
    return mapArguments(rt, o, args, f);
}

/// Tie the elements to the variables of the parameters, if any function keeps those.
fn mapArguments(rt: *Runtime, o: *Object, args: []const Value, f: *vm.Frame) Error!*Object {
    const slots = f.code.arg_slots;
    if (slots.len == 0) return o;
    const m = try rt.gpa.create(obj.MappedArgs);
    errdefer rt.gpa.destroy(m);
    m.* = .{ .env = f.env.?, .slots = try rt.gpa.dupe(?u16, slots[0..@min(slots.len, args.len)]) };
    o.data = .{ .mapped_arguments = m };
    return o;
}
