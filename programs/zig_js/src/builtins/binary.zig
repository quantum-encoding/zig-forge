//! ArrayBuffer, SharedArrayBuffer, %TypedArray% and its constructors, DataView and Atomics.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const convert = @import("../convert.zig");
const string = @import("../string.zig");
const vm = @import("../vm.zig");
const typed = @import("typed_array.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const Realm = @import("../realm.zig").Realm;
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Kind = typed.Kind;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;
const relative = array.relative;

// Buffers ---------------------------------------------------------------------------------

pub fn newBuffer(rt: *Runtime, proto: *Object, len: u64, shared: bool) Error!*Object {
    // Typed array indices must stay below 2^32 - 1, the property key limit.
    if (len >= 0xffffffff) return rt.throwRange("Array buffer allocation failed", .{});
    const n: usize = @intCast(len);
    rt.heap.reserve(n);
    const bytes = rt.gpa.alignedAlloc(u8, .@"8", n) catch
        return rt.throwRange("Array buffer allocation failed", .{});
    @memset(bytes, 0);
    const b = rt.gpa.create(obj.Buffer) catch |e| {
        rt.gpa.free(bytes);
        return e;
    };
    b.* = .{ .bytes = bytes, .len = n, .shared = shared };
    return Object.create(rt, proto, .{ .array_buffer = b }) catch |e| {
        rt.gpa.free(bytes);
        rt.gpa.destroy(b);
        return e;
    };
}

/// Take the bytes away, as handing a buffer over does. Every view of it is empty from then on.
pub fn detach(rt: *Runtime, buffer: *Object) void {
    const b = buffer.data.array_buffer;
    rt.gpa.free(b.bytes);
    b.bytes = &.{};
    b.len = 0;
    b.detached = true;
}

pub fn bufferConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const shared = c.native().magic == 1;
    const nt = c.new_target orelse return rt.throwType("Constructor ArrayBuffer requires 'new'", .{});
    const n = try rt.toIndex(c.arg(0));
    const max: ?u64 = blk: {
        if (c.arg(1) != .object) break :blk null;
        const x = try c.arg(1).object.get(rt, rt.key(.maxByteLength));
        break :blk if (x == .undefined) null else try rt.toIndex(x);
    };
    if (max) |m| if (n > m) return rt.throwRange("Invalid array buffer max length", .{});
    const proto = try function.prototypeFor(rt, nt, if (shared) .shared_array_buffer_prototype else .array_buffer_prototype);
    return .{ .object = try newResizable(rt, proto, n, max, shared) };
}

/// `max` null: of a fixed length.
fn newResizable(rt: *Runtime, proto: *Object, len: u64, max: ?u64, shared: bool) Error!*Object {
    if (max) |m| if (len > m or m >= 0xffffffff) return rt.throwRange("Invalid array buffer max length", .{});
    const o = try newBuffer(rt, proto, len, shared);
    o.data.array_buffer.max_len = if (max) |m| @intCast(m) else null;
    return o;
}

/// `resize`, and `grow` of a shared buffer, which never gets smaller.
fn resize(rt: *Runtime, c: *const Call) Error!Value {
    const shared = c.native().magic == 1;
    const b = try thisBuffer(rt, c.this, shared);
    const max = b.max_len orelse return rt.throwType("The buffer has a fixed length", .{});
    const x = try rt.toIndex(c.arg(0));
    if (b.detached) return detachedError(rt);
    if (x > max or shared and x < b.len) return rt.throwRange("Invalid array buffer length", .{});
    const n: usize = @intCast(x);
    if (n == b.len) return .undefined;
    try rt.tick(@min(n, b.len) / 64 + 1);
    rt.heap.reserve(n -| b.len);
    const bytes = rt.gpa.alignedAlloc(u8, .@"8", n) catch return rt.throwRange("Array buffer allocation failed", .{});
    const kept = @min(n, b.len);
    @memcpy(bytes[0..kept], b.bytes[0..kept]);
    @memset(bytes[kept..], 0);
    rt.gpa.free(b.bytes);
    b.bytes = bytes;
    b.len = n;
    return .undefined;
}

/// Magic: 0 `maxByteLength`, 1 `resizable` or `growable`, 2 added for a shared buffer.
fn resizeGetter(rt: *Runtime, c: *const Call) Error!Value {
    const magic = c.native().magic;
    const b = try thisBuffer(rt, c.this, magic & 2 != 0);
    if (magic & 1 != 0) return .{ .bool = b.max_len != null };
    return .num(if (b.detached) 0 else b.max_len orelse b.len);
}

fn isView(_: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = c.arg(0) == .object and (c.arg(0).object.data == .typed_array or c.arg(0).object.data == .data_view) };
}

pub const buffer_statics = [_]Def{.{ .name = "isView", .f = isView, .len = 1 }};

fn thisBuffer(rt: *Runtime, x: Value, shared: bool) Error!*obj.Buffer {
    if (x == .object and x.object.data == .array_buffer and x.object.data.array_buffer.shared == shared) return x.object.data.array_buffer;
    return rt.throwType("Receiver is not an {s}", .{if (shared) "SharedArrayBuffer" else "ArrayBuffer"});
}

fn byteLength(rt: *Runtime, c: *const Call) Error!Value {
    return .num((try thisBuffer(rt, c.this, c.native().magic == 1)).len);
}

fn detachedError(rt: *Runtime) Error {
    return rt.throwType("Cannot perform operation on a detached ArrayBuffer", .{});
}

fn bufferSlice(rt: *Runtime, c: *const Call) Error!Value {
    const shared = c.native().magic == 1;
    const b = try thisBuffer(rt, c.this, shared);
    if (b.detached) return detachedError(rt);
    // The conversions can change the buffer's size; the range is of what it was.
    const len = b.len;
    const a = try relative(rt, c.arg(0), len, 0);
    const end = try relative(rt, c.arg(1), len, len);
    const n = end -| a;
    const k = try convert.speciesConstructor(rt, c.this.object, rt.realm.get(if (shared) .shared_array_buffer else .array_buffer));
    const out = try rt.construct(k, &.{.num(n)}, k);
    const d = try thisBuffer(rt, out, shared);
    if (d.detached or b.detached) return detachedError(rt);
    if (d == b) return rt.throwType("ArrayBuffer subclass returned this from species constructor", .{});
    if (d.len < n) return rt.throwType("Species constructor returned a too small ArrayBuffer", .{});
    const from: usize = @intCast(@min(a, b.len));
    const count = @min(@as(usize, @intCast(n)), b.len - from);
    @memcpy(d.bytes[0..count], b.bytes[from..][0..count]);
    return out;
}

fn isDetached(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = (try thisBuffer(rt, c.this, false)).detached };
}

/// Magic 1: `transferToFixedLength`.
fn transfer(rt: *Runtime, c: *const Call) Error!Value {
    const b = try thisBuffer(rt, c.this, false);
    const n = if (c.arg(0) == .undefined) b.len else try rt.toIndex(c.arg(0));
    if (b.detached) return detachedError(rt);
    const out = try newResizable(rt, rt.realm.get(.array_buffer_prototype), n, if (c.native().magic == 1) null else b.max_len, false);
    const d = out.data.array_buffer;
    const count = @min(d.len, b.len);
    @memcpy(d.bytes[0..count], b.bytes[0..count]);
    detach(rt, c.this.object);
    return .{ .object = out };
}

pub const transfer_methods = [_]Def{
    .{ .name = "detached", .f = isDetached, .kind = .getter },
    .{ .name = "transfer", .f = transfer },
    .{ .name = "transferToFixedLength", .f = transfer, .magic = 1 },
};

pub fn bufferMethods(comptime shared: u32) [5]Def {
    return .{
        .{ .name = "byteLength", .f = byteLength, .kind = .getter, .magic = shared },
        .{ .name = "slice", .f = bufferSlice, .len = 2, .magic = shared },
        .{ .name = "maxByteLength", .f = resizeGetter, .kind = .getter, .magic = shared << 1 },
        .{ .name = if (shared == 1) "growable" else "resizable", .f = resizeGetter, .kind = .getter, .magic = shared << 1 | 1 },
        .{ .name = if (shared == 1) "grow" else "resize", .f = resize, .len = 1, .magic = shared },
    };
}

// Typed arrays ----------------------------------------------------------------------------

pub fn abstractConstructor(rt: *Runtime, _: *const Call) Error!Value {
    return rt.throwType("Abstract class TypedArray not directly constructable", .{});
}

fn makeView(rt: *Runtime, proto: *Object, buffer: *Object, offset: usize, len: ?usize, kind: Kind) Error!*Object {
    const t = try rt.gpa.create(obj.Typed);
    errdefer rt.gpa.destroy(t);
    t.* = .{ .buffer = buffer, .offset = offset, .len = len, .kind = kind };
    return Object.create(rt, proto, .{ .typed_array = t });
}

pub fn allocView(rt: *Runtime, proto: *Object, n: u64, kind: Kind) Error!*Object {
    if (n > 0xffffffff) return rt.throwRange("Invalid typed array length: {d}", .{n});
    const b = try newBuffer(rt, rt.realm.get(.array_buffer_prototype), n * kind.size(), false);
    return makeView(rt, proto, b, 0, @intCast(n), kind);
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const kind: Kind = @enumFromInt(c.native().magic);
    const nt = c.new_target orelse return rt.throwType("Constructor {s} requires 'new'", .{kind.name()});
    const x = c.arg(0);
    if (x != .object) {
        const n = try rt.toIndex(x);
        return .{ .object = try allocView(rt, try protoOf(rt, nt, kind), n, kind) };
    }
    const proto = try protoOf(rt, nt, kind);
    const o = x.object;
    switch (o.data) {
        .array_buffer => |b| {
            const off = try rt.toIndex(c.arg(1));
            if (off % kind.size() != 0) return rt.throwRange("start offset of {s} should be a multiple of {d}", .{ kind.name(), kind.size() });
            const want: ?u64 = if (c.arg(2) == .undefined) null else try rt.toIndex(c.arg(2));
            if (b.detached) return detachedError(rt);
            if (want == null and b.max_len != null) {
                if (off > b.len) return rt.throwRange("Start offset {d} is outside the bounds of the buffer", .{off});
                return .{ .object = try makeView(rt, proto, o, @intCast(off), null, kind) };
            }
            const n = want orelse blk: {
                if (b.len % kind.size() != 0) return rt.throwRange("byte length of {s} should be a multiple of {d}", .{ kind.name(), kind.size() });
                if (off > b.len) return rt.throwRange("Start offset {d} is outside the bounds of the buffer", .{off});
                break :blk (b.len - off) / kind.size();
            };
            if (n > 0xffffffff or off + n * kind.size() > b.len) return rt.throwRange("Invalid typed array length: {d}", .{n});
            return .{ .object = try makeView(rt, proto, o, @intCast(off), @intCast(n), kind) };
        },
        .typed_array => |t| {
            const n = typed.length(t) orelse return detachedError(rt);
            const out = try allocView(rt, proto, n, kind);
            if (t.kind.isBig() != kind.isBig()) return rt.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
            try copyElements(rt, t, 0, out.data.typed_array, 0, n);
            return .{ .object = out };
        },
        else => {},
    }
    const method = try rt.asMethod(try o.get(rt, rt.sym(.iterator)), rt.sym(.iterator));
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(rt.gpa);
    if (method) |g| {
        try iterateInto(rt, x, g, &list);
    } else {
        const n = try array.lengthOf(rt, o);
        const out = try allocView(rt, proto, n, kind);
        const m = rt.heap.mark();
        for (0..@intCast(n)) |i| {
            try rt.tick(1);
            try typed.setElement(rt, out.data.typed_array, @floatFromInt(i), try o.get(rt, .{ .index = @intCast(i) }));
            rt.heap.release(m);
        }
        return .{ .object = out };
    }
    const out = try allocView(rt, proto, list.items.len, kind);
    for (list.items, 0..) |y, i| try typed.setElement(rt, out.data.typed_array, @floatFromInt(i), y);
    return .{ .object = out };
}

/// The iterated values, all rooted in temps.
fn iterateInto(rt: *Runtime, x: Value, g: *Object, list: *std.ArrayList(Value)) Error!void {
    var it = try vm.Iterator.fromMethod(rt, x, g);
    while (try it.next(rt)) |y| {
        try rt.tick(1);
        try list.append(rt.gpa, y);
    }
}

fn protoOf(rt: *Runtime, nt: *Object, kind: Kind) Error!*Object {
    const p = try nt.get(rt, rt.key(.prototype));
    if (p == .object) return p.object;
    return (try nt.realmOf(rt)).typed[@intFromEnum(kind)][1].?;
}

fn bytesOf(t: *const obj.Typed) []u8 {
    return t.buffer.data.array_buffer.slice()[t.offset..];
}

/// Copy with conversion. Same-kind copies move bytes, overlap included.
fn copyElements(rt: *Runtime, src: *const obj.Typed, from: usize, dst: *const obj.Typed, to: usize, n: usize) Error!void {
    if (n == 0) return;
    try rt.tick(n / 8);
    const a = src.kind.size();
    const b = dst.kind.size();
    const s = bytesOf(src)[from * a ..][0 .. n * a];
    const d = bytesOf(dst)[to * b ..][0 .. n * b];
    if (src.kind == dst.kind) {
        if (@intFromPtr(d.ptr) <= @intFromPtr(s.ptr)) std.mem.copyForwards(u8, d, s) else std.mem.copyBackwards(u8, d, s);
        return;
    }
    // Views of one buffer may overlap with different element sizes: read everything first.
    const tmp = try rt.gpa.dupe(u8, s);
    defer rt.gpa.free(tmp);
    const m = rt.heap.mark();
    for (0..n) |i| {
        const x = try typed.load(rt, src.kind, tmp[i * a ..], .little);
        typed.store(dst.kind, d[i * b ..], try typed.toRaw(rt, dst.kind, x), .little);
        rt.heap.release(m);
    }
}

fn validate(rt: *Runtime, x: Value) Error!*Object {
    if (x != .object or x.object.data != .typed_array) return rt.throwType("this is not a typed array.", .{});
    if (typed.length(x.object.data.typed_array) == null) return detachedError(rt);
    return x.object;
}

fn lengthNow(o: *Object) usize {
    return typed.length(o.data.typed_array) orelse 0;
}

/// TypedArrayCreateFromCtor with a length argument.
fn createFrom(rt: *Runtime, k: *Object, args: []const Value, min: ?u64) Error!*Object {
    const r = try validate(rt, try rt.construct(k, args, k));
    if (min) |n| if (lengthNow(r) < n) return rt.throwType("Derived TypedArray constructor created an array which was too small", .{});
    return r;
}

fn speciesCreate(rt: *Runtime, o: *Object, args: []const Value, min: ?u64) Error!*Object {
    const kind = o.data.typed_array.kind;
    const k = try convert.speciesConstructor(rt, o, rt.realm.typed[@intFromEnum(kind)][0].?);
    const r = try createFrom(rt, k, args, min);
    if (r.data.typed_array.kind.isBig() != kind.isBig()) return rt.throwType("Content type mismatch between typed arrays", .{});
    return r;
}

fn at(rt: *Runtime, o: *Object, i: usize) Error!Value {
    return (try typed.getElement(rt, o.data.typed_array, @floatFromInt(i))) orelse .undefined;
}

fn put(rt: *Runtime, o: *Object, i: usize, x: Value) Error!void {
    try typed.setElement(rt, o.data.typed_array, @floatFromInt(i), x);
}

fn fromFn(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.this.isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(c.this)});
    const f = c.arg(1);
    if (f != .undefined and !f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(f)});
    const method = try rt.asMethod(try rt.getV(c.arg(0), rt.sym(.iterator)), rt.sym(.iterator));
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(rt.gpa);
    var src: *Object = undefined;
    var n: u64 = undefined;
    if (method) |g| {
        try iterateInto(rt, c.arg(0), g, &list);
        n = list.items.len;
    } else {
        src = try rt.toObject(c.arg(0));
        n = try array.lengthOf(rt, src);
    }
    const out = try createFrom(rt, c.this.object, &.{.num(n)}, n);
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        const k = try convert.indexKey(rt, i);
        var x = if (method != null) list.items[@intCast(i)] else try src.get(rt, k);
        if (f != .undefined) x = try rt.call(f, c.arg(2), &.{ x, .num(i) });
        try out.set(rt, k, x);
        rt.heap.release(m);
    }
    return .{ .object = out };
}

fn of(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.this.isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(c.this)});
    const out = try createFrom(rt, c.this.object, &.{.num(c.args.len)}, c.args.len);
    for (c.args, 0..) |x, i| try out.set(rt, .{ .index = @intCast(i) }, x);
    return .{ .object = out };
}

pub const statics = [_]Def{
    .{ .name = "from", .f = fromFn, .len = 1 },
    .{ .name = "of", .f = of },
    .{ .name = "@@species", .f = function.returnThis, .kind = .getter },
};

fn getter(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .typed_array) {
        if (c.native().magic == 4) return .undefined;
        return rt.throwType("this is not a typed array.", .{});
    }
    const t = c.this.object.data.typed_array;
    const n = typed.length(t);
    return switch (c.native().magic) {
        0 => .{ .object = t.buffer },
        1 => .num((n orelse 0) * t.kind.size()),
        2 => .num(if (n == null) 0 else t.offset),
        3 => .num(n orelse 0),
        else => .{ .string = try rt.intern(.{ .latin1 = t.kind.name() }) },
    };
}

fn atFn(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const n: f64 = @floatFromInt(lengthNow(o));
    const r = try rt.toInteger(c.arg(0));
    const i = if (r >= 0) r else n + r;
    if (i < 0 or i >= n) return .undefined;
    return at(rt, o, @intFromFloat(i));
}

fn copyWithin(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const to = try relative(rt, c.arg(0), n, 0);
    const src = try relative(rt, c.arg(1), n, 0);
    const end = try relative(rt, c.arg(2), n, n);
    var count = @min(end -| src, n - to);
    if (count == 0) return c.this;
    const now = typed.length(o.data.typed_array) orelse return detachedError(rt);
    count = @min(count, now -| src, now -| to);
    try copyElements(rt, o.data.typed_array, @intCast(src), o.data.typed_array, @intCast(to), @intCast(count));
    return c.this;
}

const Each = enum(u32) { for_each, map, filter, some, every };

fn callback(rt: *Runtime, x: Value) Error!Value {
    if (!x.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(x)});
    return x;
}

fn each(rt: *Runtime, c: *const Call) Error!Value {
    const how: Each = @enumFromInt(c.native().magic);
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const f = try callback(rt, c.arg(0));
    const out: ?*Object = if (how == .map) try speciesCreate(rt, o, &.{.num(n)}, n) else null;
    var kept: std.ArrayList(Value) = .empty;
    defer kept.deinit(rt.gpa);
    const m = rt.heap.mark();
    for (0..n) |i| {
        try rt.tick(1);
        const x = try at(rt, o, i);
        const r = try rt.call(f, c.arg(1), &.{ x, .num(i), c.this });
        switch (how) {
            .for_each => {},
            .map => try out.?.set(rt, .{ .index = @intCast(i) }, r),
            .filter => if (rt.toBoolean(r)) {
                try kept.append(rt.gpa, x);
                // BigInt elements are fresh cells and must outlive the loop.
                if (x == .bigint) continue;
            },
            .some => if (rt.toBoolean(r)) return .{ .bool = true },
            .every => if (!rt.toBoolean(r)) return .{ .bool = false },
        }
        if (how != .filter or !o.data.typed_array.kind.isBig()) rt.heap.release(m);
    }
    switch (how) {
        .for_each => return .undefined,
        .map => return .{ .object = out.? },
        .some => return .{ .bool = false },
        .every => return .{ .bool = true },
        .filter => {
            const a = try speciesCreate(rt, o, &.{.num(kept.items.len)}, kept.items.len);
            for (kept.items, 0..) |x, i| try a.set(rt, .{ .index = @intCast(i) }, x);
            return .{ .object = a };
        },
    }
}

fn fill(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const t = o.data.typed_array;
    const n = lengthNow(o);
    const raw = try typed.toRaw(rt, t.kind, c.arg(0));
    const a = try relative(rt, c.arg(1), n, 0);
    const end = try relative(rt, c.arg(2), n, n);
    const now = typed.length(t) orelse return detachedError(rt);
    const b = bytesOf(t);
    const size = t.kind.size();
    try rt.tick((end -| a) / 8);
    for (@intCast(a)..@intCast(@max(a, @min(end, now)))) |i| typed.store(t.kind, b[i * size ..], raw, .little);
    return c.this;
}

fn find(rt: *Runtime, c: *const Call) Error!Value {
    const how = c.native().magic;
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const f = try callback(rt, c.arg(0));
    const m = rt.heap.mark();
    for (0..n) |j| {
        try rt.tick(1);
        const i = if (how & 2 != 0) n - 1 - j else j;
        const x = try at(rt, o, i);
        if (rt.toBoolean(try rt.call(f, c.arg(1), &.{ x, .num(i), c.this }))) return if (how & 1 != 0) .num(i) else x;
        rt.heap.release(m);
    }
    return if (how & 1 != 0) .num(-1) else .undefined;
}

/// 0: includes, 1: indexOf, 2: lastIndexOf.
fn search(rt: *Runtime, c: *const Call) Error!Value {
    const how = c.native().magic;
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const missing: Value = if (how == 0) .{ .bool = false } else .num(-1);
    if (n == 0) return missing;
    const l: f64 = @floatFromInt(n);
    const m = rt.heap.mark();
    if (how == 2) {
        const r = if (c.args.len > 1) try rt.toInteger(c.args[1]) else l - 1;
        const start = if (r >= 0) @min(r, l - 1) else l + r;
        if (start < 0) return missing;
        var i: usize = @intFromFloat(start);
        while (true) : (i -= 1) {
            try rt.tick(1);
            if (i < lengthNow(o) and try rt.strictEquals(try at(rt, o, i), c.arg(0))) return .num(i);
            rt.heap.release(m);
            if (i == 0) return missing;
        }
    }
    var i = try relative(rt, c.arg(1), n, 0);
    while (i < n) : (i += 1) {
        try rt.tick(1);
        if (how == 0) {
            if (try rt.sameValueZero(try at(rt, o, @intCast(i)), c.arg(0))) return .{ .bool = true };
        } else if (i < lengthNow(o) and try rt.strictEquals(try at(rt, o, @intCast(i)), c.arg(0))) return .num(i);
        rt.heap.release(m);
    }
    return missing;
}

fn join(rt: *Runtime, c: *const Call) Error!Value {
    const locale = c.native().magic == 1;
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const sep = if (locale or c.arg(0) == .undefined) try rt.charString(',') else try rt.toStr(c.arg(0));
    try rt.heap.root(&sep.cell);
    var b: string.Builder = .init(rt);
    defer b.deinit();
    const m = rt.heap.mark();
    for (0..n) |i| {
        try rt.tick(1);
        if (i > 0) try b.string(sep);
        const x = try at(rt, o, i);
        if (x != .undefined) try b.string(try rt.toStr(if (locale) try rt.invoke(x, rt.key(.toLocaleString), &.{ c.arg(0), c.arg(1) }) else x));
        rt.heap.release(m);
    }
    return .{ .string = try b.finish() };
}

fn reduce(rt: *Runtime, c: *const Call) Error!Value {
    const right = c.native().magic == 1;
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const f = try callback(rt, c.arg(0));
    var acc: ?Value = if (c.args.len > 1) c.args[1] else null;
    const m = rt.heap.mark();
    for (0..n) |j| {
        try rt.tick(1);
        const i = if (right) n - 1 - j else j;
        const x = try at(rt, o, i);
        acc = if (acc) |a| try rt.call(f, .undefined, &.{ a, x, .num(i), c.this }) else x;
        rt.heap.release(m);
        try rt.rootValue(acc.?);
    }
    return acc orelse rt.throwType("Reduce of empty array with no initial value", .{});
}

fn reverse(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const t = o.data.typed_array;
    const n = lengthNow(o);
    const s = t.kind.size();
    const b = bytesOf(t);
    try rt.tick(n / 8);
    for (0..n / 2) |i| {
        var tmp: [8]u8 = undefined;
        const x = b[i * s ..][0..s];
        const y = b[(n - 1 - i) * s ..][0..s];
        @memcpy(tmp[0..s], x);
        @memcpy(x, y);
        @memcpy(y, tmp[0..s]);
    }
    return c.this;
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .typed_array) return rt.throwType("this is not a typed array.", .{});
    const o = c.this.object;
    const t = o.data.typed_array;
    const off = try rt.toInteger(c.arg(1));
    if (off < 0) return rt.throwRange("offset is out of bounds", .{});
    if (c.arg(0) == .object and c.arg(0).object.data == .typed_array) {
        const s = c.arg(0).object.data.typed_array;
        const n = typed.length(t) orelse return detachedError(rt);
        const k = typed.length(s) orelse return detachedError(rt);
        if (s.kind.isBig() != t.kind.isBig()) return rt.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
        if (off + @as(f64, @floatFromInt(k)) > @as(f64, @floatFromInt(n))) return rt.throwRange("offset is out of bounds", .{});
        try copyElements(rt, s, 0, t, @intFromFloat(off), k);
        return .undefined;
    }
    const n = typed.length(t) orelse return detachedError(rt);
    const src = try rt.toObject(c.arg(0));
    const k = try array.lengthOf(rt, src);
    if (off + @as(f64, @floatFromInt(k)) > @as(f64, @floatFromInt(n))) return rt.throwRange("offset is out of bounds", .{});
    const m = rt.heap.mark();
    for (0..@intCast(k)) |i| {
        try rt.tick(1);
        try typed.setElement(rt, t, off + @as(f64, @floatFromInt(i)), try src.get(rt, .{ .index = @intCast(i) }));
        rt.heap.release(m);
    }
    return .undefined;
}

fn slice(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const a = try relative(rt, c.arg(0), n, 0);
    const end = try relative(rt, c.arg(1), n, n);
    var count: usize = @intCast(end -| a);
    const out = try speciesCreate(rt, o, &.{.num(count)}, count);
    if (count == 0) return .{ .object = out };
    const now = typed.length(o.data.typed_array) orelse return detachedError(rt);
    count = @min(count, now -| @as(usize, @intCast(a)));
    if (count == 0) return .{ .object = out };
    const d = out.data.typed_array;
    if (d.kind == o.data.typed_array.kind) {
        // Byte by byte in ascending order, which overlapping views can observe.
        const s = d.kind.size();
        try rt.tick(count / 8);
        const bytes = bytesOf(o.data.typed_array)[@as(usize, @intCast(a)) * s ..][0 .. count * s];
        for (bytesOf(d)[0 .. count * s], bytes) |*x, y| x.* = y;
    } else try copyElements(rt, o.data.typed_array, @intCast(a), d, 0, count);
    return .{ .object = out };
}

fn sorted(rt: *Runtime, o: *Object, n: usize, cmp: Value) Error!std.ArrayList(Value) {
    var list: std.ArrayList(Value) = .empty;
    errdefer list.deinit(rt.gpa);
    try rt.tick(n);
    for (0..n) |i| try list.append(rt.gpa, try at(rt, o, i));
    if (cmp != .undefined) {
        try array.sortValues(rt, list.items, cmp);
    } else std.sort.pdq(Value, list.items, {}, struct {
        fn lt(_: void, a: Value, b: Value) bool {
            if (a == .bigint) return a.bigint.toConst().order(b.bigint.toConst()) == .lt;
            const x = a.number;
            const y = b.number;
            if (x != x) return false;
            if (y != y) return true;
            if (x == 0 and y == 0) return std.math.signbit(x) and !std.math.signbit(y);
            return x < y;
        }
    }.lt);
    return list;
}

fn sort(rt: *Runtime, c: *const Call) Error!Value {
    const f = c.arg(0);
    if (f != .undefined and !f.isCallable()) return rt.throwType("The comparison function must be either a function or undefined", .{});
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const copy = c.native().magic == 1;
    const out = if (copy) try sameType(rt, o, n) else o;
    var list = try sorted(rt, o, n, f);
    defer list.deinit(rt.gpa);
    for (list.items, 0..) |x, i| try put(rt, out, i, x);
    return .{ .object = out };
}

fn sameType(rt: *Runtime, o: *Object, n: usize) Error!*Object {
    const k = o.data.typed_array.kind;
    return allocView(rt, rt.realm.typed[@intFromEnum(k)][1].?, n, k);
}

fn subarray(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .typed_array) return rt.throwType("this is not a typed array.", .{});
    const o = c.this.object;
    const t = o.data.typed_array;
    const n = lengthNow(o);
    const a = try relative(rt, c.arg(0), n, 0);
    const end = try relative(rt, c.arg(1), n, n);
    const args = [_]Value{ .{ .object = t.buffer }, .num(t.offset + a * t.kind.size()), .num(end -| a) };
    // One that follows the length of its buffer has a part that does too.
    const follows = t.len == null and c.arg(1) == .undefined;
    return .{ .object = try speciesCreate(rt, o, args[0..if (follows) 2 else 3], null) };
}

fn toReversed(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const n = lengthNow(o);
    const out = try sameType(rt, o, n);
    for (0..n) |i| {
        try rt.tick(1);
        try put(rt, out, i, try at(rt, o, n - 1 - i));
    }
    return .{ .object = out };
}

fn with(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    const t = o.data.typed_array;
    const n = lengthNow(o);
    const r = try rt.toInteger(c.arg(0));
    const i = if (r >= 0) r else @as(f64, @floatFromInt(n)) + r;
    const x: Value = if (t.kind.isBig()) .{ .bigint = try typed.toBigInt(rt, c.arg(1)) } else .{ .number = try rt.toNumber(c.arg(1)) };
    if (!typed.validIndex(t, i + 0.0)) return rt.throwRange("Invalid typed array index", .{});
    const out = try sameType(rt, o, n);
    for (0..n) |k| {
        try rt.tick(1);
        try put(rt, out, k, if (@as(f64, @floatFromInt(k)) == i) x else try at(rt, o, k));
    }
    return .{ .object = out };
}

fn iterate(rt: *Runtime, c: *const Call) Error!Value {
    const o = try validate(rt, c.this);
    return .{ .object = try Object.create(rt, rt.realm.get(.array_iterator_prototype), .{ .array_iter = .{ .target = o, .kind = @enumFromInt(c.native().magic) } }) };
}

pub const methods = [_]Def{
    .{ .name = "buffer", .f = getter, .kind = .getter, .magic = 0 },
    .{ .name = "byteLength", .f = getter, .kind = .getter, .magic = 1 },
    .{ .name = "byteOffset", .f = getter, .kind = .getter, .magic = 2 },
    .{ .name = "length", .f = getter, .kind = .getter, .magic = 3 },
    .{ .name = "@@toStringTag", .f = getter, .kind = .getter, .magic = 4 },
    .{ .name = "at", .f = atFn, .len = 1 },
    .{ .name = "copyWithin", .f = copyWithin, .len = 2 },
    .{ .name = "entries", .f = iterate, .magic = @intFromEnum(obj.IterKind.entries) },
    .{ .name = "every", .f = each, .len = 1, .magic = @intFromEnum(Each.every) },
    .{ .name = "fill", .f = fill, .len = 1 },
    .{ .name = "filter", .f = each, .len = 1, .magic = @intFromEnum(Each.filter) },
    .{ .name = "find", .f = find, .len = 1, .magic = 0 },
    .{ .name = "findIndex", .f = find, .len = 1, .magic = 1 },
    .{ .name = "findLast", .f = find, .len = 1, .magic = 2 },
    .{ .name = "findLastIndex", .f = find, .len = 1, .magic = 3 },
    .{ .name = "forEach", .f = each, .len = 1, .magic = @intFromEnum(Each.for_each) },
    .{ .name = "includes", .f = search, .len = 1, .magic = 0 },
    .{ .name = "indexOf", .f = search, .len = 1, .magic = 1 },
    .{ .name = "join", .f = join, .len = 1 },
    .{ .name = "keys", .f = iterate, .magic = @intFromEnum(obj.IterKind.keys) },
    .{ .name = "lastIndexOf", .f = search, .len = 1, .magic = 2 },
    .{ .name = "map", .f = each, .len = 1, .magic = @intFromEnum(Each.map) },
    .{ .name = "reduce", .f = reduce, .len = 1, .magic = 0 },
    .{ .name = "reduceRight", .f = reduce, .len = 1, .magic = 1 },
    .{ .name = "reverse", .f = reverse },
    .{ .name = "set", .f = set, .len = 1 },
    .{ .name = "slice", .f = slice, .len = 2 },
    .{ .name = "some", .f = each, .len = 1, .magic = @intFromEnum(Each.some) },
    .{ .name = "sort", .f = sort, .len = 1, .magic = 0 },
    .{ .name = "subarray", .f = subarray, .len = 2 },
    .{ .name = "toLocaleString", .f = join, .magic = 1 },
    .{ .name = "toReversed", .f = toReversed },
    .{ .name = "toSorted", .f = sort, .len = 1, .magic = 1 },
    .{ .name = "values", .f = iterate, .magic = @intFromEnum(obj.IterKind.values) },
    .{ .name = "with", .f = with, .len = 2 },
};

// DataView --------------------------------------------------------------------------------

pub fn viewConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Constructor DataView requires 'new'", .{});
    if (c.arg(0) != .object or c.arg(0).object.data != .array_buffer) return rt.throwType("First argument to DataView constructor must be an ArrayBuffer", .{});
    const b = c.arg(0).object.data.array_buffer;
    const off = try rt.toIndex(c.arg(1));
    if (b.detached) return detachedError(rt);
    if (off > b.len) return rt.throwRange("Start offset {d} is outside the bounds of the buffer", .{off});
    const n: ?u64 = if (c.arg(2) != .undefined) try rt.toIndex(c.arg(2)) else if (b.max_len != null) null else b.len - off;
    if (off + (n orelse 0) > b.len) return rt.throwRange("Invalid DataView length {d}", .{n orelse 0});
    const proto = try function.prototypeFor(rt, nt, .data_view_prototype);
    if (b.detached) return detachedError(rt);
    // Looking up the prototype may have run a script that made the buffer smaller.
    if (off + (n orelse 0) > b.len) return rt.throwRange("Invalid DataView length {d}", .{n orelse 0});
    const d = try rt.gpa.create(obj.DataView);
    errdefer rt.gpa.destroy(d);
    d.* = .{ .buffer = c.arg(0).object, .offset = @intCast(off), .len = if (n) |x| @intCast(x) else null };
    return .{ .object = try Object.create(rt, proto, .{ .data_view = d }) };
}

fn thisView(rt: *Runtime, c: *const Call) Error!*obj.DataView {
    if (c.this == .object and c.this.object.data == .data_view) return c.this.object.data.data_view;
    return rt.throwType("Receiver is not a DataView", .{});
}

fn outside(rt: *Runtime) Error {
    return rt.throwType("The DataView is outside of its buffer", .{});
}

fn viewGetter(rt: *Runtime, c: *const Call) Error!Value {
    const d = try thisView(rt, c);
    if (c.native().magic == 0) return .{ .object = d.buffer };
    const n = typed.viewLength(d) orelse return outside(rt);
    return .num(if (c.native().magic == 1) n else d.offset);
}

/// Magic: kind << 1 | is_set.
fn viewAccess(rt: *Runtime, c: *const Call) Error!Value {
    const kind: Kind = @enumFromInt(c.native().magic >> 1);
    const is_set = c.native().magic & 1 != 0;
    const d = try thisView(rt, c);
    const i = try rt.toIndex(c.arg(0));
    const raw = if (is_set) try typed.toRaw(rt, kind, c.arg(1)) else 0;
    const endian: std.builtin.Endian = if (rt.toBoolean(c.arg(if (is_set) 2 else 1))) .little else .big;
    const b = d.buffer.data.array_buffer;
    if (i + kind.size() > typed.viewLength(d) orelse return outside(rt)) return rt.throwRange("Offset is outside the bounds of the DataView", .{});
    const bytes = b.slice()[d.offset + @as(usize, @intCast(i)) ..];
    if (!is_set) return typed.load(rt, kind, bytes, endian);
    typed.store(kind, bytes, raw, endian);
    return .undefined;
}

pub const view_methods = blk: {
    const kinds = .{ .{ "Int8", Kind.i8 }, .{ "Uint8", Kind.u8 }, .{ "Int16", Kind.i16 }, .{ "Uint16", Kind.u16 }, .{ "Int32", Kind.i32 }, .{ "Uint32", Kind.u32 }, .{ "Float16", Kind.f16 }, .{ "Float32", Kind.f32 }, .{ "Float64", Kind.f64 }, .{ "BigInt64", Kind.i64 }, .{ "BigUint64", Kind.u64 } };
    var t: [kinds.len * 2 + 3]Def = undefined;
    for (kinds, 0..) |k, i| {
        const m = @as(u32, @intFromEnum(k[1])) << 1;
        t[i * 2] = .{ .name = "get" ++ k[0], .f = viewAccess, .len = 1, .magic = m };
        t[i * 2 + 1] = .{ .name = "set" ++ k[0], .f = viewAccess, .len = 2, .magic = m | 1 };
    }
    for ([_][]const u8{ "buffer", "byteLength", "byteOffset" }, 0..) |n, i|
        t[kinds.len * 2 + i] = .{ .name = n, .f = viewGetter, .kind = .getter, .magic = i };
    break :blk t;
};

// Atomics ---------------------------------------------------------------------------------
// One agent runs at a time, so plain accesses are already atomic.

const Rmw = enum(u32) { add, @"and", exchange, @"or", sub, xor, load, store, compare_exchange };

/// ValidateIntegerTypedArray, then the index.
fn atomicTarget(rt: *Runtime, c: *const Call, waitable: bool, must_share: bool) Error!struct { t: *obj.Typed, i: usize } {
    const x = c.arg(0);
    if (x != .object or x.object.data != .typed_array) return rt.throwType("[object Object] is not an integer typed array.", .{});
    const t = x.object.data.typed_array;
    const ok = if (waitable) t.kind == .i32 or t.kind == .i64 else switch (t.kind) {
        .f16, .f32, .f64, .u8c => false,
        else => true,
    };
    if (!ok) return rt.throwType("[object Array] is not an integer typed array.", .{});
    const n = typed.length(t) orelse return detachedError(rt);
    if (must_share and !t.buffer.data.array_buffer.shared) return rt.throwType("Atomics.wait requires a shared typed array", .{});
    const i = try rt.toIndex(c.arg(1));
    if (i >= n) return rt.throwRange("Invalid atomic access index", .{});
    return .{ .t = t, .i = @intCast(i) };
}

fn atomic(rt: *Runtime, c: *const Call) Error!Value {
    const op: Rmw = @enumFromInt(c.native().magic);
    const a = try atomicTarget(rt, c, false, false);
    const k = a.t.kind;
    // The operand is converted to an integer first; that value is what `store` returns.
    var given: Value = .undefined;
    var raw: u64 = 0;
    var next: u64 = 0;
    if (op != .load) {
        given = if (k.isBig()) .{ .bigint = try typed.toBigInt(rt, c.arg(2)) } else .{ .number = try rt.toInteger(c.arg(2)) };
        raw = try typed.toRaw(rt, k, given);
        if (op == .compare_exchange) {
            const r: Value = if (k.isBig()) .{ .bigint = try typed.toBigInt(rt, c.arg(3)) } else .{ .number = try rt.toInteger(c.arg(3)) };
            next = try typed.toRaw(rt, k, r);
        }
    }
    const n = typed.length(a.t) orelse return detachedError(rt);
    if (a.i >= n) return rt.throwRange("Invalid atomic access index", .{});
    const bytes = bytesOf(a.t)[a.i * k.size() ..];
    const old: u64 = switch (k.size()) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], .little),
        4 => std.mem.readInt(u32, bytes[0..4], .little),
        else => std.mem.readInt(u64, bytes[0..8], .little),
    };
    const mask: u64 = if (k.size() == 8) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(k.size() * 8)) - 1;
    const new = switch (op) {
        .add => old +% raw,
        .@"and" => old & raw,
        .exchange, .store => raw,
        .@"or" => old | raw,
        .sub => old -% raw,
        .xor => old ^ raw,
        .load => old,
        .compare_exchange => if (old == raw & mask) next else old,
    };
    if (op != .load) typed.store(k, bytes, new, .little);
    return if (op == .store) given else typed.fromRaw(rt, k, old);
}

fn isLockFree(rt: *Runtime, c: *const Call) Error!Value {
    const n = try rt.toInteger(c.arg(0));
    return .{ .bool = n == 1 or n == 2 or n == 4 or n == 8 };
}

/// This agent can never block: there is no other agent to wake it.
fn wait(rt: *Runtime, c: *const Call) Error!Value {
    const a = try atomicTarget(rt, c, true, true);
    if (a.t.kind.isBig()) _ = try typed.toBigInt(rt, c.arg(2)) else _ = try rt.toInt32(c.arg(2));
    _ = try rt.toNumber(c.arg(3));
    return rt.throwType("Atomics.wait cannot be called in this context", .{});
}

fn notify(rt: *Runtime, c: *const Call) Error!Value {
    _ = try atomicTarget(rt, c, true, false);
    if (c.arg(2) != .undefined) _ = try rt.toInteger(c.arg(2));
    return .zero;
}

pub const atomics = [_]Def{
    .{ .name = "add", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.add) },
    .{ .name = "and", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.@"and") },
    .{ .name = "compareExchange", .f = atomic, .len = 4, .magic = @intFromEnum(Rmw.compare_exchange) },
    .{ .name = "exchange", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.exchange) },
    .{ .name = "isLockFree", .f = isLockFree, .len = 1 },
    .{ .name = "load", .f = atomic, .len = 2, .magic = @intFromEnum(Rmw.load) },
    .{ .name = "notify", .f = notify, .len = 3 },
    .{ .name = "or", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.@"or") },
    .{ .name = "store", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.store) },
    .{ .name = "sub", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.sub) },
    .{ .name = "wait", .f = wait, .len = 4 },
    .{ .name = "xor", .f = atomic, .len = 3, .magic = @intFromEnum(Rmw.xor) },
};
