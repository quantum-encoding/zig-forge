//! RegExp objects: constructor, exec and the Symbol.* methods strings delegate to.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const convert = @import("../convert.zig");
const bytecode = @import("../bytecode.zig");
const regexp = @import("../regexp.zig");
const function = @import("function.zig");
const array = @import("array.zig");
const text = @import("text.zig");
const Runtime = @import("../runtime.zig").Runtime;
const String = string.String;
const Builder = string.Builder;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

/// Takes over the caller's reference to `prog`, also on failure.
pub fn create(rt: *Runtime, proto: *Object, source: *String, flags: *String, prog: *regexp.Program) Error!*Object {
    const r = rt.gpa.create(obj.RegExp) catch |e| {
        prog.release(rt.gpa);
        return e;
    };
    r.* = .{ .source = source, .flags = flags, .program = prog };
    const o = Object.create(rt, proto, .{ .regexp = r }) catch |e| {
        prog.release(rt.gpa);
        rt.gpa.destroy(r);
        return e;
    };
    try o.put(rt, rt.key(.lastIndex), .zero, .{ .writable = true });
    return o;
}

pub fn fromLiteral(rt: *Runtime, l: *const bytecode.RegExpLiteral) Error!*Object {
    l.program.retain();
    return create(rt, rt.realm.get(.regexp_prototype), l.source, l.flags, l.program);
}

/// RegExpCreate on strings already converted.
pub fn compileNew(rt: *Runtime, proto: *Object, source: *String, flags: *String) Error!*Object {
    const f = regexp.Flags.parse(try flags.view(rt)) orelse
        return rt.throwSyntaxMsg("Invalid flags supplied to RegExp constructor '{f}'", .{rt.fmtStr(flags)});
    try rt.heap.root(&source.cell);
    try rt.heap.root(&flags.cell);
    return create(rt, proto, source, flags, try rt.compileRegExp(try source.view(rt), f, .{}));
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const pattern = c.arg(0);
    const flags = c.arg(1);
    const is_re = try text.isRegExp(rt, pattern);
    const nt = c.new_target orelse blk: {
        if (is_re and flags == .undefined) {
            const k = try pattern.object.get(rt, rt.key(.constructor));
            if (k == .object and k.object == c.func) return pattern;
        }
        break :blk c.func;
    };
    var p = pattern;
    var f = flags;
    if (pattern == .object and pattern.object.data == .regexp) {
        p = .{ .string = pattern.object.data.regexp.source };
        if (flags == .undefined) f = .{ .string = pattern.object.data.regexp.flags };
    } else if (is_re) {
        p = try pattern.object.get(rt, rt.key(.source));
        if (flags == .undefined) f = try pattern.object.get(rt, rt.key(.flags));
    }
    const proto = try function.prototypeFor(rt, nt, .regexp_prototype);
    const s = if (p == .undefined) rt.empty_string else try rt.toStr(p);
    try rt.heap.root(&s.cell);
    const fs = if (f == .undefined) rt.empty_string else try rt.toStr(f);
    return .{ .object = try compileNew(rt, proto, s, fs) };
}

fn compile(rt: *Runtime, c: *const Call) Error!Value {
    const o = try self(rt, c);
    const p = c.arg(0);
    var s: *String = rt.empty_string;
    var f: *String = rt.empty_string;
    if (p == .object and p.object.data == .regexp) {
        if (c.arg(1) != .undefined) return rt.throwType("Invalid flags", .{});
        s = p.object.data.regexp.source;
        f = p.object.data.regexp.flags;
    } else {
        if (p != .undefined) s = try rt.toStr(p);
        try rt.heap.root(&s.cell);
        if (c.arg(1) != .undefined) f = try rt.toStr(c.arg(1));
    }
    const fresh = try compileNew(rt, rt.realm.get(.regexp_prototype), s, f);
    std.mem.swap(obj.RegExp, o.data.regexp, fresh.data.regexp);
    try setLastIndex(rt, o, 0);
    return c.this;
}

fn self(rt: *Runtime, c: *const Call) Error!*Object {
    if (c.this == .object and c.this.object.data == .regexp) return c.this.object;
    return rt.throwType("Receiver is not a RegExp", .{});
}

fn thisObject(rt: *Runtime, c: *const Call) Error!*Object {
    if (c.this == .object) return c.this.object;
    return rt.throwType("RegExp.prototype method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
}

fn setLastIndex(rt: *Runtime, o: *Object, n: u64) Error!void {
    try o.set(rt, rt.key(.lastIndex), .num(n));
}

fn lastIndex(rt: *Runtime, o: *Object) Error!u64 {
    return rt.toLength(try o.get(rt, rt.key(.lastIndex)));
}

const unset = std.math.maxInt(u32);

/// RegExpBuiltinExec.
fn builtinExec(rt: *Runtime, o: *Object, s: *String) Error!?*Object {
    var at = try lastIndex(rt, o);
    const r = o.data.regexp;
    const prog = r.program;
    // User code cannot run below, but `compile` could already have swapped the program.
    prog.retain();
    defer prog.release(rt.gpa);
    const f = prog.flags;
    if (!f.global and !f.sticky) at = 0;
    const w = try s.view(rt);
    const caps = (if (at > w.len()) null else try regexp.exec(rt, prog, w, @intCast(at), f.sticky)) orelse {
        if (f.global or f.sticky) try setLastIndex(rt, o, 0);
        return null;
    };
    defer rt.gpa.free(caps);
    if (f.global or f.sticky) try setLastIndex(rt, o, caps[1]);

    const out = try rt.newArray(&.{});
    const named = prog.hasNames();
    const groups: Value = if (named) .{ .object = try Object.create(rt, null, .ordinary) } else .undefined;
    const indices: ?*Object = if (f.indices) try rt.newArray(&.{}) else null;
    const igroups: Value = if (f.indices and named) .{ .object = try Object.create(rt, null, .ordinary) } else .undefined;
    for (0..prog.ncaps) |i| {
        const a = caps[i * 2];
        const b = caps[i * 2 + 1];
        const x: Value = if (a == unset) .undefined else .{ .string = try string.fromView(rt, w.slice(a, b)) };
        try array.append(rt, out, x);
        const name = prog.group_names[i];
        if (name) |n| try groups.object.put(rt, try rt.toKeyString(n), x, .all);
        if (indices) |ix| {
            const pair: Value = if (a == unset) .undefined else .{ .object = try rt.newArray(&.{ .num(a), .num(b) }) };
            try array.append(rt, ix, pair);
            if (name) |n| try igroups.object.put(rt, try rt.toKeyString(n), pair, .all);
        }
    }
    try out.put(rt, rt.key(.index), .num(caps[0]), .all);
    try out.put(rt, rt.key(.input), .{ .string = s }, .all);
    try out.put(rt, rt.key(.groups), groups, .all);
    if (indices) |ix| {
        try ix.put(rt, rt.key(.groups), igroups, .all);
        try out.put(rt, rt.key(.indices), .{ .object = ix }, .all);
    }
    return out;
}

/// RegExpExec: a user-defined `exec` wins.
fn execAny(rt: *Runtime, o: *Object, s: *String) Error!?*Object {
    const f = try o.get(rt, rt.key(.exec));
    if (f.isCallable()) {
        const r = try rt.call(f, .{ .object = o }, &.{.{ .string = s }});
        if (r == .null) return null;
        if (r != .object) return rt.throwType("object null is not a function", .{});
        return r.object;
    }
    if (o.data != .regexp) return rt.throwType("RegExp.prototype.exec called on incompatible receiver", .{});
    return builtinExec(rt, o, s);
}

fn exec(rt: *Runtime, c: *const Call) Error!Value {
    const o = try self(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    return Value.from(try builtinExec(rt, o, s));
}

fn testFn(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    return .{ .bool = try execAny(rt, o, s) != null };
}

fn toString(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    var b: Builder = .init(rt);
    defer b.deinit();
    try b.unit('/');
    try b.string(try rt.toStr(try o.get(rt, rt.key(.source))));
    try b.unit('/');
    try b.string(try rt.toStr(try o.get(rt, rt.key(.flags))));
    return .{ .string = try b.finish() };
}

fn sourceGetter(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    if (o.data != .regexp) {
        if (o == rt.realm.get(.regexp_prototype)) return .{ .string = try string.fromLatin1(rt, "(?:)") };
        return rt.throwType("RegExp.prototype.source getter called on non-RegExp object", .{});
    }
    const s = o.data.regexp.source;
    if (s.len == 0) return .{ .string = try string.fromLatin1(rt, "(?:)") };
    // EscapeRegExpPattern: `/` outside a class and line terminators.
    const w = try s.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var in_class = false;
    var i: usize = 0;
    while (i < w.len()) : (i += 1) {
        var x = w.at(i);
        const escaped = x == '\\' and i + 1 < w.len();
        if (escaped) {
            i += 1;
            x = w.at(i);
            if (x != '\n' and x != '\r' and x != 0x2028 and x != 0x2029) {
                try b.unit('\\');
                try b.unit(x);
                continue;
            }
        } else if (x == '[') in_class = true else if (x == ']') in_class = false;
        switch (x) {
            '/' => try b.latin1(if (in_class) "/" else "\\/"),
            '\n' => try b.latin1("\\n"),
            '\r' => try b.latin1("\\r"),
            0x2028 => try b.latin1("\\u2028"),
            0x2029 => try b.latin1("\\u2029"),
            else => try b.unit(x),
        }
    }
    return .{ .string = try b.finish() };
}

const flag_names = [_][]const u8{ "hasIndices", "global", "ignoreCase", "multiline", "dotAll", "unicode", "sticky" };
const flag_chars = "dgimsuy";

fn flagsGetter(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    var buf: [flag_names.len + 1]u8 = undefined;
    var n: usize = 0;
    // `unicodeSets` sits between unicode and sticky in the specification's order.
    for (flag_names, flag_chars) |name, ch| {
        if (rt.toBoolean(try o.get(rt, .{ .string = try rt.intern(.{ .latin1 = name }) }))) {
            buf[n] = ch;
            n += 1;
        }
    }
    return .{ .string = try string.fromLatin1(rt, buf[0..n]) };
}

fn flagGetter(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    if (o.data != .regexp) {
        if (o == rt.realm.get(.regexp_prototype)) return .undefined;
        return rt.throwType("RegExp flag getter called on non-RegExp object", .{});
    }
    const w = try o.data.regexp.flags.view(rt);
    return .{ .bool = w.indexOf(.{ .latin1 = flag_chars[c.native().magic..][0..1] }, 0) != null };
}

fn advance(w: string.View, i: u64, unicode: bool) u64 {
    if (!unicode or i + 1 >= w.len()) return i + 1;
    return i + w.codePoint(@intCast(i)).len;
}

fn hasFlag(rt: *Runtime, flags: *String, ch: u8) Error!bool {
    return (try flags.view(rt)).indexOf(.{ .latin1 = &.{ch} }, 0) != null;
}

fn flagsOf(rt: *Runtime, o: *Object) Error!*String {
    return rt.toStr(try o.get(rt, rt.key(.flags)));
}

fn matchString(rt: *Runtime, r: *Object) Error!*String {
    return rt.toStr(try r.get(rt, .{ .index = 0 }));
}

fn match(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const flags = try flagsOf(rt, o);
    if (!try hasFlag(rt, flags, 'g')) return Value.from(try execAny(rt, o, s));
    const uni = try hasFlag(rt, flags, 'u');
    try setLastIndex(rt, o, 0);
    const out = try rt.newArray(&.{});
    const m = rt.heap.mark();
    while (try execAny(rt, o, s)) |r| {
        try rt.tick(1);
        const t = try matchString(rt, r);
        try array.append(rt, out, .{ .string = t });
        if (t.len == 0) try setLastIndex(rt, o, advance(try s.view(rt), try lastIndex(rt, o), uni));
        rt.heap.release(m);
    }
    return if (out.array_len == 0) .null else .{ .object = out };
}

fn matchAll(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const k = try convert.speciesConstructor(rt, o, (try rt.realm.global.get(rt, .{ .string = try rt.intern(.{ .latin1 = "RegExp" }) })).object);
    const flags = try flagsOf(rt, o);
    const re = (try rt.construct(k, &.{ .{ .object = o }, .{ .string = flags } }, k)).object;
    try setLastIndex(rt, re, try lastIndex(rt, o));
    const T = std.meta.Child(@FieldType(obj.Data, "regexp_iter"));
    const d = try rt.gpa.create(T);
    errdefer rt.gpa.destroy(d);
    d.* = .{ .regexp = re, .string = s, .global = try hasFlag(rt, flags, 'g'), .unicode = try hasFlag(rt, flags, 'u'), .done = false };
    return .{ .object = try Object.create(rt, rt.realm.get(.regexp_iterator_prototype), .{ .regexp_iter = d }) };
}

pub fn iteratorNext(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .regexp_iter) return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    const d = c.this.object.data.regexp_iter;
    if (d.done) return rt.iterResult(.undefined, true);
    const r = (try execAny(rt, d.regexp, d.string)) orelse {
        d.done = true;
        return rt.iterResult(.undefined, true);
    };
    if (!d.global) {
        d.done = true;
    } else if ((try matchString(rt, r)).len == 0)
        try setLastIndex(rt, d.regexp, advance(try d.string.view(rt), try lastIndex(rt, d.regexp), d.unicode));
    return rt.iterResult(.{ .object = r }, false);
}

fn search(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const before = try o.get(rt, rt.key(.lastIndex));
    if (!try rt.sameValue(before, .zero)) try setLastIndex(rt, o, 0);
    const r = try execAny(rt, o, s);
    if (!try rt.sameValue(try o.get(rt, rt.key(.lastIndex)), before)) try o.set(rt, rt.key(.lastIndex), before);
    return if (r) |x| try x.get(rt, rt.key(.index)) else .num(-1);
}

fn replace(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    var with = c.arg(1);
    if (!with.isCallable()) with = .{ .string = try rt.toStr(with) };
    try rt.rootValue(with);
    const flags = try flagsOf(rt, o);
    const global = try hasFlag(rt, flags, 'g');
    const uni = try hasFlag(rt, flags, 'u');
    if (global) try setLastIndex(rt, o, 0);
    const w = try s.view(rt);
    // Every match is found before any replacement runs.
    const results = try rt.newArray(&.{});
    while (try execAny(rt, o, s)) |r| {
        try rt.tick(1);
        try array.append(rt, results, .{ .object = r });
        if (!global) break;
        if ((try matchString(rt, r)).len == 0) try setLastIndex(rt, o, advance(w, try lastIndex(rt, o), uni));
    }
    var b: Builder = .init(rt);
    defer b.deinit();
    var next: usize = 0;
    var args: std.ArrayList(Value) = .empty;
    defer args.deinit(rt.gpa);
    const m = rt.heap.mark();
    for (0..results.array_len) |i| {
        defer rt.heap.release(m);
        const r = results.elements.items[i].object;
        const n = (try rt.toLength(try r.get(rt, rt.key(.length)))) -| 1;
        const matched = try matchString(rt, r);
        try rt.heap.root(&matched.cell);
        const p: usize = @intFromFloat(std.math.clamp(try rt.toInteger(try r.get(rt, rt.key(.index))), 0, @as(f64, @floatFromInt(w.len()))));
        args.clearRetainingCapacity();
        try args.append(rt.gpa, .{ .string = matched });
        if (n > rt.stack.len) return rt.stackOverflow();
        for (0..n) |j| {
            var x = try r.get(rt, .{ .index = @intCast(j + 1) });
            if (x != .undefined) x = .{ .string = try rt.toStr(x) };
            try rt.rootValue(x);
            try args.append(rt.gpa, x);
        }
        var groups = try r.get(rt, rt.key(.groups));
        var piece: *String = undefined;
        if (with != .string) {
            try args.append(rt.gpa, .num(p));
            try args.append(rt.gpa, .{ .string = s });
            if (groups != .undefined) try args.append(rt.gpa, groups);
            piece = try rt.toStr(try rt.call(with, .undefined, args.items));
        } else {
            if (groups != .undefined) groups = .{ .object = try rt.toObject(groups) };
            var sub: Builder = .init(rt);
            defer sub.deinit();
            try text.substitute(rt, &sub, try matched.view(rt), w, p, args.items, groups, try with.string.view(rt));
            piece = try sub.finish();
        }
        if (p >= next) {
            try b.view(w.slice(next, p));
            try b.string(piece);
            next = p + matched.len;
        }
    }
    if (next < w.len()) try b.view(w.slice(next, w.len()));
    return .{ .string = try b.finish() };
}

fn split(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const k = try convert.speciesConstructor(rt, o, (try rt.realm.global.get(rt, .{ .string = try rt.intern(.{ .latin1 = "RegExp" }) })).object);
    const flags = try flagsOf(rt, o);
    const uni = try hasFlag(rt, flags, 'u');
    const nf = if (try hasFlag(rt, flags, 'y')) flags else try string.concat(rt, flags, try rt.charString('y'));
    const re = (try rt.construct(k, &.{ .{ .object = o }, .{ .string = nf } }, k)).object;
    const out = try rt.newArray(&.{});
    const limit = if (c.arg(1) == .undefined) 0xffffffff else try rt.toUint32(c.arg(1));
    if (limit == 0) return .{ .object = out };
    const w = try s.view(rt);
    if (w.len() == 0) {
        if (try execAny(rt, re, s) == null) try array.append(rt, out, .{ .string = s });
        return .{ .object = out };
    }
    var p: usize = 0;
    var q: usize = 0;
    const m = rt.heap.mark();
    while (q < w.len()) {
        try rt.tick(1);
        rt.heap.release(m);
        try setLastIndex(rt, re, q);
        const r = (try execAny(rt, re, s)) orelse {
            q = @intCast(advance(w, q, uni));
            continue;
        };
        const e: usize = @intCast(@min(try lastIndex(rt, re), w.len()));
        if (e == p) {
            q = @intCast(advance(w, q, uni));
            continue;
        }
        try array.append(rt, out, .{ .string = try string.fromView(rt, w.slice(p, q)) });
        if (out.array_len == limit) return .{ .object = out };
        p = e;
        const n = (try rt.toLength(try r.get(rt, rt.key(.length)))) -| 1;
        var i: u64 = 1;
        while (i <= n) : (i += 1) {
            try rt.tick(1);
            try array.append(rt, out, try r.get(rt, try convert.indexKey(rt, i)));
            if (out.array_len == limit) return .{ .object = out };
        }
        q = p;
    }
    try array.append(rt, out, .{ .string = try string.fromView(rt, w.slice(p, w.len())) });
    return .{ .object = out };
}

pub const methods = blk: {
    const base = [_]Def{
        .{ .name = "compile", .f = compile, .len = 2 },
        .{ .name = "exec", .f = exec, .len = 1 },
        .{ .name = "test", .f = testFn, .len = 1 },
        .{ .name = "toString", .f = toString },
        .{ .name = "flags", .f = flagsGetter, .kind = .getter },
        .{ .name = "source", .f = sourceGetter, .kind = .getter },
        .{ .name = "@@match", .f = match, .len = 1 },
        .{ .name = "@@matchAll", .f = matchAll, .len = 1 },
        .{ .name = "@@replace", .f = replace, .len = 2 },
        .{ .name = "@@search", .f = search, .len = 1 },
        .{ .name = "@@split", .f = split, .len = 2 },
    };
    var t: [base.len + flag_names.len]Def = undefined;
    for (base, 0..) |d, i| t[i] = d;
    for (flag_names, 0..) |n, i| t[base.len + i] = .{ .name = n, .f = flagGetter, .kind = .getter, .magic = i };
    break :blk t;
};
