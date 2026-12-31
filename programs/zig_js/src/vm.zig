//! The interpreter. JavaScript-to-JavaScript calls push a `Frame` and continue the same loop;
//! only calls that pass through native code recurse on the native stack.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const bytecode = @import("bytecode.zig");
const string = @import("string.zig");
const number = @import("number.zig");
const bigint = @import("bigint.zig");
const convert = @import("convert.zig");
const scope = @import("scope.zig");
const module = @import("module.zig");
const promise = @import("builtins/promise.zig");
const generator = @import("builtins/generator.zig");
const function = @import("builtins/function.zig");
const regexp_obj = @import("builtins/regexp.zig");
const array = @import("builtins/array.zig");
const collections = @import("builtins/collections.zig");
const proxy = @import("builtins/proxy.zig");
const ErrorKind = @import("compiler.zig").ErrorKind;
const fast = @import("fast.zig");
const Runtime = @import("runtime.zig").Runtime;
const Realm = @import("realm.zig").Realm;
const Env = @import("env.zig").Env;
const obj = @import("object.zig");
const Object = obj.Object;
const Coroutine = @import("coroutine.zig").Coroutine;
const Mode = @import("coroutine.zig").Mode;
const Code = bytecode.Code;
const Op = bytecode.Op;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

/// One activation. Its stack slice is: function, this, arguments (padded to the parameter
/// count), locals, operands.
pub const Frame = struct {
    code: *Code,
    func: *Object,
    env: ?*Env,
    /// The function's outermost own environment.
    fenv: ?*Env = null,
    pc: u32 = 0,
    base: u32,
    /// Arguments actually passed.
    argc: u32,
    /// Offset of the first local from `base`.
    locals: u32,
    new_target: ?*Object = null,
    /// The coroutine this activation belongs to, once it has one.
    co: ?*Object = null,
    /// Returning from this frame leaves `run`.
    entry: bool,
    prev_realm: *Realm,

    pub fn trace(f: *Frame, h: *heap.Heap) void {
        h.visit(&f.code.cell);
        h.visit(&f.func.cell);
        if (f.env) |e| h.visit(&e.cell);
        if (f.fenv) |e| h.visit(&e.cell);
        if (f.new_target) |o| h.visit(&o.cell);
        if (f.co) |o| h.visit(&o.cell);
        h.visit(&f.prev_realm.cell);
    }
};

// Calls -----------------------------------------------------------------------------------

/// Call any value. The result is rooted in temps.
pub fn call(rt: *Runtime, f: Value, this: Value, args: []const Value) Error!Value {
    if (!f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(f)});
    const o = f.object;
    try rt.checkStack();
    switch (o.data) {
        .closure => {
            // Popping a frame already drops its arguments, so failure restores, never subtracts.
            const sp = rt.sp;
            errdefer rt.sp = sp;
            try pushCall(rt, f, this, args);
            try pushFrame(rt, o, args.len, null, true);
            const r = try run(rt, false);
            try rt.rootValue(r);
            return r;
        },
        .native => return callNative(rt, o, this, args, null),
        .bound => |b| {
            const all = try boundArgs(rt, b, args);
            defer rt.gpa.free(all);
            return call(rt, .{ .object = b.target }, b.this, all);
        },
        .proxy => return proxy.call(rt, o, this, args),
        else => unreachable,
    }
}

/// [[Construct]]. The result is an object, rooted in temps.
pub fn construct(rt: *Runtime, o: *Object, args: []const Value, new_target: *Object) Error!Value {
    if (!o.flags.constructor) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(.{ .object = o })});
    try rt.checkStack();
    switch (o.data) {
        .closure => {
            const this = try constructThis(rt, o, new_target);
            const sp = rt.sp;
            errdefer rt.sp = sp;
            try pushCall(rt, .{ .object = o }, this, args);
            try pushFrame(rt, o, args.len, new_target, true);
            const r = try run(rt, false);
            try rt.rootValue(r);
            return r;
        },
        .native => {
            const r = try callNative(rt, o, .undefined, args, new_target);
            // Host functions are not bound by the language's rule, and every caller relies on it.
            if (r != .object) return rt.throwType("Constructor returned {f}, not an object", .{rt.fmtValue(r)});
            return r;
        },
        .bound => |b| {
            const all = try boundArgs(rt, b, args);
            defer rt.gpa.free(all);
            return construct(rt, b.target, all, if (new_target == o) b.target else new_target);
        },
        .proxy => return proxy.construct(rt, o, args, new_target),
        else => unreachable,
    }
}

fn boundArgs(rt: *Runtime, b: *obj.Bound, args: []const Value) Error![]Value {
    try rt.tick(1 + b.args.len + args.len);
    const all = try rt.gpa.alloc(Value, b.args.len + args.len);
    @memcpy(all[0..b.args.len], b.args);
    @memcpy(all[b.args.len..], args);
    return all;
}

/// Base constructors receive a fresh object; derived ones bind `this` in `super()`.
fn constructThis(rt: *Runtime, o: *Object, new_target: *Object) Error!Value {
    if (o.data.closure.code.kind.derived) return .undefined;
    const p = try function.prototypeFor(rt, new_target, .object_prototype);
    return .{ .object = try Object.create(rt, p, .ordinary) };
}

fn callNative(rt: *Runtime, o: *Object, this: Value, args: []const Value, new_target: ?*Object) Error!Value {
    try rt.checkStack();
    try rt.tick(1);
    const n = o.data.native;
    const m = rt.heap.mark();
    try rt.heap.root(&o.cell);
    const realm = rt.realm;
    rt.realm = n.realm;
    defer rt.realm = realm;
    const c: obj.Call = .{ .this = this, .args = args, .new_target = new_target, .func = o };
    const r = n.f(rt, &c) catch |e| {
        rt.heap.release(m);
        return e;
    };
    rt.heap.release(m);
    try rt.rootValue(r);
    return r;
}

fn pushCall(rt: *Runtime, f: Value, this: Value, args: []const Value) Error!void {
    if (rt.stack.len - rt.sp < args.len + 2) return rt.stackOverflow();
    rt.stack[rt.sp] = f;
    rt.stack[rt.sp + 1] = this;
    @memcpy(rt.stack[rt.sp + 2 ..][0..args.len], args);
    rt.sp += args.len + 2;
}

/// Start the closure `o` whose function, this and `argc` arguments end the stack.
fn pushFrame(rt: *Runtime, o: *Object, argc: usize, new_target: ?*Object, entry: bool) Error!void {
    const c = &o.data.closure;
    const code = c.code;
    if (code.kind.class_constructor and new_target == null) {
        const realm = rt.realm;
        rt.realm = code.realm;
        defer rt.realm = realm;
        return rt.throwType("Class constructor {f} cannot be invoked without 'new'", .{rt.fmtStr(code.name)});
    }
    const pad = @as(usize, code.nparams) -| argc;
    const need = pad + code.nlocals + code.max_stack + 8;
    if (rt.nframes == rt.frames.len or rt.stack.len - rt.sp < need) return rt.stackOverflow();
    try rt.tick((pad + code.nlocals) / 8);
    const base = rt.sp - argc - 2;
    @memset(rt.stack[rt.sp..][0 .. pad + code.nlocals], .undefined);
    rt.sp += pad + code.nlocals;
    rt.frames[rt.nframes] = .{
        .code = code,
        .func = o,
        .env = c.env,
        .base = @intCast(base),
        .argc = @intCast(argc),
        .locals = @intCast(2 + argc + pad),
        .new_target = new_target,
        .entry = entry,
        .prev_realm = rt.realm,
    };
    rt.nframes += 1;
    rt.realm = code.realm;
}

fn popFrame(rt: *Runtime) void {
    rt.nframes -= 1;
    const f = &rt.frames[rt.nframes];
    rt.sp = f.base;
    rt.realm = f.prev_realm;
}

// Coroutines ------------------------------------------------------------------------------

/// Move the top frame into its coroutine and pop it.
fn suspendFrame(rt: *Runtime, at: u32) Error!void {
    const f = &rt.frames[rt.nframes - 1];
    const co = f.co.?.data.coroutine;
    const live = rt.stack[f.base..rt.sp];
    if (co.stack.len != live.len) {
        const s = try rt.gpa.alloc(Value, live.len);
        rt.gpa.free(co.stack);
        co.stack = s;
    }
    @memcpy(co.stack, live);
    co.frame = f.*;
    co.suspend_pc = at;
    co.state = .suspended;
    popFrame(rt);
}

/// Continue a suspended coroutine, delivering `value`. Returns what the body yielded,
/// awaited on or returned; `signal` says which.
pub fn resumeCoroutine(rt: *Runtime, o: *Object, mode: Mode, value: Value) Error!Value {
    const co = o.data.coroutine;
    try rt.checkStack();
    const code = co.frame.code;
    if (rt.nframes == rt.frames.len or rt.stack.len - rt.sp < co.stack.len + code.max_stack + 8) return rt.stackOverflow();
    const base = rt.sp;
    @memcpy(rt.stack[base..][0..co.stack.len], co.stack);
    rt.sp += co.stack.len;
    var f = co.frame;
    f.base = @intCast(base);
    f.entry = true;
    f.prev_realm = rt.realm;
    f.co = o;
    var raise = false;
    if (co.state != .start) {
        // The suspending instruction left room for the value it receives.
        const op: Op = @enumFromInt(code.ops[co.suspend_pc]);
        switch (mode) {
            .next => push(rt, value),
            .@"return" => {
                push(rt, value);
                f.pc = code.readU32(co.suspend_pc + 1);
            },
            .throw => {
                const l = if (op == .yield) code.readU32(co.suspend_pc + 5) else bytecode.no_label;
                if (l != bytecode.no_label) {
                    push(rt, value);
                    f.pc = l;
                } else {
                    raise = true;
                    rt.exception = value;
                }
            },
        }
    }
    rt.frames[rt.nframes] = f;
    rt.nframes += 1;
    rt.realm = code.realm;
    co.state = .running;
    co.signal = .none;
    const r = try run(rt, raise);
    // The value has left the stack; the caller will allocate before storing it.
    try rt.rootValue(r);
    return r;
}

// The loop --------------------------------------------------------------------------------

inline fn push(rt: *Runtime, x: Value) void {
    rt.stack[rt.sp] = x;
    rt.sp += 1;
}

inline fn pop(rt: *Runtime) Value {
    rt.sp -= 1;
    return rt.stack[rt.sp];
}

inline fn top(rt: *Runtime, n: usize) *Value {
    return &rt.stack[rt.sp - 1 - n];
}

/// Overwrite a stack slot. The value is passed by copy on purpose: assigning a union literal
/// whose payload is computed from the same slot would write the tag before reading it, and a
/// collection meanwhile would see the half-written slot.
inline fn setTop(rt: *Runtime, n: usize, x: Value) void {
    const copy = x;
    rt.stack[rt.sp - 1 - n] = copy;
}

/// Set on a `catch_target` that sits under an iterator record and preserves it.
const keep_iter: u32 = 1 << 31;

/// Run the top frame until it leaves. With `raise` it starts by throwing `rt.exception`.
fn run(rt: *Runtime, raise: bool) Error!Value {
    const entry = rt.nframes - 1;
    const temps = rt.heap.mark();
    var throwing = raise;
    while (true) {
        if (!throwing) {
            return loop(rt, temps) catch |e| switch (e) {
                error.Throw => {
                    throwing = true;
                    continue;
                },
                else => {
                    abandon(rt, entry);
                    return e;
                },
            };
        }
        throwing = false;
        const u = unwind(rt, entry) catch |e| {
            // Out of memory half way: the frames not yet left go too.
            abandon(rt, entry);
            return e;
        };
        switch (u) {
            .caught => {},
            .value => |x| return x,
        }
    }
}

/// Leave every frame from `entry` up without running any of its code.
fn abandon(rt: *Runtime, entry: usize) void {
    while (rt.nframes > entry) {
        if (rt.frames[rt.nframes - 1].co) |c| c.data.coroutine.state = .done;
        popFrame(rt);
    }
}

const Unwound = union(enum) { caught, value: Value };

/// Find a handler for the pending exception, leaving frames that have none.
fn unwind(rt: *Runtime, entry: usize) Error!Unwound {
    while (true) {
        const f = &rt.frames[rt.nframes - 1];
        const floor = f.base + f.locals + f.code.nlocals;
        while (rt.sp > floor) {
            const x = pop(rt);
            if (x != .catch_target) continue;
            const at = rt.sp;
            f.env = rt.stack[at - 1].env;
            rt.sp = at - 1;
            if (x.catch_target & keep_iter != 0) {
                for (0..3) |i| rt.stack[at - 1 + i] = rt.stack[at + 1 + i];
                rt.sp = at + 2;
            }
            push(rt, rt.exception);
            rt.exception = .undefined;
            f.pc = x.catch_target & ~keep_iter;
            return .caught;
        }
        const is_entry = rt.nframes - 1 == entry;
        if (f.co) |c| {
            const co = c.data.coroutine;
            co.state = .done;
            co.signal = .done;
            if (co.kind == .async_fn) {
                try rt.heap.root(&c.cell);
                const reason = try rt.catchValue();
                popFrame(rt);
                try promise.rejectPromise(rt, co.promise.?, reason);
                const x: Value = .{ .object = co.promise.? };
                if (is_entry) return .{ .value = x };
                push(rt, x);
                return .caught;
            }
        }
        popFrame(rt);
        if (is_entry) return error.Throw;
    }
}

fn loop(rt: *Runtime, temps: usize) Error!Value {
    var f = &rt.frames[rt.nframes - 1];
    while (true) {
        if (rt.heap.temps.items.len != temps) rt.heap.release(temps);
        fast.run(rt);
        f = &rt.frames[rt.nframes - 1];
        try rt.tick(1);
        const at = f.pc;
        const ops = f.code.ops;
        const op: Op = @enumFromInt(ops[at]);
        const arg = at + 1;
        f.pc = arg + opSize(op);
        switch (op) {
            .constant => push(rt, f.code.consts[f.code.readU32(arg)]),
            .int => push(rt, .{ .number = @floatFromInt(@as(i32, @bitCast(f.code.readU32(arg)))) }),
            .undef => push(rt, .undefined),
            .null => push(rt, .null),
            .true => push(rt, .{ .bool = true }),
            .false => push(rt, .{ .bool = false }),
            .empty => push(rt, .empty),
            .nop => {},
            .cut => rt.sp = f.base + f.locals + f.code.nlocals + f.code.readU32(arg),
            .leave_realm => rt.realm = f.prev_realm,

            .pop => rt.sp -= 1,
            .dup => push(rt, top(rt, 0).*),
            .swap => std.mem.swap(Value, top(rt, 0), top(rt, 1)),
            .pick => push(rt, top(rt, ops[arg]).*),
            .rotr => {
                const n = ops[arg];
                const s = rt.stack[rt.sp - n .. rt.sp];
                const x = s[n - 1];
                std.mem.copyBackwards(Value, s[1..], s[0 .. n - 1]);
                s[0] = x;
            },
            .rotl => {
                const n = ops[arg];
                const s = rt.stack[rt.sp - n .. rt.sp];
                const x = s[0];
                std.mem.copyForwards(Value, s[0 .. n - 1], s[1..]);
                s[n - 1] = x;
            },

            .get_arg => push(rt, rt.stack[f.base + 2 + f.code.readU16(arg)]),
            .put_arg => rt.stack[f.base + 2 + f.code.readU16(arg)] = pop(rt),
            .get_loc => push(rt, rt.stack[f.base + f.locals + f.code.readU16(arg)]),
            .get_loc_check => {
                const i = f.code.readU16(arg);
                const x = rt.stack[f.base + f.locals + i];
                if (x == .empty) return uninitialized(rt, f.code.local_names[i]);
                push(rt, x);
            },
            .put_loc => rt.stack[f.base + f.locals + f.code.readU16(arg)] = pop(rt),
            .put_loc_check => {
                const i = f.code.readU16(arg);
                const p = &rt.stack[f.base + f.locals + i];
                if (p.* == .empty) return uninitialized(rt, f.code.local_names[i]);
                p.* = pop(rt);
            },
            .get_env => push(rt, (try envFor(rt, f, f.code.readU16(arg))).slots[f.code.readU16(arg + 2)]),
            .get_env_check => {
                const e = try envFor(rt, f, f.code.readU16(arg));
                const x = e.slots[f.code.readU16(arg + 2)];
                if (x == .empty) return uninitialized(rt, scope.slotName(e, f.code.readU16(arg + 2)));
                push(rt, x);
            },
            .put_env => (try envFor(rt, f, f.code.readU16(arg))).slots[f.code.readU16(arg + 2)] = pop(rt),
            .put_env_check => {
                const e = try envFor(rt, f, f.code.readU16(arg));
                const p = &e.slots[f.code.readU16(arg + 2)];
                if (p.* == .empty) return uninitialized(rt, scope.slotName(e, f.code.readU16(arg + 2)));
                p.* = pop(rt);
            },
            .get_this_env => {
                const x = f.fenv.?.slots[f.code.readU16(arg)];
                if (x == .empty) return uninitialized(rt, null);
                push(rt, x);
            },
            .get_import => push(rt, try module.readImport(rt, f.code.module.?, f.code.readU16(arg))),
            .get_global => {
                push(rt, try scope.getGlobal(rt, keyName(f, arg), false));
                fillGlobal(rt, f, arg);
            },
            .get_global_typeof => push(rt, try scope.getGlobal(rt, keyName(f, arg), true)),
            .put_global => {
                try scope.putGlobal(rt, keyName(f, arg), top(rt, 0).*, f.code.kind.strict);
                rt.sp -= 1;
                fillGlobal(rt, f, arg);
            },
            .init_lex => {
                rt.realm.lex.getPtr(keyName(f, arg)).?.value = top(rt, 0).*;
                rt.sp -= 1;
            },
            .get_name => push(rt, try scope.getName(rt, f.env, keyName(f, arg), .plain, f.code.kind.strict)),
            .get_name_typeof => push(rt, try scope.getName(rt, f.env, keyName(f, arg), .typeof, f.code.kind.strict)),
            .get_name_this => {
                var this: Value = .undefined;
                const x = try scope.getNameThis(rt, f.env, keyName(f, arg), .plain, f.code.kind.strict, &this);
                push(rt, x);
                push(rt, this);
            },
            .resolve_name => push(rt, try scope.resolve(rt, f.env, keyName(f, arg))),
            .get_ref => push(rt, try scope.getRef(rt, top(rt, 0).*, keyName(f, arg), f.code.kind.strict)),
            .put_ref => {
                try scope.putRef(rt, top(rt, 1).*, keyName(f, arg), top(rt, 0).*, f.code.kind.strict);
                const x = pop(rt);
                setTop(rt, 0, x);
            },
            .delete_name => push(rt, .{ .bool = try scope.deleteName(rt, f.env, keyName(f, arg)) }),
            .throw_const => return rt.throwType("Assignment to constant variable.", .{}),
            .push_env => {
                const info = &f.code.scopes[f.code.readU32(arg)];
                f.env = try newEnv(rt, f.env, f.code, info);
                if (f.fenv == null) f.fenv = f.env;
            },
            .pop_env => f.env = f.env.?.parent,
            .copy_env => {
                const e = f.env.?;
                const n = try newEnv(rt, e.parent, f.code, e.info.?);
                @memcpy(n.slots, e.slots);
                f.env = n;
            },
            .with_env => {
                const o = try rt.toObject(top(rt, 0).*);
                f.env = try rt.heap.create(Env, .env, .{ .cell = undefined, .parent = f.env, .info = null, .code = null, .slots = &.{}, .object = o, .with = true });
                rt.sp -= 1;
            },

            .get_field => {
                const r = try getField(rt, f, f.code.readU32(arg), top(rt, 0).*);
                setTop(rt, 0, r);
            },
            .get_method => {
                const x = top(rt, 0).*;
                const r = try getField(rt, f, f.code.readU32(arg), x);
                setTop(rt, 0, r);
                push(rt, x);
            },
            .set_field => {
                const i = f.code.readU32(arg);
                const o = top(rt, 1).*;
                if (o == .object) {
                    const c = &f.code.caches[i];
                    // What the fast loop lacks is usually room for one more property.
                    if (c.kind == .add) try o.object.slots.ensureUnusedCapacity(rt.gpa, 1);
                    if (!c.set(o.object, top(rt, 0).*)) {
                        const before = o.object.shape.id;
                        try setProperty(rt, o, f.code.keys[i], top(rt, 0).*, f.code.kind.strict);
                        c.fillSet(rt, o.object, before, f.code.keys[i]);
                    }
                } else try setProperty(rt, o, f.code.keys[i], top(rt, 0).*, f.code.kind.strict);
                const x = pop(rt);
                setTop(rt, 0, x);
            },
            .get_elem => {
                const r = try getElem(rt, top(rt, 1).*, top(rt, 0).*);
                rt.sp -= 1;
                setTop(rt, 0, r);
            },
            .get_elem_method => {
                const o = top(rt, 1).*;
                const r = try getElem(rt, o, top(rt, 0).*);
                setTop(rt, 1, r);
                setTop(rt, 0, o);
            },
            .set_elem => {
                const o = top(rt, 2).*;
                const k = top(rt, 1).*;
                const x = top(rt, 0).*;
                if (!setDense(o, k, x)) {
                    if (o.isNullish()) return rt.throwType("Cannot set properties of {f}", .{rt.fmtValue(o)});
                    if (o != .object or k != .number or !(k.number == @as(f64, @floatFromInt(o.object.array_len))) or
                        !try o.object.appendDense(rt, o.object.array_len, x))
                        try setProperty(rt, o, try rt.toKey(k), x, f.code.kind.strict);
                }
                rt.sp -= 2;
                setTop(rt, 0, x);
            },
            .to_key => {
                const o = top(rt, 1).*;
                if (o.isNullish()) return rt.throwType("Cannot read properties of {f}", .{rt.fmtValue(o)});
                try toKeyInPlace(rt);
            },
            .to_propkey => try toKeyInPlace(rt),
            .delete_elem => {
                const x = top(rt, 1).*;
                if (x.isNullish()) return rt.throwType("Cannot convert undefined or null to object", .{});
                const o = try rt.toObject(x);
                const k = try rt.toKey(top(rt, 0).*);
                const ok = try o.delete(rt, k);
                if (!ok and f.code.kind.strict) return rt.throwType("Cannot delete property '{f}'", .{rt.fmtKey(k)});
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = ok });
            },
            .in => {
                const o = top(rt, 0).*;
                if (o != .object) return rt.throwType("Cannot use 'in' operator to search for a key in {f}", .{rt.fmtValue(o)});
                const r = try o.object.has(rt, try rt.toKey(top(rt, 1).*));
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = r });
            },
            .instanceof => {
                const r = try convert.instanceOf(rt, top(rt, 1).*, top(rt, 0).*);
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = r });
            },
            .home_proto => {
                const h = top(rt, 0).*;
                setTop(rt, 0, if (h == .object) Value.from(try h.object.getProto(rt)) else .undefined);
            },
            .get_super => {
                const base = top(rt, 1).*;
                const k = try rt.toKey(top(rt, 0).*);
                if (base != .object) return rt.throwType("Cannot read properties of {f} (reading '{f}')", .{ rt.fmtValue(base), rt.fmtKey(k) });
                const r = try base.object.getWith(rt, k, top(rt, 2).*);
                rt.sp -= 2;
                setTop(rt, 0, r);
            },
            .set_super => {
                const base = top(rt, 2).*;
                const k = try rt.toKey(top(rt, 1).*);
                if (base != .object) return rt.throwType("Cannot set properties of {f}", .{rt.fmtValue(base)});
                const ok = try base.object.setWith(rt, k, top(rt, 0).*, top(rt, 3).*);
                if (!ok and f.code.kind.strict) return rt.throwType("Cannot assign to read only property '{f}'", .{rt.fmtKey(k)});
                const x = top(rt, 0).*;
                rt.sp -= 3;
                setTop(rt, 0, x);
            },
            .get_private => {
                const r = try getPrivate(rt, top(rt, 1).*, top(rt, 0).symbol);
                rt.sp -= 1;
                setTop(rt, 0, r);
            },
            .set_private => {
                try setPrivate(rt, top(rt, 2).*, top(rt, 1).symbol, top(rt, 0).*);
                const x = top(rt, 0).*;
                rt.sp -= 2;
                setTop(rt, 0, x);
            },
            .has_private => {
                const o = top(rt, 1).*;
                if (o != .object) return rt.throwType("Cannot use 'in' operator to search for '{f}' in {f}", .{ rt.fmtKey(.{ .symbol = top(rt, 0).symbol }), rt.fmtValue(o) });
                const r = o.object.privateGet(.{ .symbol = top(rt, 0).symbol }) != null;
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = r });
            },
            .def_private => {
                try defPrivate(rt, top(rt, 2).object, top(rt, 1).symbol, top(rt, 0).*, ops[arg]);
                rt.sp -= 2;
            },
            .new_private => {
                const s = try rt.newSymbol(keyName(f, arg));
                s.private = true;
                push(rt, .{ .symbol = s });
            },

            .new_array => {
                const n = f.code.readU32(arg);
                const a = try rt.newArray(rt.stack[rt.sp - n .. rt.sp]);
                rt.sp -= n;
                push(rt, .{ .object = a });
            },
            .arr_push => {
                try array.append(rt, top(rt, 1).object, top(rt, 0).*);
                rt.sp -= 1;
            },
            .arr_hole => {
                const a = top(rt, 0).object;
                if (a.array_len == std.math.maxInt(u32)) return rt.throwRange("Invalid array length", .{});
                a.array_len += 1;
            },
            .arr_spread => {
                const a = top(rt, 1).object;
                var it = try Iterator.init(rt, top(rt, 0).*);
                while (try it.next(rt)) |x| {
                    try array.append(rt, a, x);
                    it.release(rt);
                }
                rt.sp -= 1;
            },
            .new_object => push(rt, .{ .object = try rt.newObject() }),
            .def_field => {
                const i = f.code.readU32(arg);
                const o = top(rt, 1).object;
                const c = &f.code.caches[i];
                if (c.kind == .define) try o.slots.ensureUnusedCapacity(rt.gpa, 1);
                if (!c.define(o, top(rt, 0).*)) {
                    const before = o.shape.id;
                    try o.createData(rt, f.code.keys[i], top(rt, 0).*);
                    c.fillDefine(o, before, f.code.keys[i]);
                }
                rt.sp -= 1;
            },
            .def_elem => {
                try top(rt, 2).object.createData(rt, try rt.toKey(top(rt, 1).*), top(rt, 0).*);
                rt.sp -= 2;
            },
            .def_method => {
                const how = ops[arg];
                const o = top(rt, 2).object;
                const m = top(rt, 0).object;
                m.data.closure.home = o;
                const k = try rt.toKey(top(rt, 1).*);
                const e = how & 4 != 0;
                try o.defineOrThrow(rt, k, switch (how & 3) {
                    0 => .{ .value = top(rt, 0).*, .writable = true, .enumerable = e, .configurable = true },
                    1 => .{ .get = top(rt, 0).*, .enumerable = e, .configurable = true },
                    else => .{ .set = top(rt, 0).*, .enumerable = e, .configurable = true },
                });
                rt.sp -= 2;
            },
            .set_home => {
                const m = pop(rt);
                m.object.data.closure.home = top(rt, 0).object;
                setTop(rt, 0, m);
            },
            .set_proto_lit => {
                const p = pop(rt);
                if (p == .object or p == .null) top(rt, 0).object.proto = p.asObject();
            },
            .copy_data => {
                try copyData(rt, top(rt, 1).object, top(rt, 0).*, &.{});
                rt.sp -= 1;
            },
            .rest_object => {
                const n = f.code.readU16(arg);
                const o = try rt.newObject();
                try copyData(rt, o, top(rt, n).*, rt.stack[rt.sp - n .. rt.sp]);
                rt.sp -= n;
                push(rt, .{ .object = o });
            },
            .fn_name => try nameFunction(rt, top(rt, 0).object, top(rt, 1).*, ops[arg]),
            .regexp => {
                const r = &f.code.regexps[f.code.readU32(arg)];
                push(rt, .{ .object = try regexp_obj.fromLiteral(rt, r) });
            },
            .template => push(rt, .{ .object = try templateObject(rt, &f.code.templates[f.code.readU32(arg)]) }),
            .closure => push(rt, .{ .object = try newClosure(rt, f.code.codes[f.code.readU32(arg)], f.env) }),
            .define_class => {
                const c = try defineClass(rt, f.code.codes[f.code.readU32(arg + 1)], f.env, ops[arg] != 0, top(rt, 0).*);
                setTop(rt, 0, .{ .object = c[0] });
                push(rt, .{ .object = c[1] });
            },
            .set_fields => {
                const m = pop(rt).object;
                top(rt, 0).object.data.closure.fields = m;
            },
            .run_fields => {
                const this = top(rt, 0).*;
                if (top(rt, 1).object.data.closure.fields) |m| _ = try rt.call(.{ .object = m }, this, &.{});
                rt.sp -= 1;
                setTop(rt, 0, this);
            },
            .check_unbound => if (pop(rt) != .empty) return rt.throwReference("Super constructor may only be called once", .{}),
            .bind_this => try scope.bindThis(rt, f.env, keyName(f, arg), top(rt, 0).*),

            .add => {
                const a = top(rt, 1).*;
                const b = top(rt, 0).*;
                const r: Value = if (a == .number and b == .number) .{ .number = a.number + b.number } else try add(rt, a, b);
                rt.sp -= 1;
                setTop(rt, 0, r);
            },
            inline .sub, .mul, .div, .mod, .exp, .bit_and, .bit_or, .bit_xor, .shl, .sar, .shr => |o| {
                const a = top(rt, 1).*;
                const b = top(rt, 0).*;
                const r: Value = if (a == .number and b == .number)
                    .{ .number = arith(o, a.number, b.number) }
                else
                    try arithSlow(rt, o, a, b);
                rt.sp -= 1;
                setTop(rt, 0, r);
            },
            .eq, .ne, .seq, .sne => {
                const a = top(rt, 1).*;
                const b = top(rt, 0).*;
                const same = if (op == .eq or op == .ne) try rt.looseEquals(a, b) else try rt.strictEquals(a, b);
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = same == (op == .eq or op == .seq) });
            },
            inline .lt, .le, .gt, .ge => |o| {
                const a = top(rt, 1).*;
                const b = top(rt, 0).*;
                const r = if (a == .number and b == .number) switch (o) {
                    .lt => a.number < b.number,
                    .le => a.number <= b.number,
                    .gt => a.number > b.number,
                    else => a.number >= b.number,
                } else switch (o) {
                    .lt => (try convert.less(rt, a, b, true)) == true,
                    .gt => (try convert.less(rt, b, a, false)) == true,
                    .le => (try convert.less(rt, b, a, false)) == false,
                    else => (try convert.less(rt, a, b, true)) == false,
                };
                rt.sp -= 1;
                setTop(rt, 0, .{ .bool = r });
            },
            .neg => {
                const x = try rt.toNumeric(top(rt, 0).*);
                setTop(rt, 0, if (x == .bigint) .{ .bigint = try bigint.negate(rt, x.bigint) } else .{ .number = -x.number });
            },
            .plus => setTop(rt, 0, .{ .number = try rt.toNumber(top(rt, 0).*) }),
            .not => setTop(rt, 0, .{ .bool = !rt.toBoolean(top(rt, 0).*) }),
            .bit_not => {
                const x = try rt.toNumeric(top(rt, 0).*);
                setTop(rt, 0, if (x == .bigint)
                    .{ .bigint = try bigint.addSmall(rt, try bigint.negate(rt, x.bigint), -1) }
                else
                    .num(~number.toInt32(x.number)));
            },
            .typeof => setTop(rt, 0, .{ .string = convert.typeOf(rt, top(rt, 0).*) }),
            .inc, .dec => {
                const x = try rt.toNumeric(top(rt, 0).*);
                const d: i32 = if (op == .inc) 1 else -1;
                setTop(rt, 0, if (x == .bigint)
                    .{ .bigint = try bigint.addSmall(rt, x.bigint, d) }
                else
                    .{ .number = x.number + @as(f64, @floatFromInt(d)) });
            },
            .to_numeric => setTop(rt, 0, try rt.toNumeric(top(rt, 0).*)),
            .to_string => setTop(rt, 0, .{ .string = try rt.toStr(top(rt, 0).*) }),

            .jmp => f.pc = f.code.readU32(arg),
            .jt => if (rt.toBoolean(pop(rt))) {
                f.pc = f.code.readU32(arg);
            },
            .jf => if (!rt.toBoolean(pop(rt))) {
                f.pc = f.code.readU32(arg);
            },
            .or_jmp => if (rt.toBoolean(top(rt, 0).*)) {
                f.pc = f.code.readU32(arg);
            } else {
                rt.sp -= 1;
            },
            .and_jmp => if (!rt.toBoolean(top(rt, 0).*)) {
                f.pc = f.code.readU32(arg);
            } else {
                rt.sp -= 1;
            },
            .coalesce_jmp => if (!top(rt, 0).isNullish()) {
                f.pc = f.code.readU32(arg);
            } else {
                rt.sp -= 1;
            },
            .default_jmp => if (top(rt, 0).* != .undefined) {
                f.pc = f.code.readU32(arg);
            } else {
                rt.sp -= 1;
            },
            .opt_chain => if (top(rt, 0).isNullish()) {
                setTop(rt, 0, .undefined);
                f.pc = f.code.readU32(arg);
            },
            .opt_chain_call => if (top(rt, 1).isNullish()) {
                rt.sp -= 1;
                setTop(rt, 0, .undefined);
                f.pc = f.code.readU32(arg);
            },

            .call => {
                try callOp(rt, f.code.readU16(arg));
                f = &rt.frames[rt.nframes - 1];
            },
            .call_spread => {
                const n = try unpackArgs(rt);
                try callOp(rt, n);
                f = &rt.frames[rt.nframes - 1];
            },
            .new => {
                try newOp(rt, f.code.readU16(arg));
                f = &rt.frames[rt.nframes - 1];
            },
            .new_spread => {
                const n = try unpackArgs(rt);
                try newOp(rt, n);
                f = &rt.frames[rt.nframes - 1];
            },
            .super_ctor => {
                const p = try top(rt, 0).object.getProto(rt);
                setTop(rt, 0, Value.from(p));
            },
            .eval_call, .eval_spread => {
                const n = if (op == .eval_call) f.code.readU16(arg) else try unpackArgs(rt);
                const callee = top(rt, n + 1).*;
                if (callee == .object and callee.object == rt.realm.get(.eval)) {
                    const x: Value = if (n == 0) .undefined else top(rt, n - 1).*;
                    const r = try scope.directEval(rt, x, f.code.evals[f.code.readU16(arg + 2)], f.env);
                    rt.sp -= n + 2;
                    push(rt, r);
                } else {
                    try callOp(rt, n);
                    f = &rt.frames[rt.nframes - 1];
                }
            },
            .ret_value => {
                var x = top(rt, 0).*;
                if (f.co) |c| {
                    const co = c.data.coroutine;
                    co.state = .done;
                    co.signal = .done;
                    if (co.kind == .async_fn) {
                        try rt.heap.root(&c.cell);
                        try promise.resolvePromise(rt, co.promise.?, x);
                        x = .{ .object = co.promise.? };
                    }
                } else if (f.new_target != null and x != .object) x = rt.stack[f.base + 1];
                const entry = f.entry;
                popFrame(rt);
                if (entry) return x;
                push(rt, x);
                f = &rt.frames[rt.nframes - 1];
            },
            .ctor_result => switch (top(rt, 0).*) {
                .object => {},
                .undefined => {
                    rt.sp -= 1;
                    f.pc = f.code.readU32(arg);
                },
                else => {
                    // The specification throws after leaving the constructor's context.
                    rt.realm = f.prev_realm;
                    return rt.throwType("Derived constructors may only return object or undefined", .{});
                },
            },
            .throw => {
                const x = pop(rt);
                if (x != .object or x.object.data != .err) rt.thrown = .{ .value = x, .at = rt.position() };
                return rt.throwValue(x);
            },
            .throw_error => {
                const s = f.code.consts[f.code.readU32(arg + 1)].string;
                const kind: ErrorKind = @enumFromInt(ops[arg]);
                const e = try rt.newError(switch (kind) {
                    .type => .type_error_prototype,
                    .reference => .reference_error_prototype,
                    .syntax => .syntax_error_prototype,
                    .range => .range_error_prototype,
                }, s);
                return rt.throwValue(.{ .object = e });
            },
            .push_handler => {
                push(rt, .{ .env = f.env });
                push(rt, .{ .catch_target = f.code.readU32(arg) });
            },
            .pop_handler => rt.sp -= 2,
            .gosub => {
                push(rt, .{ .ret_addr = f.pc });
                f.pc = f.code.readU32(arg);
            },
            .ret => f.pc = pop(rt).ret_addr,
            .require_object => if (top(rt, 0).isNullish())
                return rt.throwType("Cannot destructure '{f}' as it is {f}.", .{ rt.fmtValue(top(rt, 0).*), rt.fmtValue(top(rt, 0).*) }),
            .check_iter_result => if (top(rt, 0).* != .object)
                return rt.throwType("Iterator result {f} is not an object", .{rt.fmtValue(top(rt, 0).*)}),

            .for_in_start => setTop(rt, 0, .{ .object = try forInStart(rt, top(rt, 0).*) }),
            .for_in_next => if (try forInNext(rt, top(rt, 0).object)) |k| push(rt, k) else {
                f.pc = f.code.readU32(arg);
            },
            .get_iter => {
                const it = try Iterator.init(rt, top(rt, 0).*);
                setTop(rt, 0, .{ .object = it.object });
                push(rt, it.next_method);
                push(rt, .{ .bool = false });
            },
            .get_async_iter => {
                const x = top(rt, 0).*;
                const m = try rt.asMethod(try rt.getV(x, rt.sym(.asyncIterator)), rt.sym(.asyncIterator));
                const it = if (m) |g| try Iterator.fromMethod(rt, x, g) else try generator.asyncFromSync(rt, try Iterator.init(rt, x));
                setTop(rt, 0, .{ .object = it.object });
                push(rt, it.next_method);
                push(rt, .{ .bool = false });
            },
            .iter_protect => {
                const s = rt.stack[rt.sp - 3 .. rt.sp + 2];
                std.mem.copyBackwards(Value, s[2..], s[0..3]);
                s[0] = .{ .env = f.env };
                s[1] = .{ .catch_target = f.code.readU32(arg) | keep_iter };
                rt.sp += 2;
            },
            .iter_unprotect => {
                const s = rt.stack[rt.sp - 5 .. rt.sp];
                std.mem.copyForwards(Value, s[0..3], s[2..]);
                rt.sp -= 2;
            },
            .iter_step => {
                const x = try iterStep(rt, rt.sp - ops[arg] - 3);
                push(rt, x orelse .undefined);
            },
            .for_of_step => if (try iterStep(rt, rt.sp - 3)) |x| push(rt, x) else {
                f.pc = f.code.readU32(arg);
            },
            .iter_rest => {
                const rec = rt.sp - ops[arg] - 3;
                const a = try rt.newArray(&.{});
                push(rt, .{ .object = a });
                const m = rt.heap.mark();
                while (try iterStep(rt, rec)) |x| {
                    try array.append(rt, a, x);
                    rt.heap.release(m);
                }
            },
            .iter_close => {
                const done = top(rt, 0).bool;
                if (!done) try closeIterator(rt, top(rt, 2).object);
                rt.sp -= 3;
            },
            .iter_close_throw => {
                if (!top(rt, 1).bool) closeIteratorQuietly(rt, top(rt, 3).object) catch |e| return e;
                const x = pop(rt);
                rt.sp -= 3;
                return rt.throwValue(x);
            },
            .aiter_next => {
                setTop(rt, 0, .{ .bool = true });
                push(rt, try rt.call(top(rt, 1).*, top(rt, 2).*, &.{}));
            },
            .aiter_unwrap => {
                const r = top(rt, 0).*;
                if (r != .object) return rt.throwType("Iterator result {f} is not an object", .{rt.fmtValue(r)});
                if (rt.toBoolean(try r.object.get(rt, rt.key(.done)))) {
                    rt.sp -= 1;
                    f.pc = f.code.readU32(arg);
                } else {
                    const x = try r.object.get(rt, rt.key(.value));
                    setTop(rt, 1, .{ .bool = false });
                    setTop(rt, 0, x);
                }
            },
            .aiter_return => {
                var r: ?Value = null;
                if (!top(rt, 0).bool) {
                    r = asyncReturn(rt, top(rt, 2).object) catch |e| blk: {
                        if (e != error.Throw or ops[arg] == 0) return e;
                        rt.exception = .undefined;
                        break :blk null;
                    };
                }
                push(rt, r orelse .undefined);
                push(rt, .{ .bool = r != null });
            },
            .iter_send => {
                const r = try rt.call(top(rt, 2).*, top(rt, 3).*, &.{top(rt, 0).*});
                setTop(rt, 0, r);
            },
            .iter_done_jmp => {
                const r = top(rt, 0).object;
                if (rt.toBoolean(try r.get(rt, rt.key(.done)))) {
                    setTop(rt, 0, try r.get(rt, rt.key(.value)));
                    f.pc = f.code.readU32(arg);
                }
            },
            .iter_value => setTop(rt, 0, try top(rt, 0).object.get(rt, rt.key(.value))),
            .iter_call_return, .iter_call_throw => {
                const it = top(rt, 3).object;
                const k = rt.key(if (op == .iter_call_return) .@"return" else .throw);
                if (try it.getMethod(rt, k)) |m| {
                    setTop(rt, 0, try rt.call(.{ .object = m }, .{ .object = it }, &.{top(rt, 0).*}));
                } else f.pc = f.code.readU32(arg);
            },

            .initial_yield => {
                const kind: Coroutine.Kind = if (f.code.module != null and !f.code.kind.generator)
                    .module
                else if (f.code.kind.is_async) .async_generator else .generator;
                const o = try generator.create(rt, f, kind);
                f.co = o;
                try suspendFrame(rt, at);
                o.data.coroutine.state = .start;
                if (f.entry) return .{ .object = o };
                push(rt, .{ .object = o });
                f = &rt.frames[rt.nframes - 1];
            },
            .async_start => {
                const o = try generator.create(rt, f, .async_fn);
                o.data.coroutine.promise = try promise.newPromise(rt);
                o.data.coroutine.state = .running;
                f.co = o;
            },
            .yield => {
                const x = pop(rt);
                const o = f.co.?;
                const co = o.data.coroutine;
                try rt.heap.root(&o.cell);
                co.signal = .yield;
                co.raw = f.code.readU32(arg + 4) != bytecode.no_label and co.kind == .generator;
                try suspendFrame(rt, at);
                return x;
            },
            .await => {
                const o = f.co.?;
                const co = o.data.coroutine;
                try rt.heap.root(&o.cell);
                try promise.awaitValue(rt, o, top(rt, 0).*);
                rt.sp -= 1;
                co.signal = .await;
                const entry = f.entry;
                try suspendFrame(rt, at);
                const x: Value = if (co.promise) |p| .{ .object = p } else .undefined;
                if (entry) return x;
                push(rt, x);
                f = &rt.frames[rt.nframes - 1];
            },

            .push_this => {
                const x = rt.stack[f.base + 1];
                if (f.code.kind.strict or x == .object) {
                    push(rt, x);
                } else if (x.isNullish()) {
                    push(rt, .{ .object = rt.realm.global_this });
                } else push(rt, .{ .object = try rt.toObject(x) });
            },
            .push_new_target => push(rt, Value.orUndef(f.new_target)),
            .push_func => push(rt, .{ .object = f.func }),
            .push_home => push(rt, Value.orUndef(f.func.data.closure.home)),
            .make_args => {
                const args = rt.stack[f.base + 2 ..][0..f.argc];
                push(rt, .{ .object = try function.makeArguments(rt, args, f, ops[arg] != 0) });
            },
            .rest => {
                const n = f.code.readU16(arg);
                const args = rt.stack[f.base + 2 ..][0..f.argc];
                push(rt, .{ .object = try rt.newArray(if (n < args.len) args[n..] else &.{}) });
            },

            .decl_globals => try scope.declareGlobals(rt, &f.code.decls),
            .def_global_fn => {
                try scope.defineGlobalFunction(rt, keyName(f, arg), top(rt, 0).*, false);
                rt.sp -= 1;
            },
            .decl_eval => try scope.declareEval(rt, &f.code.decls, f.func.data.closure.env),
            .def_eval_fn => {
                try scope.defineEvalFunction(rt, f.func.data.closure.env, keyName(f, arg), top(rt, 0).*);
                rt.sp -= 1;
            },
            .annexb_global => {
                try scope.annexB(rt, f.func.data.closure.env, keyName(f, arg), top(rt, 0).*);
                rt.sp -= 1;
            },
            .import_call => {
                const r = try module.dynamicImport(rt, f.code.importer orelse f.code.module, top(rt, 1).*, top(rt, 0).*);
                rt.sp -= 1;
                setTop(rt, 0, r);
            },
            .import_meta => push(rt, .{ .object = try module.importMeta(rt, f.code.module.?) }),
        }
    }
}

pub const op_sizes = blk: {
    var t: [256]u8 = @splat(0);
    for (std.enums.values(Op)) |o| t[@intFromEnum(o)] = @intCast(o.fmt().size());
    break :blk t;
};

inline fn opSize(op: Op) u32 {
    return op_sizes[@intFromEnum(op)];
}

inline fn keyName(f: *Frame, arg: u32) *string.String {
    return f.code.keys[f.code.readU32(arg)].string;
}

/// Scopes this deep are left to the general loop, which charges for the walk.
pub const far = 8;

fn envFor(rt: *Runtime, f: *Frame, depth: u16) Error!*Env {
    try rt.tick(depth / far);
    return envAt(f, depth);
}

pub inline fn envAt(f: *Frame, depth: u16) *Env {
    var e = f.env.?;
    for (0..depth) |_| e = e.parent.?;
    return e;
}

fn uninitialized(rt: *Runtime, name: ?*string.String) Error {
    const n = name orelse rt.empty_string;
    if (n.len == 0 or n.flat().at(0) == '.')
        return rt.throwReference("Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
    return rt.throwReference("Cannot access '{f}' before initialization", .{rt.fmtStr(n)});
}

pub fn newEnv(rt: *Runtime, parent: ?*Env, code: *Code, info: *const bytecode.ScopeInfo) Error!*Env {
    const e = try rt.heap.create(Env, .env, .{ .cell = undefined, .parent = parent, .info = info, .code = code, .slots = &.{} });
    const slots = try rt.gpa.alloc(Value, info.nslots);
    @memset(slots, .empty);
    for (info.undef_slots) |i| slots[i] = .undefined;
    e.slots = slots;
    return e;
}

/// [function this args] -> call; closures get a frame, everything else runs to completion.
fn callOp(rt: *Runtime, argc: usize) Error!void {
    const callee = top(rt, argc + 1).*;
    if (callee == .object and callee.object.data == .closure)
        return pushFrame(rt, callee.object, argc, null, false);
    const r = try call(rt, callee, top(rt, argc).*, rt.stack[rt.sp - argc .. rt.sp]);
    rt.sp -= argc + 2;
    push(rt, r);
}

/// [constructor new.target args] -> construct.
fn newOp(rt: *Runtime, argc: usize) Error!void {
    const callee = top(rt, argc + 1).*;
    if (!callee.isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(callee)});
    const nt = top(rt, argc).*.object;
    if (callee.object.data == .closure) {
        const this = try constructThis(rt, callee.object, nt);
        setTop(rt, argc, this);
        return pushFrame(rt, callee.object, argc, nt, false);
    }
    const r = try construct(rt, callee.object, rt.stack[rt.sp - argc .. rt.sp], nt);
    rt.sp -= argc + 2;
    push(rt, r);
}

/// Replace the argument array on top of the stack with its elements.
fn unpackArgs(rt: *Runtime) Error!usize {
    const a = pop(rt).object;
    const n = a.array_len;
    if (rt.stack.len - rt.sp < @as(usize, n) + 16) return rt.stackOverflow();
    try rt.heap.root(&a.cell);
    for (0..n) |i| push(rt, if (i < a.elements.items.len) a.elements.items[i] else .undefined);
    return n;
}

// Properties ------------------------------------------------------------------------------

fn getField(rt: *Runtime, f: *Frame, i: u32, x: Value) Error!Value {
    const k = f.code.keys[i];
    if (x != .object) return rt.getV(x, k);
    const r = try x.object.getWith(rt, k, x);
    f.code.caches[i].fillGet(rt, x.object, k);
    return r;
}

fn fillGlobal(rt: *Runtime, f: *Frame, arg: u32) void {
    // Code of another realm looks its globals up afresh each time.
    if (rt.realm != f.code.realm) return;
    const i = f.code.readU32(arg);
    f.code.caches[i].fillGlobal(rt, f.code.keys[i]);
}

fn getElem(rt: *Runtime, o: Value, k: Value) Error!Value {
    if (k == .number and o == .object) {
        const e = o.object.elements.items;
        if (o.object.data != .proxy and o.object.data != .typed_array and o.object.data != .mapped_arguments and
            k.number >= 0 and k.number < @as(f64, @floatFromInt(e.len)))
        {
            const i: usize = @intFromFloat(k.number);
            if (@as(f64, @floatFromInt(i)) == k.number and e[i] != .empty) return e[i];
        }
    }
    if (o.isNullish()) return rt.throwType("Cannot read properties of {f}", .{rt.fmtValue(o)});
    return rt.getV(o, try rt.toKey(k));
}

/// Overwrite an existing dense element in place.
pub inline fn setDense(o: Value, k: Value, x: Value) bool {
    if (k != .number or o != .object) return false;
    switch (o.object.data) {
        .array, .ordinary, .arguments => {},
        else => return false,
    }
    const e = o.object.elements.items;
    if (!(k.number >= 0 and k.number < @as(f64, @floatFromInt(e.len)))) return false;
    const i: usize = @intFromFloat(k.number);
    if (@as(f64, @floatFromInt(i)) != k.number or e[i] == .empty) return false;
    e[i] = x;
    return true;
}

pub fn setProperty(rt: *Runtime, base: Value, k: Key, x: Value, strict: bool) Error!void {
    if (base.isNullish()) return rt.throwType("Cannot set properties of {f} (setting '{f}')", .{ rt.fmtValue(base), rt.fmtKey(k) });
    const o = try rt.toObject(base);
    if (!try o.setWith(rt, k, x, base) and strict)
        return rt.throwType("Cannot assign to read only property '{f}' of {f}", .{ rt.fmtKey(k), rt.fmtValue(base) });
}

fn toKeyInPlace(rt: *Runtime) Error!void {
    const x = top(rt, 0).*;
    // Numbers and strings already convert the same way every time.
    if (x == .string or x == .symbol or x == .number) return;
    setTop(rt, 0, try rt.keyToValue(try rt.toKey(x)));
}

fn getPrivate(rt: *Runtime, x: Value, s: *v.Symbol) Error!Value {
    const k: Key = .{ .symbol = s };
    const p = (if (x == .object) x.object.privateGet(k) else null) orelse
        return rt.throwType("Cannot read private member {f} from an object whose class did not declare it", .{rt.fmtStr(s.description.?)});
    if (!p.attr.accessor) return p.value;
    const g = p.get orelse return rt.throwType("'{f}' was defined without a getter", .{rt.fmtStr(s.description.?)});
    return rt.call(.{ .object = g }, x, &.{});
}

fn setPrivate(rt: *Runtime, x: Value, s: *v.Symbol, value: Value) Error!void {
    const k: Key = .{ .symbol = s };
    const p = (if (x == .object) x.object.privateGet(k) else null) orelse
        return rt.throwType("Cannot write private member {f} to an object whose class did not declare it", .{rt.fmtStr(s.description.?)});
    if (p.attr.accessor) {
        const f = p.set orelse return rt.throwType("'{f}' was defined without a setter", .{rt.fmtStr(s.description.?)});
        _ = try rt.call(.{ .object = f }, x, &.{value});
        return;
    }
    if (!p.attr.writable) return rt.throwType("Private method '{f}' is not writable", .{rt.fmtStr(s.description.?)});
    try x.object.rawPut(rt, k, value, p.attr);
}

fn defPrivate(rt: *Runtime, o: *Object, s: *v.Symbol, value: Value, how: u8) Error!void {
    const k: Key = .{ .symbol = s };
    const cur = o.privateGet(k);
    if (how >= 2) {
        var get: ?*Object = if (how == 2) value.object else null;
        var set: ?*Object = if (how == 3) value.object else null;
        if (cur) |c| {
            // The other half of a getter/setter pair may already be there.
            if (!c.attr.accessor or (how == 2 and c.get != null) or (how == 3 and c.set != null)) return twice(rt, s);
            get = get orelse c.get;
            set = set orelse c.set;
        }
        return o.putAccessor(rt, k, get, set, .none);
    }
    if (cur != null) return twice(rt, s);
    try o.rawPut(rt, k, value, .{ .writable = how == 0 });
}

fn twice(rt: *Runtime, s: *v.Symbol) Error {
    return rt.throwType("Cannot initialize {f} twice on the same object", .{rt.fmtStr(s.description.?)});
}

/// CopyDataProperties, skipping the keys in `excluded`.
pub fn copyData(rt: *Runtime, dst: *Object, from: Value, excluded: []const Value) Error!void {
    if (from.isNullish()) return;
    const src = try rt.toObject(from);
    var keys = try src.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    var skip: std.HashMapUnmanaged(Key, void, Key.Context, 75) = .empty;
    defer skip.deinit(rt.gpa);
    for (excluded) |x| try skip.putContext(rt.gpa, try rt.toKey(x), {}, .{ .seed = rt.atoms.seed });
    const m = rt.heap.mark();
    for (keys.items) |k| {
        if (skip.containsContext(k, .{ .seed = rt.atoms.seed })) continue;
        const p = (try src.getOwn(rt, k)) orelse continue;
        if (!p.attr.enumerable) continue;
        try dst.createData(rt, k, try src.getWith(rt, k, .{ .object = src }));
        rt.heap.release(m);
        try rt.tick(1);
    }
}

// Operators -------------------------------------------------------------------------------

pub fn add(rt: *Runtime, a: Value, b: Value) Error!Value {
    if (a == .string and b == .string) return .{ .string = try string.concat(rt, a.string, b.string) };
    const x = try rt.toPrimitive(a, .default);
    const y = try rt.toPrimitive(b, .default);
    if (x == .string or y == .string) {
        const s = try rt.toStr(x);
        const t = try rt.toStr(y);
        return .{ .string = try string.concat(rt, s, t) };
    }
    const p = try rt.toNumeric(x);
    const q = try rt.toNumeric(y);
    if (p == .number and q == .number) return .{ .number = p.number + q.number };
    if (p == .bigint and q == .bigint) return .{ .bigint = try bigint.binary(rt, .add, p.bigint, q.bigint) };
    return mixed(rt);
}

fn mixed(rt: *Runtime) Error {
    return rt.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
}

pub fn arith(comptime op: Op, a: f64, b: f64) f64 {
    return switch (op) {
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        .mod => remainder(a, b),
        .exp => power(a, b),
        .bit_and => @floatFromInt(number.toInt32(a) & number.toInt32(b)),
        .bit_or => @floatFromInt(number.toInt32(a) | number.toInt32(b)),
        .bit_xor => @floatFromInt(number.toInt32(a) ^ number.toInt32(b)),
        .shl => @floatFromInt(number.toInt32(a) << @truncate(number.toUint32(b))),
        .sar => @floatFromInt(number.toInt32(a) >> @truncate(number.toUint32(b))),
        .shr => @floatFromInt(number.toUint32(a) >> @truncate(number.toUint32(b))),
        else => comptime unreachable,
    };
}

pub fn remainder(a: f64, b: f64) f64 {
    if (b == 0 or std.math.isInf(a) or a != a or b != b) return std.math.nan(f64);
    if (std.math.isInf(b) or a == 0) return a;
    const r = @rem(a, b);
    // The sign follows the dividend, zero included.
    return if (r == 0) std.math.copysign(@as(f64, 0), a) else r;
}

/// Number::exponentiate, which differs from IEEE pow at NaN and at ±1 ** ±Infinity.
pub fn power(a: f64, b: f64) f64 {
    if (b != b) return b;
    if (b == 0) return 1;
    if (@abs(a) == 1 and std.math.isInf(b)) return std.math.nan(f64);
    // Zeros and infinities follow IEEE; everything else is computed exactly enough to round.
    if (a == 0 or !std.math.isFinite(a) or !std.math.isFinite(b)) return std.math.pow(f64, a, b);
    return number.pow(a, b);
}

fn arithSlow(rt: *Runtime, comptime op: Op, a: Value, b: Value) Error!Value {
    const x = try rt.toNumeric(a);
    const y = try rt.toNumeric(b);
    if (x == .number and y == .number) return .{ .number = arith(op, x.number, y.number) };
    if (x != .bigint or y != .bigint) return mixed(rt);
    const o: bigint.Op = switch (op) {
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .exp => .exp,
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        .shl => .shl,
        .sar => .sar,
        else => return rt.throwType("BigInts have no unsigned right shift, use >> instead", .{}),
    };
    return .{ .bigint = try bigint.binary(rt, o, x.bigint, y.bigint) };
}

// Functions and classes -------------------------------------------------------------------

pub fn newClosure(rt: *Runtime, code: *Code, env: ?*Env) Error!*Object {
    const k = code.kind;
    const r = rt.realm;
    const proto = r.get(if (k.generator)
        (if (k.is_async) .async_generator_function_prototype else .generator_function_prototype)
    else if (k.is_async) .async_function_prototype else .function_prototype);
    const f = try Object.create(rt, proto, .{ .closure = .{ .code = code, .env = env } });
    f.flags.callable = true;
    try f.put(rt, rt.key(.length), .num(code.length), .config);
    try f.put(rt, rt.key(.name), .{ .string = code.name }, .config);
    if (k.generator) {
        const p = try Object.create(rt, r.get(if (k.is_async) .async_generator_prototype else .generator_prototype), .ordinary);
        try f.put(rt, rt.key(.prototype), .{ .object = p }, .{ .writable = true });
    } else if (!k.arrow and !k.method and !k.is_async and !k.class_constructor) {
        f.flags.constructor = true;
        const p = try rt.newObject();
        try p.put(rt, rt.key(.constructor), .{ .object = f }, .hidden);
        try f.put(rt, rt.key(.prototype), .{ .object = p }, .{ .writable = true });
    }
    return f;
}

fn defineClass(rt: *Runtime, code: *Code, env: ?*Env, has_heritage: bool, heritage: Value) Error![2]*Object {
    const r = rt.realm;
    var proto_parent: ?*Object = r.get(.object_prototype);
    var ctor_parent: *Object = r.get(.function_prototype);
    if (has_heritage) {
        if (heritage == .null) {
            proto_parent = null;
        } else {
            if (!heritage.isConstructor()) return rt.throwType("Class extends value {f} is not a constructor or null", .{rt.fmtValue(heritage)});
            const p = try heritage.object.get(rt, rt.key(.prototype));
            if (p != .object and p != .null) return rt.throwType("Class extends value does not have valid prototype property {f}", .{rt.fmtValue(p)});
            proto_parent = p.asObject();
            ctor_parent = heritage.object;
        }
    }
    const proto = try Object.create(rt, proto_parent, .ordinary);
    const c = try newClosure(rt, code, env);
    c.proto = ctor_parent;
    c.flags.constructor = true;
    c.data.closure.home = proto;
    try c.put(rt, rt.key(.prototype), .{ .object = proto }, .none);
    try proto.put(rt, rt.key(.constructor), .{ .object = c }, .hidden);
    return .{ c, proto };
}

fn nameFunction(rt: *Runtime, f: *Object, key: Value, prefix: u8) Error!void {
    var s = switch (key) {
        .symbol => |x| blk: {
            const d = x.description orelse break :blk rt.empty_string;
            if (x.private) break :blk d;
            var b: string.Builder = .init(rt);
            defer b.deinit();
            try b.unit('[');
            try b.string(d);
            try b.unit(']');
            break :blk try b.finish();
        },
        else => try rt.toStr(key),
    };
    if (prefix != 0) s = try string.concat(rt, try string.fromLatin1(rt, if (prefix == 1) "get " else "set "), s);
    try f.put(rt, rt.key(.name), .{ .string = s }, .config);
}

fn templateObject(rt: *Runtime, t: *bytecode.Template) Error!*Object {
    if (t.object) |o| return o;
    const cooked = try rt.newArray(t.cooked);
    const raw = try rt.newArray(t.raw);
    const frozen: v.Attr = .{ .enumerable = true };
    for (0..t.raw.len) |i| {
        try raw.rawPut(rt, .{ .index = @intCast(i) }, t.raw[i], frozen);
        try cooked.rawPut(rt, .{ .index = @intCast(i) }, t.cooked[i], frozen);
    }
    raw.flags.length_writable = false;
    raw.flags.extensible = false;
    try cooked.put(rt, rt.key(.raw), .{ .object = raw }, .none);
    cooked.flags.length_writable = false;
    cooked.flags.extensible = false;
    t.object = cooked;
    return cooked;
}

// Iteration -------------------------------------------------------------------------------

/// An iterator record for native code.
pub const Iterator = struct {
    object: *Object,
    next_method: Value,
    /// Temps mark that `release` returns to.
    m: usize = 0,

    pub fn init(rt: *Runtime, x: Value) Error!Iterator {
        if (!x.isNullish()) {
            const g = try rt.getV(x, rt.sym(.iterator));
            if (g.isCallable()) return fromMethod(rt, x, g.object);
        }
        return rt.throwType("{f} is not iterable", .{rt.fmtValue(x)});
    }

    pub fn fromMethod(rt: *Runtime, x: Value, g: *Object) Error!Iterator {
        const it = try rt.call(.{ .object = g }, x, &.{});
        if (it != .object) return rt.throwType("Result of the Symbol.iterator method is not an object", .{});
        return fromObject(rt, it.object);
    }

    /// GetIteratorDirect.
    pub fn fromObject(rt: *Runtime, o: *Object) Error!Iterator {
        try rt.heap.root(&o.cell);
        const n = try o.get(rt, rt.key(.next));
        return .{ .object = o, .next_method = n, .m = rt.heap.mark() };
    }

    /// The next value, or null at the end. A throw means the iterator itself failed.
    pub fn next(it: *Iterator, rt: *Runtime) Error!?Value {
        const r = try it.step(rt) orelse return null;
        return try r.get(rt, rt.key(.value));
    }

    /// The next result, its value not read, or null at the end.
    pub fn step(it: *Iterator, rt: *Runtime) Error!?*Object {
        const r = try rt.call(it.next_method, .{ .object = it.object }, &.{});
        if (r != .object) return rt.throwType("Iterator result {f} is not an object", .{rt.fmtValue(r)});
        return if (rt.toBoolean(try r.object.get(rt, rt.key(.done)))) null else r.object;
    }

    /// Drop temporary roots made since the iterator was opened; call once per iteration.
    pub fn release(it: *Iterator, rt: *Runtime) void {
        rt.heap.release(it.m);
    }

    /// Close after a failure in the loop body; returns that failure.
    pub fn fail(it: *Iterator, rt: *Runtime, e: Error) Error {
        if (e != error.Throw) return e;
        const saved = try rt.catchValue();
        closeIteratorQuietly(rt, it.object) catch |x| return x;
        return rt.throwValue(saved);
    }

    pub fn close(it: *Iterator, rt: *Runtime) Error!void {
        return closeIterator(rt, it.object);
    }
};

/// Advance the record at stack index `rec`: null (and marked done) at the end.
fn iterStep(rt: *Runtime, rec: usize) Error!?Value {
    if (rt.stack[rec + 2].bool) return null;
    rt.stack[rec + 2] = .{ .bool = true };
    const n = rt.stack[rec + 1];
    const it = rt.stack[rec];
    if (it == .object and n == .object and n.object.data == .native and n.object.data.native.realm == rt.realm) direct: {
        // The engine's own iterators: nobody could see the result object.
        const f = n.object.data.native;
        const x: ?Value = switch (it.object.data) {
            .array_iter => blk: {
                if (f.f != array.iteratorNext) break :direct;
                try rt.tick(1);
                break :blk try array.iteratorStep(rt, it.object);
            },
            .map_iter => |m| blk: {
                if (f.f != collections.iteratorNext or (f.magic & 1 == 0) != m.is_map) break :direct;
                try rt.tick(1);
                break :blk try collections.iteratorStep(rt, it.object);
            },
            .coroutine => |co| blk: {
                if (f.f != generator.generatorResume or f.magic != @intFromEnum(Mode.next) or co.kind != .generator) break :direct;
                if (co.state != .start and co.state != .suspended) break :direct;
                try rt.tick(1);
                const x = try resumeCoroutine(rt, it.object, .next, .undefined);
                // `yield*` hands on the inner iterator's own result object.
                if (co.signal == .yield and co.raw) return unwrapStep(rt, rec, x);
                break :blk if (co.state == .done) null else x;
            },
            else => break :direct,
        };
        try rt.rootValue(x orelse return null);
        rt.stack[rec + 2] = .{ .bool = false };
        return x;
    }
    return unwrapStep(rt, rec, try rt.call(n, it, &.{}));
}

fn unwrapStep(rt: *Runtime, rec: usize, r: Value) Error!?Value {
    if (r != .object) return rt.throwType("Iterator result {f} is not an object", .{rt.fmtValue(r)});
    if (rt.toBoolean(try r.object.get(rt, rt.key(.done)))) return null;
    const x = try r.object.get(rt, rt.key(.value));
    rt.stack[rec + 2] = .{ .bool = false };
    return x;
}

pub fn closeIterator(rt: *Runtime, it: *Object) Error!void {
    const m = (try it.getMethod(rt, rt.key(.@"return"))) orelse return;
    const r = try rt.call(.{ .object = m }, .{ .object = it }, &.{});
    if (r != .object) return rt.throwType("{f} is not an object", .{rt.fmtValue(r)});
}

/// Close while another exception is on its way: this one's own exceptions are dropped.
pub fn closeIteratorQuietly(rt: *Runtime, it: *Object) error{ OutOfMemory, Terminated, Throw }!void {
    closeIterator(rt, it) catch |e| switch (e) {
        error.Throw => rt.exception = .undefined,
        else => return e,
    };
}

fn asyncReturn(rt: *Runtime, it: *Object) Error!?Value {
    const m = (try it.getMethod(rt, rt.key(.@"return"))) orelse return null;
    return try rt.call(.{ .object = m }, .{ .object = it }, &.{});
}

fn forInStart(rt: *Runtime, x: Value) Error!*Object {
    const o: ?*Object = if (x.isNullish()) null else try rt.toObject(x);
    const d = try rt.gpa.create(obj.ForIn);
    d.* = .{ .object = o };
    const it = Object.create(rt, null, .{ .for_in = d }) catch |e| {
        rt.gpa.destroy(d);
        return e;
    };
    if (o) |p| d.keys = try p.ownKeys(rt);
    return it;
}

/// The next enumerable string key that still exists, walking the prototype chain and
/// skipping names already seen.
fn forInNext(rt: *Runtime, it: *Object) Error!?Value {
    const d = it.data.for_in;
    while (d.object) |o| {
        while (d.pos < d.keys.items.len) {
            const k = d.keys.items[d.pos];
            d.pos += 1;
            try rt.tick(1);
            if (k == .symbol) continue;
            if (d.seen.containsContext(k, .{ .seed = rt.atoms.seed })) continue;
            const p = (try o.getOwn(rt, k)) orelse continue;
            try d.seen.putContext(rt.gpa, k, {}, .{ .seed = rt.atoms.seed });
            if (!p.attr.enumerable) continue;
            return try rt.keyToValue(k);
        }
        const next = try o.getProto(rt);
        d.object = next;
        d.pos = 0;
        d.keys.deinit(rt.gpa);
        d.keys = .empty;
        if (next) |p| d.keys = try p.ownKeys(rt);
    }
    return null;
}
