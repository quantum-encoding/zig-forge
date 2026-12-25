//! Name lookups the compiler could not resolve: globals, `with`, and direct eval.
const std = @import("std");
const v = @import("value.zig");
const bytecode = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const module = @import("module.zig");
const Runtime = @import("runtime.zig").Runtime;
const String = @import("string.zig").String;
const Env = @import("env.zig").Env;
const vm = @import("vm.zig");
const Object = @import("object.zig").Object;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

pub const How = enum { plain, typeof };

fn notDefined(rt: *Runtime, name: *String) Error {
    return rt.throwReference("{f} is not defined", .{rt.fmtStr(name)});
}

fn early(rt: *Runtime, name: *String) Error {
    if (name.len > 0 and name.flat().at(0) == '.')
        return rt.throwReference("Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
    return rt.throwReference("Cannot access '{f}' before initialization", .{rt.fmtStr(name)});
}

pub fn slotName(e: *Env, slot: u16) ?*String {
    const info = e.info orelse return null;
    for (info.vars) |x| if (x.kind != .import and x.slot == slot) return x.name;
    return null;
}

fn findVar(e: *Env, name: *String) ?*const bytecode.ScopeInfo.Var {
    const info = e.info orelse return null;
    for (info.vars) |*x| if (x.name == name) return x;
    return null;
}

fn isInternal(name: *String) bool {
    return name.len > 0 and (name.flat().at(0) == '.' or name.flat().at(0) == '#');
}

// Globals ---------------------------------------------------------------------------------

pub fn getGlobal(rt: *Runtime, name: *String, typeof: bool) Error!Value {
    const r = rt.realm;
    if (r.lex.get(name)) |x| {
        if (x.value == .empty) return early(rt, name);
        return x.value;
    }
    const k: Key = .{ .string = name };
    const g = r.global;
    if (!try g.has(rt, k)) {
        if (typeof) return .undefined;
        return notDefined(rt, name);
    }
    return g.getWith(rt, k, .{ .object = r.global_this });
}

pub fn putGlobal(rt: *Runtime, name: *String, x: Value, strict: bool) Error!void {
    const r = rt.realm;
    if (r.lex.getPtr(name)) |p| {
        if (p.value == .empty) return early(rt, name);
        if (p.constant) return rt.throwType("Assignment to constant variable.", .{});
        p.value = x;
        return;
    }
    const k: Key = .{ .string = name };
    if (strict and !try r.global.has(rt, k)) return notDefined(rt, name);
    try putObject(rt, r.global, k, x, strict);
}

fn putObject(rt: *Runtime, o: *Object, k: Key, x: Value, strict: bool) Error!void {
    if (!try o.setWith(rt, k, x, .{ .object = o }) and strict)
        return rt.throwType("Cannot assign to read only property '{f}'", .{rt.fmtKey(k)});
}

// By name through environments ------------------------------------------------------------

const Hit = union(enum) {
    slot: struct { env: *Env, info: *const bytecode.ScopeInfo.Var },
    object: *Object,
    global,
};

/// Find the environment binding `name`. `with` objects are asked observably.
fn find(rt: *Runtime, start: ?*Env, name: *String) Error!Hit {
    const internal = isInternal(name);
    const k: Key = .{ .string = name };
    var env = start;
    while (env) |e| : (env = e.parent) {
        try rt.tick(1 + (if (e.info) |i| i.vars.len / 4 else 0));
        if (e.with) {
            if (internal) continue;
            const o = e.object.?;
            if (!try o.has(rt, k)) continue;
            const u = try o.get(rt, rt.sym(.unscopables));
            if (u == .object and rt.toBoolean(try u.object.get(rt, k))) continue;
            return .{ .object = o };
        }
        if (!internal) if (e.object) |o| if (try o.hasOwn(rt, k)) return .{ .object = o };
        if (findVar(e, name)) |x| return .{ .slot = .{ .env = e, .info = x } };
    }
    return .global;
}

fn readSlot(rt: *Runtime, e: *Env, x: *const bytecode.ScopeInfo.Var) Error!Value {
    if (x.kind == .import) return module.readImport(rt, e.code.?.module.?, x.slot);
    const r = e.slots[x.slot];
    if (r == .empty) return early(rt, x.name);
    return r;
}

fn writeSlot(rt: *Runtime, e: *Env, x: *const bytecode.ScopeInfo.Var, value: Value, strict: bool) Error!void {
    switch (x.kind) {
        .fn_name => {
            if (strict) return rt.throwType("Assignment to constant variable.", .{});
            return;
        },
        .import => return rt.throwType("Assignment to constant variable.", .{}),
        else => {},
    }
    const p = &e.slots[x.slot];
    if (p.* == .empty) return early(rt, x.name);
    if (x.kind == .constant) return rt.throwType("Assignment to constant variable.", .{});
    p.* = value;
}

pub fn getName(rt: *Runtime, env: ?*Env, name: *String, how: How, strict: bool) Error!Value {
    var this: Value = .undefined;
    return getNameThis(rt, env, name, how, strict, &this);
}

/// Also reports the `this` a call through a `with` object uses.
pub fn getNameThis(rt: *Runtime, env: ?*Env, name: *String, how: How, strict: bool, this: *Value) Error!Value {
    switch (try find(rt, env, name)) {
        .slot => |s| return readSlot(rt, s.env, s.info),
        .object => |o| {
            if (isWith(env, o)) this.* = .{ .object = o };
            return readObject(rt, o, name, how == .typeof, strict);
        },
        .global => return getGlobal(rt, name, how == .typeof),
    }
}

/// Variables eval declared live in an object too, but calls through them pass undefined.
fn isWith(env: ?*Env, o: *Object) bool {
    var e = env;
    while (e) |x| : (e = x.parent) if (x.object == o) return x.with;
    return false;
}

fn readObject(rt: *Runtime, o: *Object, name: *String, typeof: bool, strict: bool) Error!Value {
    const k: Key = .{ .string = name };
    if (!try o.has(rt, k)) {
        if (strict and !typeof) return notDefined(rt, name);
        return .undefined;
    }
    return o.get(rt, k);
}

/// A reference kept on the stack while the right-hand side runs: the environment or object
/// holding the binding, null for a global that exists, undefined for one that does not.
pub fn resolve(rt: *Runtime, env: ?*Env, name: *String) Error!Value {
    return switch (try find(rt, env, name)) {
        .slot => |s| .{ .env = s.env },
        .object => |o| .{ .object = o },
        .global => if (rt.realm.lex.contains(name) or try rt.realm.global.has(rt, .{ .string = name })) .null else .undefined,
    };
}

pub fn getRef(rt: *Runtime, r: Value, name: *String, strict: bool) Error!Value {
    return switch (r) {
        .env => |e| readSlot(rt, e.?, findVar(e.?, name).?),
        .object => |o| readObject(rt, o, name, false, strict),
        .null => getGlobal(rt, name, false),
        else => notDefined(rt, name),
    };
}

pub fn putRef(rt: *Runtime, r: Value, name: *String, x: Value, strict: bool) Error!void {
    const k: Key = .{ .string = name };
    switch (r) {
        .env => |e| try writeSlot(rt, e.?, findVar(e.?, name).?, x, strict),
        .object => |o| {
            if (!try o.has(rt, k) and strict) return notDefined(rt, name);
            try putObject(rt, o, k, x, strict);
        },
        .null => try putGlobal(rt, name, x, strict),
        else => {
            if (strict) return notDefined(rt, name);
            try putObject(rt, rt.realm.global, k, x, false);
        },
    }
}

pub fn deleteName(rt: *Runtime, env: ?*Env, name: *String) Error!bool {
    switch (try find(rt, env, name)) {
        .slot => return false,
        .object => |o| return o.delete(rt, .{ .string = name }),
        .global => {
            if (rt.realm.lex.contains(name)) return false;
            return rt.realm.global.delete(rt, .{ .string = name });
        },
    }
}

/// `super()` inside eval binds the `this` of the constructor around it.
pub fn bindThis(rt: *Runtime, env: ?*Env, name: *String, this: Value) Error!void {
    const hit = try find(rt, env, name);
    if (hit != .slot) return rt.throwInternal("no this binding", .{});
    const p = &hit.slot.env.slots[hit.slot.info.slot];
    if (p.* != .empty) return rt.throwReference("Super constructor may only be called once", .{});
    p.* = this;
}

// Declarations ----------------------------------------------------------------------------

fn redeclared(rt: *Runtime, name: *String) Error {
    return rt.throwSyntaxMsg("Identifier '{f}' has already been declared", .{rt.fmtStr(name)});
}

fn canDeclareVar(rt: *Runtime, name: *String) Error!bool {
    const g = rt.realm.global;
    return try g.hasOwn(rt, .{ .string = name }) or try g.isExtensible(rt);
}

fn canDeclareFunction(rt: *Runtime, name: *String) Error!bool {
    const g = rt.realm.global;
    const p = (try g.getOwn(rt, .{ .string = name })) orelse return g.isExtensible(rt);
    return p.attr.configurable or (!p.attr.accessor and p.attr.writable and p.attr.enumerable);
}

fn createVar(rt: *Runtime, name: *String, deletable: bool) Error!void {
    const g = rt.realm.global;
    const k: Key = .{ .string = name };
    if (try g.hasOwn(rt, k)) return;
    try g.defineOrThrow(rt, k, .{ .value = .undefined, .writable = true, .enumerable = true, .configurable = deletable });
}

/// GlobalDeclarationInstantiation: every check first, then the bindings.
pub fn declareGlobals(rt: *Runtime, d: *const bytecode.Decls) Error!void {
    const r = rt.realm;
    for (d.lexical) |x| {
        if (r.lex.contains(x.name)) return redeclared(rt, x.name);
        if (try r.global.getOwn(rt, .{ .string = x.name })) |p| if (!p.attr.configurable) return redeclared(rt, x.name);
    }
    for (d.functions) |n| if (r.lex.contains(n)) return redeclared(rt, n);
    for (d.vars) |n| if (r.lex.contains(n)) return redeclared(rt, n);
    for (d.functions) |n| if (!try canDeclareFunction(rt, n))
        return rt.throwType("Cannot redefine global function '{f}'", .{rt.fmtStr(n)});
    for (d.vars) |n| if (!try canDeclareVar(rt, n))
        return rt.throwType("Cannot declare global variable '{f}'", .{rt.fmtStr(n)});
    for (d.annexb) |n| {
        if (r.lex.contains(n) or !try canDeclareFunction(rt, n)) continue;
        try createVar(rt, n, false);
    }
    if (d.lexical.len != 0) {
        rt.next_shape_id += 1;
        r.lex_id = rt.next_shape_id;
    }
    try r.lex.ensureUnusedCapacity(rt.gpa, @intCast(d.lexical.len));
    for (d.lexical) |x| r.lex.putAssumeCapacity(x.name, .{ .value = .empty, .constant = x.constant });
    for (d.vars) |n| try createVar(rt, n, false);
}

pub fn defineGlobalFunction(rt: *Runtime, name: *String, f: Value, deletable: bool) Error!void {
    const g = rt.realm.global;
    const k: Key = .{ .string = name };
    const cur = try g.getOwn(rt, k);
    if (cur == null or cur.?.attr.configurable) {
        try g.defineOrThrow(rt, k, .{ .value = f, .writable = true, .enumerable = true, .configurable = deletable });
    } else try g.defineOrThrow(rt, k, .{ .value = f });
    try g.set(rt, k, f);
}

/// The environment where sloppy eval code puts its `var`s; null is the global object.
fn varEnv(start: ?*Env) ?*Env {
    var env = start;
    while (env) |e| : (env = e.parent) if (e.info) |i| if (i.is_var_scope) return e;
    return null;
}

/// Whether a lexical binding between the eval and its variable scope blocks `var name`.
fn blocked(rt: *Runtime, start: ?*Env, name: *String) bool {
    const stop = varEnv(start);
    var env = start;
    while (env) |e| : (env = e.parent) {
        if (!e.with) if (findVar(e, name)) |x| {
            if (x.lexical and x.kind != .catch_param) return true;
            if (e.info.?.params and x.kind == .variable) return true;
        };
        if (e == stop) return false;
    }
    return rt.realm.lex.contains(name);
}

fn varObject(rt: *Runtime, e: *Env) Error!*Object {
    if (e.object) |o| return o;
    const o = try Object.create(rt, null, .ordinary);
    e.object = o;
    return o;
}

fn isDeclared(rt: *Runtime, e: *Env, name: *String) Error!bool {
    if (findVar(e, name)) |x| if (x.kind != .fn_name) return true;
    const o = e.object orelse return false;
    return o.hasOwn(rt, .{ .string = name });
}

fn createEvalVar(rt: *Runtime, target: ?*Env, name: *String) Error!void {
    const e = target orelse return createVar(rt, name, true);
    if (try isDeclared(rt, e, name)) return;
    try (try varObject(rt, e)).put(rt, .{ .string = name }, .undefined, .all);
}

/// EvalDeclarationInstantiation for sloppy code.
pub fn declareEval(rt: *Runtime, d: *const bytecode.Decls, env: ?*Env) Error!void {
    const target = varEnv(env);
    for (d.functions) |n| if (blocked(rt, env, n)) return redeclared(rt, n);
    for (d.vars) |n| if (blocked(rt, env, n)) return redeclared(rt, n);
    if (target == null) {
        for (d.functions) |n| if (!try canDeclareFunction(rt, n))
            return rt.throwType("Cannot redefine global function '{f}'", .{rt.fmtStr(n)});
        for (d.vars) |n| if (!try canDeclareVar(rt, n))
            return rt.throwType("Cannot declare global variable '{f}'", .{rt.fmtStr(n)});
    }
    for (d.annexb) |n| {
        if (blocked(rt, env, n)) continue;
        if (target == null and !try canDeclareFunction(rt, n)) continue;
        try createEvalVar(rt, target, n);
    }
    for (d.vars) |n| try createEvalVar(rt, target, n);
}

pub fn defineEvalFunction(rt: *Runtime, env: ?*Env, name: *String, f: Value) Error!void {
    const e = varEnv(env) orelse return defineGlobalFunction(rt, name, f, true);
    if (findVar(e, name)) |x| if (x.kind != .fn_name) {
        e.slots[x.slot] = f;
        return;
    };
    try (try varObject(rt, e)).put(rt, .{ .string = name }, f, .all);
}

/// Annex B.3.3: a block function was reached; copy it to the variable, if one was made.
pub fn annexB(rt: *Runtime, env: ?*Env, name: *String, f: Value) Error!void {
    if (blocked(rt, env, name)) return;
    const k: Key = .{ .string = name };
    const e = varEnv(env) orelse {
        if (try rt.realm.global.has(rt, k)) try putObject(rt, rt.realm.global, k, f, false);
        return;
    };
    if (findVar(e, name)) |x| if (x.kind != .fn_name) {
        e.slots[x.slot] = f;
        return;
    };
    if (e.object) |o| if (try o.hasOwn(rt, k)) try o.put(rt, k, f, .all);
}

// Eval ------------------------------------------------------------------------------------

pub fn directEval(rt: *Runtime, x: Value, ctx: bytecode.EvalContext, env: ?*Env) Error!Value {
    if (x != .string) return x;
    var names: std.ArrayList(*String) = .empty;
    defer names.deinit(rt.gpa);
    var e = env;
    while (e) |s| : (e = s.parent) if (s.info) |i| for (i.vars) |y| {
        if (y.name.len > 0 and y.name.flat().at(0) == '#') try names.append(rt.gpa, y.name);
    };
    const code = try compiler.compile(rt, x.string, .{
        .mode = .eval,
        .strict = ctx.strict,
        .direct = true,
        .eval = ctx,
        .private_names = names.items,
    });
    return runEval(rt, code, env);
}

pub fn indirectEval(rt: *Runtime, x: Value) Error!Value {
    if (x != .string) return x;
    return runEval(rt, try compiler.compile(rt, x.string, .{ .mode = .eval }), null);
}

fn runEval(rt: *Runtime, code: *bytecode.Code, env: ?*Env) Error!Value {
    const f = try Object.create(rt, null, .{ .closure = .{ .code = code, .env = env } });
    f.flags.callable = true;
    return vm.call(rt, .{ .object = f }, .{ .object = rt.realm.global_this }, &.{});
}
