//! Inline caches: where an instruction last found its property.
//!
//! A hit compares shape ids and nothing else, so equal ids must mean equal answers:
//! - an id is never reused, and every in-place edit of a shape takes a new one, adding a
//!   property included: a cache may rest on a property being absent;
//! - objects whose own properties are not all in their shape start from a root shape of
//!   their own kind (`Class`), so they never share an id with an ordinary object.
//!
//! What a shape does not hold, and who looks at it:
//! - whether the object may gain properties: `set` and `define`, before they append;
//! - the prototype: `get` and `set` compare each one's shape id on the way, `set` to the end of
//!   the chain. `define` never asks it;
//! - an array's `length` and whether it is writable, elements, detached buffers: never cached.
//!   `decides` refuses such keys, `Object.appendDense`, `Object.createData` and `fast.element`
//!   look at the object itself;
//! - the realm: `global` compares the realm's own ids, and the caches kept by the runtime hold
//!   properties of one object, whichever realm asks;
//! - `html_dda`: no property depends on it. `fast.truth` leaves such objects to `convert`.
const std = @import("std");
const v = @import("value.zig");
const obj = @import("object.zig");
const Shape = @import("shape.zig").Shape;
const Runtime = @import("runtime.zig").Runtime;
const Lexical = @import("realm.zig").Lexical;
const Object = obj.Object;
const Value = v.Value;
const Key = v.Key;

pub const Class = enum {
    /// Every named own property is in the shape.
    plain,
    /// Also `length`, or keys that spell a number.
    indexed,
    /// Answers for itself.
    @"opaque",

    pub fn of(d: obj.Data) Class {
        return switch (d) {
            .host => |h| if (h.tag.exotic == null) .plain else .@"opaque",
            .array, .string, .typed_array => .indexed,
            .proxy, .namespace => .@"opaque",
            else => .plain,
        };
    }
};

pub const Cache = struct {
    pub const Kind = enum(u8) { none, own, own_read_only, proto, proto2, add, define, global, global_read_only, lexical };

    /// Shape ids of the receiver and up to two prototypes. Zero is no shape.
    ids: [3]u64 = @splat(0),
    kind: Kind = .none,
    slot: u32 = 0,
    /// `add`, `define`: the shape with the property. Kept alive by the code that holds this.
    next: ?*Shape = null,
    /// `lexical`: the binding, in place until the realm declares another.
    binding: ?*Lexical = null,

    /// The value of a data property, or null on a miss.
    pub inline fn get(c: *const Cache, o: *const Object) ?Value {
        if (o.shape.id != c.ids[0]) return null;
        switch (c.kind) {
            .own, .own_read_only => return o.slots.items[c.slot],
            .proto => {
                const p = o.proto orelse return null;
                if (p.shape.id != c.ids[1]) return null;
                return p.slots.items[c.slot];
            },
            .proto2 => {
                const p = o.proto orelse return null;
                if (p.shape.id != c.ids[1]) return null;
                const q = p.proto orelse return null;
                if (q.shape.id != c.ids[2]) return null;
                return q.slots.items[c.slot];
            },
            else => return null,
        }
    }

    /// Store to a property assignment would overwrite or append. False on a miss.
    pub inline fn set(c: *const Cache, o: *Object, x: Value) bool {
        if (o.shape.id != c.ids[0]) return false;
        switch (c.kind) {
            .own => o.slots.items[c.slot] = x,
            .add => {
                if (!o.flags.extensible) return false;
                var p = o.proto;
                for (c.ids[1..]) |id| {
                    const q = p orelse {
                        if (id != 0) return false;
                        break;
                    };
                    if (q.shape.id != id) return false;
                    p = q.proto;
                } else if (p != null) return false;
                return c.append(o, x);
            },
            else => return false,
        }
        return true;
    }

    /// Append a literal's next property. False on a miss.
    pub inline fn define(c: *const Cache, o: *Object, x: Value) bool {
        if (o.shape.id != c.ids[0] or c.kind != .define or !o.flags.extensible) return false;
        return c.append(o, x);
    }

    inline fn append(c: *const Cache, o: *Object, x: Value) bool {
        if (o.slots.items.len == o.slots.capacity) return false;
        // zig-lens-ignore: ASSUME-CAPACITY checked on the line above
        o.slots.appendAssumeCapacity(x);
        o.shape = c.next.?;
        return true;
    }

    pub fn trace(c: *const Cache, h: *@import("heap.zig").Heap) void {
        if (c.next) |s| h.visit(&s.cell);
    }

    // Filling: after the slow path succeeded ----------------------------------------------

    /// Whether `o`'s shape decides if it has own property `k`.
    fn decides(o: *const Object, k: Key, rt: *const Runtime) bool {
        switch (Class.of(o.data)) {
            .plain => return true,
            .@"opaque" => return false,
            .indexed => {
                if (k == .symbol) return true;
                const s = k.string;
                if (s == rt.atom(.length) or s.len == 0) return false;
                return switch (s.flat().at(0)) {
                    '0'...'9', '-', 'I', 'N' => false,
                    else => true,
                };
            },
        }
    }

    pub fn fillGet(c: *Cache, rt: *const Runtime, start: *const Object, k: Key) void {
        if (k == .index) return;
        var new: Cache = .{};
        var o = start;
        for (&new.ids, [_]Kind{ .own, .proto, .proto2 }) |*id, kind| {
            if (!decides(o, k, rt)) return;
            id.* = o.shape.id;
            if (o.shape.lookup(k)) |i| {
                const attr = o.shape.entry(i).attr;
                if (attr.accessor) return;
                // One cache may serve the read and the write of `o.x += 1`.
                new.kind = if (kind == .own and !attr.writable) .own_read_only else kind;
                new.slot = i;
                c.* = new;
                return;
            }
            o = o.proto orelse return;
        }
    }

    /// `o[k]` through a cache that many places share.
    pub fn load(c: *Cache, rt: *Runtime, o: *Object, k: Key) v.Error!Value {
        if (c.get(o)) |x| return x;
        const x = try o.get(rt, k);
        c.fillGet(rt, o, k);
        return x;
    }

    pub noinline fn refill(c: *Cache, rt: *const Runtime, o: *const Object, k: Key) ?Value {
        c.fillGet(rt, o, k);
        return c.get(o);
    }

    /// `before` is the receiver's shape from before the assignment.
    pub fn fillSet(c: *Cache, rt: *const Runtime, o: *const Object, before_id: u64, k: Key) void {
        if (k == .index or !decides(o, k, rt)) return;
        const i = o.shape.lookup(k) orelse return;
        const attr = o.shape.entry(i).attr;
        if (o.shape.id == before_id) {
            if (attr.accessor or !attr.writable) return;
            c.* = .{ .ids = .{ before_id, 0, 0 }, .kind = .own, .slot = i };
            return;
        }
        if (!appended(o, before_id, i)) return;
        var new: Cache = .{ .ids = .{ before_id, 0, 0 }, .kind = .add, .next = o.shape };
        var p = o.proto;
        for (new.ids[1..]) |*id| {
            const q = p orelse break;
            if (!decides(q, k, rt) or q.shape.lookup(k) != null) return;
            id.* = q.shape.id;
            p = q.proto;
        } else if (p != null) return;
        c.* = new;
    }

    pub fn fillDefine(c: *Cache, o: *const Object, before_id: u64, k: Key) void {
        if (k == .index or Class.of(o.data) != .plain) return;
        const i = o.shape.lookup(k) orelse return;
        if (appended(o, before_id, i)) c.* = .{ .ids = .{ before_id, 0, 0 }, .kind = .define, .next = o.shape };
    }

    /// Whether the last step was one shared transition that added entry `i` at the end.
    fn appended(o: *const Object, before_id: u64, i: u32) bool {
        const s = o.shape;
        const p = s.parent orelse return false;
        return !s.unique and p.id == before_id and i + 1 == s.count and o.slots.items.len == s.count and
            s.entry(i).attr == v.Attr.all;
    }

    pub fn fillGlobal(c: *Cache, rt: *const Runtime, k: Key) void {
        const r = rt.realm;
        if (r.lex.getPtr(k.string)) |b| {
            c.* = .{ .ids = .{ r.lex_id, 0, 0 }, .kind = .lexical, .binding = b };
            return;
        }
        const g = r.global;
        if (!decides(g, k, rt)) return;
        const i = g.shape.lookup(k) orelse return;
        const attr = g.shape.entry(i).attr;
        if (attr.accessor) return;
        c.* = .{ .ids = .{ g.shape.id, r.lex_id, 0 }, .kind = if (attr.writable) .global else .global_read_only, .slot = i };
    }

    /// The place a global's value is kept, or null on a miss.
    pub inline fn global(c: *const Cache, rt: *const Runtime, writing: bool) ?*Value {
        const r = rt.realm;
        switch (c.kind) {
            .global, .global_read_only => {
                if (writing and c.kind == .global_read_only) return null;
                if (r.global.shape.id != c.ids[0] or r.lex_id != c.ids[1]) return null;
                return &r.global.slots.items[c.slot];
            },
            .lexical => {
                if (r.lex_id != c.ids[0]) return null;
                const b = c.binding.?;
                if (b.value == .empty or (writing and b.constant)) return null;
                return &b.value;
            },
            else => return null,
        }
    }
};
