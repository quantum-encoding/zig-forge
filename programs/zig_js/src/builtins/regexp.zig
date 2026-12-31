//! RegExp objects: constructor, exec and the Symbol.* methods strings delegate to.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const chars = @import("../unicode.zig");
const convert = @import("../convert.zig");
const bytecode = @import("../bytecode.zig");
const regexp = @import("../regexp.zig");
const cache = @import("../cache.zig");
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

/// Whether the pattern is found in `s`. Runs nothing a script could have replaced.
pub fn matches(rt: *Runtime, source: *String, f: regexp.Flags, s: *String) Error!bool {
    for ([_]*String{ source, s }) |x| try rt.heap.root(&x.cell);
    const prog = try rt.compileRegExp(try source.view(rt), f, .{});
    defer prog.release(rt.gpa);
    const caps = try regexp.exec(rt, prog, try s.view(rt), 0, false) orelse return false;
    rt.gpa.free(caps);
    return true;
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

/// RegExpBuiltinExec up to the match: where its groups start and end. The caller frees it.
fn findNext(rt: *Runtime, o: *Object, s: *String) Error!?[]u32 {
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
    errdefer rt.gpa.free(caps);
    if (f.global or f.sticky) try setLastIndex(rt, o, caps[1]);
    return caps;
}

/// RegExpBuiltinExec.
fn builtinExec(rt: *Runtime, o: *Object, s: *String) Error!?*Object {
    const caps = (try findNext(rt, o, s)) orelse return null;
    defer rt.gpa.free(caps);
    const prog = o.data.regexp.program;
    const f = prog.flags;
    const w = try s.view(rt);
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
        // Of several groups with one name, the one that took part.
        const key = if (name) |n| try rt.toKeyString(n) else null;
        const tell = if (key) |k| a != unset or groups.object.shape.lookup(k) == null else false;
        if (tell) try groups.object.put(rt, key.?, x, .all);
        if (indices) |ix| {
            const pair: Value = if (a == unset) .undefined else .{ .object = try rt.newArray(&.{ .num(a), .num(b) }) };
            try array.append(rt, ix, pair);
            if (tell) try igroups.object.put(rt, key.?, pair, .all);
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

/// Whether `o.exec` is the engine's own, found without running anything a script could see.
fn untouched(rt: *Runtime, o: *Object) bool {
    if (o.data != .regexp) return false;
    var p: ?*Object = o;
    for (0..4) |_| {
        const q = p orelse return false;
        if (cache.Class.of(q.data) != .plain) return false;
        if (q.shape.lookup(rt.key(.exec))) |i| {
            const f = q.slots.items[i];
            return f == .object and f.object.data == .native and f.object.data.native.f == exec and f.object.data.native.realm == rt.realm;
        }
        p = q.proto;
    }
    return false;
}

/// A program for matching `s` over and over without result objects, when no script could tell:
/// `exec` is the engine's own, and the flags read from the object are those of its program.
/// The caller releases it.
fn direct(rt: *Runtime, o: *Object, global: bool, unicode: bool) ?*regexp.Program {
    if (!untouched(rt, o)) return null;
    const p = o.data.regexp.program;
    if (p.flags.global != global or p.flags.unicode != unicode or p.flags.sticky or p.hasNames()) return null;
    // Even a pattern without `g` converts its lastIndex.
    const last = o.shape.lookup(rt.key(.lastIndex)) orelse return null;
    if (o.slots.items[last] != .number) return null;
    p.retain();
    return p;
}

/// RegExpExec: a user-defined `exec` wins.
fn execAny(rt: *Runtime, o: *Object, s: *String) Error!?*Object {
    if (untouched(rt, o)) {
        try rt.tick(1);
        const m = rt.heap.mark();
        const r = try builtinExec(rt, o, s);
        rt.heap.release(m);
        if (r) |x| try rt.heap.root(&x.cell);
        return r;
    }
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
    if (untouched(rt, o)) {
        const caps = (try findNext(rt, o, s)) orelse return .{ .bool = false };
        rt.gpa.free(caps);
        return .{ .bool = true };
    }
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

const flag_names = [_][]const u8{ "hasIndices", "global", "ignoreCase", "multiline", "dotAll", "unicode", "unicodeSets", "sticky" };
const flag_chars = "dgimsuvy";

fn flagsGetter(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    var buf: [flag_names.len + 1]u8 = undefined;
    var n: usize = 0;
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
    return .{ .bool = try string.find(rt, w, .{ .latin1 = flag_chars[c.native().magic..][0..1] }, 0) != null };
}

fn advance(w: string.View, i: u64, unicode: bool) u64 {
    if (!unicode or i + 1 >= w.len()) return i + 1;
    return i + w.codePoint(@intCast(i)).len;
}

fn hasFlag(rt: *Runtime, flags: *String, ch: u8) Error!bool {
    return try string.find(rt, try flags.view(rt), .{ .latin1 = &.{ch} }, 0) != null;
}

fn isUnicode(rt: *Runtime, flags: *String) Error!bool {
    return try hasFlag(rt, flags, 'u') or try hasFlag(rt, flags, 'v');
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
    const uni = try isUnicode(rt, flags);
    try setLastIndex(rt, o, 0);
    const out = try rt.newArray(&.{});
    const m = rt.heap.mark();
    if (direct(rt, o, true, uni)) |prog| {
        defer prog.release(rt.gpa);
        const w = try s.view(rt);
        var hunt: regexp.Search = try .init(rt, prog, w);
        defer hunt.deinit();
        var at: u64 = 0;
        while (at <= w.len()) {
            const caps = (try hunt.next(@intCast(at), false)) orelse break;
            try rt.tick(1);
            at = if (caps[0] == caps[1]) advance(w, caps[1], uni) else caps[1];
            try array.append(rt, out, .{ .string = try string.fromView(rt, w.slice(caps[0], caps[1])) });
            rt.heap.release(m);
        }
        return if (out.array_len == 0) .null else .{ .object = out };
    }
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
    const k = try convert.speciesConstructor(rt, o, rt.realm.get(.regexp));
    const flags = try flagsOf(rt, o);
    const re = (try rt.construct(k, &.{ .{ .object = o }, .{ .string = flags } }, k)).object;
    try setLastIndex(rt, re, try lastIndex(rt, o));
    const T = std.meta.Child(@FieldType(obj.Data, "regexp_iter"));
    const d = try rt.gpa.create(T);
    errdefer rt.gpa.destroy(d);
    d.* = .{ .regexp = re, .string = s, .global = try hasFlag(rt, flags, 'g'), .unicode = try isUnicode(rt, flags), .done = false };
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
    if (!with.isCallable()) with = .str(try rt.toStr(with));
    try rt.rootValue(with);
    const flags = try flagsOf(rt, o);
    const global = try hasFlag(rt, flags, 'g');
    const uni = try isUnicode(rt, flags);
    if (global) try setLastIndex(rt, o, 0);
    const w = try s.view(rt);
    if (direct(rt, o, global, uni)) |prog| {
        defer prog.release(rt.gpa);
        return .{ .string = try replaceDirect(rt, prog, s, w, with) };
    }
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
            if (x != .undefined) x = .str(try rt.toStr(x));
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
            if (groups != .undefined) groups = .obj(try rt.toObject(groups));
            var sub: Builder = .init(rt);
            defer sub.deinit();
            try text.substitute(rt, &sub, try matched.view(rt), w, p, text.Captured{ .items = args.items }, groups, try with.string.view(rt));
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

const Groups = struct {
    input: string.View,
    caps: []const u32,

    pub fn count(g: Groups) usize {
        return g.caps.len / 2;
    }
    pub fn get(g: Groups, _: *Runtime, k: usize) Error!?string.View {
        return if (g.caps[k * 2] == unset) null else g.input.slice(g.caps[k * 2], g.caps[k * 2 + 1]);
    }
};

/// `replace` with a program from `direct`.
fn replaceDirect(rt: *Runtime, prog: *const regexp.Program, s: *String, w: string.View, with: Value) Error!*String {
    var b: Builder = .init(rt);
    defer b.deinit();
    var hunt: regexp.Search = try .init(rt, prog, w);
    defer hunt.deinit();
    // A replacement function runs only after every match is found.
    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(rt.gpa);
    var next: usize = 0;
    var at: u64 = 0;
    while (at <= w.len()) {
        const caps = (try hunt.next(@intCast(at), false)) orelse break;
        try rt.tick(1);
        if (with == .string) {
            if (caps[0] >= next) {
                try b.view(w.slice(next, caps[0]));
                try text.substitute(rt, &b, w.slice(caps[0], caps[1]), w, caps[0], Groups{ .input = w, .caps = caps }, .undefined, try with.string.view(rt));
                next = caps[1];
            }
        } else try found.appendSlice(rt.gpa, caps);
        if (!prog.flags.global) break;
        at = if (caps[0] == caps[1]) advance(w, caps[1], prog.flags.unicode) else caps[1];
    }
    const n = @as(usize, prog.ncaps);
    if (found.items.len != 0 and n + 2 > rt.stack.len) return rt.stackOverflow();
    const args = try rt.gpa.alloc(Value, if (found.items.len != 0) n + 2 else 0);
    defer rt.gpa.free(args);
    const m = rt.heap.mark();
    var i: usize = 0;
    while (i < found.items.len) : (i += n * 2) {
        defer rt.heap.release(m);
        const g: Groups = .{ .input = w, .caps = found.items[i..][0 .. n * 2] };
        for (args[0..n], 0..) |*x, k| x.* = if (try g.get(rt, k)) |t| .{ .string = try string.fromView(rt, t) } else .undefined;
        args[n] = .num(g.caps[0]);
        args[n + 1] = .{ .string = s };
        const piece = try rt.toStr(try rt.call(with, .undefined, args));
        if (g.caps[0] < next) continue;
        try b.view(w.slice(next, g.caps[0]));
        try b.string(piece);
        next = g.caps[1];
    }
    if (next < w.len()) try b.view(w.slice(next, w.len()));
    return b.finish();
}

fn split(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisObject(rt, c);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const k = try convert.speciesConstructor(rt, o, rt.realm.get(.regexp));
    const flags = try flagsOf(rt, o);
    const uni = try isUnicode(rt, flags);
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

/// `RegExp.escape`: text that a pattern matches as it is.
fn escape(rt: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0) != .string) return rt.throwType("{f} is not a string", .{rt.fmtValue(c.arg(0))});
    const w = try c.arg(0).string.view(rt);
    try rt.tick(w.len());
    var b: string.Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    while (i < w.len()) {
        const p = w.codePoint(i);
        const first = i == 0;
        i += p.len;
        const x: u8 = if (p.cp < 0x80) @intCast(p.cp) else 0;
        const control: ?u8 = switch (x) {
            '\t' => 't',
            '\n' => 'n',
            0x0b => 'v',
            0x0c => 'f',
            '\r' => 'r',
            else => null,
        };
        if (control) |e| {
            try b.latin1(&.{ '\\', e });
        } else if (x != 0 and std.mem.indexOfScalar(u8, "^$\\.*+?()[]{}|/", x) != null) {
            try b.latin1(&.{ '\\', x });
        } else if (first and std.ascii.isAlphanumeric(x) or x != 0 and std.mem.indexOfScalar(u8, ",-=<>#&!%:;@~'`\" ", x) != null or
            p.cp >= 0xd800 and p.cp <= 0xdfff or p.cp > 0x7f and chars.isSpace(p.cp))
        {
            // White space and lone surrogates, so four digits are enough.
            const digits: usize = if (p.cp <= 0xff) 2 else 4;
            try b.latin1(if (digits == 2) "\\x" else "\\u");
            for (0..digits) |k| {
                const d: u4 = @truncate(p.cp >> @intCast(4 * (digits - 1 - k)));
                try b.latin1("0123456789abcdef"[d..][0..1]);
            }
        } else try b.codePoint(p.cp);
    }
    return .{ .string = try b.finish() };
}

pub const statics = [_]Def{.{ .name = "escape", .f = escape, .len = 1 }};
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
