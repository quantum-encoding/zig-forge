//! Objects and their internal methods (ECMA-262 section 10): ordinary objects, arrays, string
//! wrappers, arguments, with dispatch to proxies, typed arrays and module namespaces.
const std = @import("std");
const churn = @import("churn.zig");
const heap = @import("heap.zig");
const v = @import("value.zig");
const Runtime = @import("runtime.zig").Runtime;
const Realm = @import("realm.zig").Realm;
const Shape = @import("shape.zig").Shape;
const cache = @import("cache.zig");
const string = @import("string.zig");
const String = string.String;
const Env = @import("env.zig").Env;
const BigInt = @import("bigint.zig").BigInt;
const bytecode = @import("bytecode.zig");
const number = @import("number.zig");
const regexp = @import("regexp.zig");
const proxy = @import("builtins/proxy.zig");
const typed = @import("builtins/typed_array.zig");
const module = @import("module.zig");
const Coroutine = @import("coroutine.zig").Coroutine;
const Value = v.Value;
const Key = v.Key;
const Attr = v.Attr;
const Desc = v.Desc;
const Prop = v.Prop;
const Error = v.Error;

pub const Call = struct {
    this: Value,
    args: []const Value,
    /// Set for `new`: the constructor whose `prototype` the result uses.
    new_target: ?*Object = null,
    func: *Object,

    pub fn arg(c: *const Call, i: usize) Value {
        return if (i < c.args.len) c.args[i] else .undefined;
    }

    pub fn native(c: *const Call) *Native {
        return &c.func.data.native;
    }
};

pub const NativeFn = *const fn (rt: *Runtime, c: *const Call) Error!Value;

pub const Closure = struct {
    code: *bytecode.Code,
    env: ?*Env,
    /// [[HomeObject]], for `super`.
    home: ?*Object = null,
    /// Classes: the method that defines instance fields and private methods.
    fields: ?*Object = null,
};

pub const Native = struct {
    f: NativeFn,
    realm: *Realm,
    magic: u32 = 0,
    slots: []Value = &.{},
};

pub const Bound = struct { target: *Object, this: Value, args: []Value };

/// Map and Set storage: insertion order with tombstones. Iterators remember the sequence
/// number they want next, so compaction and `clear` never disturb them.
pub const MapData = struct {
    pub const Entry = struct { key: Value, value: Value, seq: u64, live: bool = true };
    entries: std.ArrayList(Entry) = .empty,
    index: std.HashMapUnmanaged(Value, u32, KeyCtx, 75) = .empty,
    gone: u32 = 0,
    next_seq: u64 = 0,
    /// Every entry before this one is a tombstone.
    first: usize = 0,
    /// Of an embedder's object, which only the embedder changes: the built-in methods read it.
    guarded: bool = false,

    pub const KeyCtx = struct {
        seed: u32,
        pub fn hash(c: KeyCtx, k: Value) u64 {
            const h: u64 = switch (k) {
                .undefined => 1,
                .null => 2,
                .bool => |b| if (b) 3 else 4,
                .number => |n| @bitCast(n),
                .string => |s| s.hashed(c.seed),
                .bigint => |b| b.hash(),
                .symbol => |s| @intFromPtr(s),
                .object => |o| @intFromPtr(o),
                else => 0,
            };
            return std.hash.int(h ^ c.seed);
        }
        pub fn eql(_: KeyCtx, a: Value, b: Value) bool {
            return switch (a) {
                .number => |x| b == .number and @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.number)),
                .string => |x| b == .string and x.flat().eql(b.string.flat()),
                .bigint => |x| b == .bigint and x.eql(b.bigint),
                .bool => |x| b == .bool and x == b.bool,
                .symbol => |x| b == .symbol and x == b.symbol,
                .object => |x| b == .object and x == b.object,
                else => std.meta.activeTag(a) == std.meta.activeTag(b),
            };
        }
    };

    /// Canonical key: -0 becomes +0, every NaN the same NaN, ropes are flattened.
    fn canon(rt: *Runtime, k: Value) Error!Value {
        switch (k) {
            .number => |n| return if (n == 0) .zero else if (n != n) .nan else k,
            .string => |s| {
                _ = try s.view(rt);
                try rt.tick(if (s.hash == 0) s.len / 4 else s.len / 16);
            },
            .bigint => |b| try rt.tick(b.limbs.len),
            else => {},
        }
        return k;
    }

    pub fn find(m: *MapData, rt: *Runtime, k: Value) Error!?*Entry {
        const i = m.index.getContext(try canon(rt, k), .{ .seed = rt.atoms.seed }) orelse return null;
        return &m.entries.items[i];
    }

    const Text = struct {
        seed: u32,
        pub fn hash(c: Text, s: []const u8) u64 {
            return std.hash.int(@as(u64, string.View.hashUtf8(s, c.seed)) ^ c.seed);
        }
        pub fn eql(_: Text, s: []const u8, k: Value) bool {
            return k == .string and k.string.flat().eqlUtf8(s);
        }
    };

    /// Whether the string `s`, valid UTF-8, is a key. Runs no script and makes nothing.
    pub fn hasText(m: *const MapData, rt: *const Runtime, s: []const u8) bool {
        return m.index.containsAdapted(s, Text{ .seed = rt.atoms.seed });
    }

    pub fn put(m: *MapData, rt: *Runtime, key: Value, value: Value) Error!void {
        const k = try canon(rt, key);
        const ctx: KeyCtx = .{ .seed = rt.atoms.seed };
        if (m.index.getContext(k, ctx)) |i| {
            m.entries.items[i].value = value;
            return;
        }
        if (m.entries.items.len > 32 and m.index.size < m.entries.items.len / 2) m.compact(rt);
        if (m.entries.items.len >= std.math.maxInt(u32) / 2) return rt.throwRange("Map maximum size exceeded", .{});
        try m.entries.ensureUnusedCapacity(rt.gpa, 1);
        try m.index.putContext(rt.gpa, k, @intCast(m.entries.items.len), ctx);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        m.entries.appendAssumeCapacity(.{ .key = k, .value = value, .seq = m.next_seq });
        m.next_seq += 1;
    }

    pub fn delete(m: *MapData, rt: *Runtime, key: Value) Error!bool {
        const kv = m.index.fetchRemoveContext(try canon(rt, key), .{ .seed = rt.atoms.seed }) orelse return false;
        churn.removed(&m.index, &m.gone, 1, KeyCtx{ .seed = rt.atoms.seed });
        const e = &m.entries.items[kv.value];
        e.live = false;
        e.key = .undefined;
        e.value = .undefined;
        while (m.first < m.entries.items.len and !m.entries.items[m.first].live) m.first += 1;
        if (m.entries.items.len > 32 and m.index.size < m.entries.items.len / 2) m.compact(rt);
        return true;
    }

    pub fn clear(m: *MapData, rt: *Runtime) void {
        m.entries.clearAndFree(rt.gpa);
        m.index.clearAndFree(rt.gpa);
        m.first = 0;
    }

    fn compact(m: *MapData, rt: *Runtime) void {
        rt.charge(m.entries.items.len);
        m.first = 0;
        var w: usize = 0;
        for (m.entries.items) |e| if (e.live) {
            m.entries.items[w] = e;
            w += 1;
        };
        m.entries.shrinkRetainingCapacity(w);
        m.index.clearRetainingCapacity();
        const ctx: KeyCtx = .{ .seed = rt.atoms.seed };
        for (m.entries.items, 0..) |e, i| m.index.putAssumeCapacityContext(e.key, @intCast(i), ctx);
    }

    /// The first live entry with sequence number >= `seq`.
    pub fn at(m: *MapData, rt: *Runtime, seq: u64) ?*Entry {
        var lo: usize = m.first;
        var hi: usize = m.entries.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (m.entries.items[mid].seq < seq) lo = mid + 1 else hi = mid;
        }
        const from = lo;
        while (lo < m.entries.items.len) : (lo += 1) {
            if (m.entries.items[lo].live) break;
        }
        rt.charge(lo - from);
        if (lo < m.entries.items.len) return &m.entries.items[lo];
        return null;
    }

    pub fn deinit(m: *MapData, gpa: std.mem.Allocator) void {
        m.entries.deinit(gpa);
        m.index.deinit(gpa);
    }
};

pub const WeakData = struct {
    map: Map = .empty,
    gone: u32 = 0,

    const Map = std.AutoHashMapUnmanaged(*heap.Cell, Value);

    pub fn remove(d: *WeakData, k: *heap.Cell) bool {
        if (!d.map.remove(k)) return false;
        churn.removed(&d.map, &d.gone, 1, std.hash_map.AutoContext(*heap.Cell){});
        return true;
    }

    /// Drop the entries whose keys died.
    pub fn prune(d: *WeakData) void {
        var n: u32 = 0;
        var it = d.map.iterator();
        while (it.next()) |e| if (!e.key_ptr.*.marked) {
            d.map.removeByPtr(e.key_ptr);
            n += 1;
        };
        if (n != 0) churn.removed(&d.map, &d.gone, n, std.hash_map.AutoContext(*heap.Cell){});
    }
};

pub const FinReg = struct {
    pub const Item = struct { target: ?*heap.Cell, held: Value, token: ?*heap.Cell };
    items: std.ArrayList(Item) = .empty,
    cleanup: *Object,
    realm: *Realm,
    queued: bool = false,
};

pub const Reaction = struct {
    pub const Kind = enum { then, coroutine, native };
    kind: Kind,
    /// `then`: the derived promise's capability.
    promise: Value = .undefined,
    resolve: Value = .undefined,
    reject: Value = .undefined,
    on_fulfilled: Value = .undefined,
    on_rejected: Value = .undefined,
    /// `coroutine`: the async function to resume.
    coroutine: ?*Object = null,
};

pub const Promise = struct {
    state: enum { pending, fulfilled, rejected } = .pending,
    result: Value = .undefined,
    reactions: std.ArrayList(Reaction) = .empty,
    handled: bool = false,
};

pub const Buffer = struct {
    bytes: []align(8) u8,
    detached: bool = false,
    shared: bool = false,
    /// The most a resizable buffer may grow to. `bytes` moves when it does.
    max_len: ?usize = null,
    len: usize,

    pub fn slice(b: *const Buffer) []align(8) u8 {
        return b.bytes[0..b.len];
    }
};

pub const Typed = struct {
    buffer: *Object,
    offset: usize,
    /// Elements; null when tracking the length of a resizable buffer.
    len: ?usize,
    kind: typed.Kind,
};

pub const DataView = struct { buffer: *Object, offset: usize, len: ?usize };

pub const MappedArgs = struct {
    env: *Env,
    /// Argument index -> environment slot, or none once unmapped.
    slots: []?u16,
};

pub const RegExp = struct {
    source: *String,
    flags: *String,
    program: *regexp.Program,
};

pub const IterKind = enum { keys, values, entries };

pub const ForIn = struct {
    /// Object whose keys are being visited; null once the chain is exhausted.
    object: ?*Object,
    keys: std.ArrayList(Key) = .empty,
    pos: usize = 0,
    seen: std.HashMapUnmanaged(Key, void, Key.Context, 75) = .empty,
};

pub const Host = struct {
    ptr: ?*anyopaque,
    /// Identifies the embedder's type; compared by address.
    tag: *const HostClass,
};
pub const HostClass = struct {
    name: []const u8,
    /// The object dies. Runs inside a collection, or while the engine is destroyed.
    finalize: ?*const fn (ptr: ?*anyopaque) void = null,
    /// `visit` everything `ptr` keeps alive. Runs inside a collection: it may not allocate.
    trace: ?*const fn (ptr: ?*anyopaque, h: *heap.Heap) void = null,
    exotic: ?*const Exotic = null,
};

/// Properties an object answers for itself, such as the elements of a live list. They come
/// before stored ones of the same name; what a hook declines is an ordinary property.
/// Results must be rooted, as everything the engine hands out is.
pub const Exotic = struct {
    get_own: *const fn (rt: *Runtime, o: *Object, key: Key) Error!?Prop,
    /// Assign or define a value. False refuses it, null declines. Without a hook, properties that
    /// `get_own` reports cannot be written or redefined.
    set: ?*const fn (rt: *Runtime, o: *Object, key: Key, value: Value) Error!?bool = null,
    /// False refuses, null declines. Without a hook what `get_own` reports cannot be deleted.
    delete: ?*const fn (rt: *Runtime, o: *Object, key: Key) Error!?bool = null,
    /// Names that `get_own` reports do not stop an assignment, as Web IDL has it for the names of a
    /// collection: an object that inherits from it gets a property of its own.
    names_give_way: bool = false,
    /// Append the keys, rooted. They are listed before stored ones.
    keys: *const fn (rt: *Runtime, o: *Object, out: *std.ArrayList(Key)) Error!void,
};

pub const Data = union(enum) {
    ordinary,
    array,
    /// Error instances remember where they were made, for the host's diagnostics.
    err: struct { source: ?*String = null, pos: u32 = 0 },
    arguments,
    mapped_arguments: *MappedArgs,
    closure: Closure,
    native: Native,
    bound: *Bound,
    boolean: bool,
    number: f64,
    string: *String,
    symbol: *v.Symbol,
    bigint: *BigInt,
    date: f64,
    regexp: *RegExp,
    map: *MapData,
    set: *MapData,
    weak_map: *WeakData,
    weak_set: *WeakData,
    weak_ref: ?*heap.Cell,
    fin_reg: *FinReg,
    promise: *Promise,
    coroutine: *Coroutine,
    array_buffer: *Buffer,
    typed_array: *Typed,
    data_view: *DataView,
    proxy: struct { target: ?*Object, handler: ?*Object },
    namespace: *module.Module,
    array_iter: struct { target: ?*Object, index: u64 = 0, kind: IterKind },
    map_iter: struct { target: ?*Object, seq: u64 = 0, kind: IterKind, is_map: bool },
    string_iter: struct { string: *String, pos: u32 = 0 },
    regexp_iter: *struct { regexp: *Object, string: *String, global: bool, unicode: bool, done: bool },
    /// A sync iterator adapted for `for await`.
    sync_iter: struct { iter: *Object, next: Value },
    /// Iterator helper objects and `Iterator.from` wrappers.
    helper: *Helper,
    for_in: *ForIn,
    intl: *@import("intl/common.zig").Box,
    /// What `Intl.Segmenter.segment` returns, and the iterators over it.
    segments: struct { string: *String, by: @import("intl/words.zig").Segmenter.By, iterator: bool = false, at: u32 = 0 },
    host: Host,
};

pub const Helper = struct {
    pub const Kind = enum { map, filter, take, drop, flat_map, wrap };
    kind: Kind,
    iter: *Object,
    next: Value,
    func: Value = .undefined,
    remaining: f64 = 0,
    counter: f64 = 0,
    inner: ?*Object = null,
    inner_next: Value = .undefined,
    started: bool = false,
    running: bool = false,
    done: bool = false,
};

const SparseItem = struct { value: Value, attr: Attr };
pub const Sparse = struct {
    map: Map = .empty,
    /// The script picks the indices; the seed keeps it from picking ones that collide.
    seed: u32,
    gone: u32 = 0,

    const Map = std.HashMapUnmanaged(u32, SparseItem, Ctx, 75);
    const Ctx = struct {
        seed: u32,
        pub fn hash(c: Ctx, i: u32) u64 {
            return std.hash.int(@as(u64, c.seed) << 32 | i);
        }
        pub fn eql(_: Ctx, a: u32, b: u32) bool {
            return a == b;
        }
    };

    pub fn get(s: *const Sparse, i: u32) ?SparseItem {
        return s.map.getContext(i, .{ .seed = s.seed });
    }
    pub fn put(s: *Sparse, gpa: std.mem.Allocator, i: u32, x: SparseItem) error{OutOfMemory}!void {
        return s.map.putContext(gpa, i, x, .{ .seed = s.seed });
    }
    pub fn remove(s: *Sparse, i: u32) bool {
        if (!s.map.removeContext(i, .{ .seed = s.seed })) return false;
        churn.removed(&s.map, &s.gone, 1, Ctx{ .seed = s.seed });
        return true;
    }
};

/// Assigning past the end of the dense part by more than this goes to the sparse map.
const max_gap = 1024;

pub const Object = struct {
    cell: heap.Cell,
    shape: *Shape,
    proto: ?*Object,
    slots: std.ArrayList(Value) = .empty,
    /// Elements 0..len with default attributes; `.empty` marks holes. Once `sparse` exists
    /// the dense part no longer grows, so every sparse index is >= elements.len.
    elements: std.ArrayList(Value) = .empty,
    sparse: ?*Sparse = null,
    /// Arrays: the `length` property.
    array_len: u32 = 0,
    flags: Flags = .{},
    data: Data = .ordinary,

    pub const Flags = packed struct(u16) {
        extensible: bool = true,
        callable: bool = false,
        constructor: bool = false,
        length_writable: bool = true,
        /// `document.all`-like objects (Annex B [[IsHTMLDDA]]).
        html_dda: bool = false,
        /// Prototype objects that must stay immutable: Object.prototype.
        immutable_proto: bool = false,
        /// Class constructors cannot be called without `new`.
        class_constructor: bool = false,
        derived: bool = false,
        /// `preventExtensions` is refused, as for a window's `location`.
        stays_extensible: bool = false,
        _: u7 = 0,
    };

    pub fn create(rt: *Runtime, proto: ?*Object, data: Data) Error!*Object {
        return rt.heap.create(Object, .object, .{
            .cell = undefined,
            .shape = rt.root_shapes.get(cache.Class.of(data)),
            .proto = proto,
            .data = data,
        });
    }

    pub fn isArray(o: *const Object) bool {
        return o.data == .array;
    }

    pub fn realmOf(o: *Object, rt: *Runtime) Error!*Realm {
        var f = o;
        while (true) switch (f.data) {
            .closure => |c| return c.code.realm,
            .native => |n| return n.realm,
            .bound => |b| {
                try rt.tick(1);
                f = b.target;
            },
            .proxy => |p| {
                try rt.tick(1);
                f = p.target orelse return rt.throwType("Cannot perform operation on a revoked proxy", .{});
            },
            else => return rt.realm,
        };
    }

    // Raw storage -------------------------------------------------------------------------

    /// Own property in the shape, elements or sparse map; no exotic behaviour.
    fn rawGet(o: *Object, key: Key) ?SparseItem {
        switch (key) {
            .index => |i| {
                if (i < o.elements.items.len) {
                    const x = o.elements.items[i];
                    return if (x == .empty) null else .{ .value = x, .attr = .all };
                }
                const s = o.sparse orelse return null;
                return s.get(i);
            },
            else => {
                const i = o.shape.lookup(key) orelse return null;
                return .{ .value = o.slots.items[i], .attr = o.shape.entry(i).attr };
            },
        }
    }

    fn itemProp(it: SparseItem) Prop {
        if (it.attr.accessor) return .{ .get = it.value.accessor.get, .set = it.value.accessor.set, .attr = it.attr };
        return .{ .value = it.value, .attr = it.attr };
    }

    fn makeSparse(o: *Object, rt: *Runtime) Error!*Sparse {
        if (o.sparse) |s| return s;
        const s = try rt.gpa.create(Sparse);
        s.* = .{ .seed = rt.atoms.seed };
        o.sparse = s;
        return s;
    }

    /// Move the dense part into the sparse map, for attributes the dense part cannot hold.
    fn undense(o: *Object, rt: *Runtime) Error!*Sparse {
        const s = try o.makeSparse(rt);
        try s.map.ensureUnusedCapacityContext(rt.gpa, @intCast(o.elements.items.len), .{ .seed = s.seed });
        for (o.elements.items, 0..) |x, i| {
            if (x != .empty) s.map.putAssumeCapacityContext(@intCast(i), .{ .value = x, .attr = .all }, .{ .seed = s.seed });
        }
        o.elements.clearAndFree(rt.gpa);
        return s;
    }

    /// Create or overwrite an own property, bypassing every check. `value` is an accessor
    /// cell when `attr.accessor`.
    pub fn rawPut(o: *Object, rt: *Runtime, key: Key, value: Value, attr: Attr) Error!void {
        switch (key) {
            .index => |i| {
                if (attr == Attr.all) {
                    const n = o.elements.items.len;
                    if (i < n) {
                        o.elements.items[i] = value;
                        return;
                    }
                    if (o.sparse == null and i - n <= max_gap) {
                        try o.elements.ensureTotalCapacity(rt.gpa, i + 1);
                        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
                        while (o.elements.items.len < i) o.elements.appendAssumeCapacity(.empty);
                        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
                        o.elements.appendAssumeCapacity(value);
                        return;
                    }
                    const s = try o.makeSparse(rt);
                    return s.put(rt.gpa, i, .{ .value = value, .attr = attr });
                }
                const s = try o.undense(rt);
                return s.put(rt.gpa, i, .{ .value = value, .attr = attr });
            },
            else => {
                if (o.shape.lookup(key)) |i| {
                    if (o.shape.entry(i).attr != attr) {
                        o.shape = try o.shape.toUnique(rt);
                        o.shape.entry(i).attr = attr;
                        o.shape.touch(rt);
                    }
                    o.slots.items[i] = value;
                    return;
                }
                try rt.heap.root(&o.cell);
                rt.rootValue(value) catch |e| return e;
                try o.slots.ensureUnusedCapacity(rt.gpa, 1);
                if (o.shape.deleted > 16 and o.shape.deleted > o.shape.count / 2) o.shape.compact(rt, &o.slots);
                const next = try o.shape.add(rt, key, attr);
                // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
                o.slots.appendAssumeCapacity(value);
                o.shape = next;
            },
        }
    }

    fn rawDelete(o: *Object, rt: *Runtime, key: Key) Error!void {
        switch (key) {
            .index => |i| {
                if (i < o.elements.items.len) {
                    if (i + 1 == o.elements.items.len) {
                        o.elements.items.len -= 1;
                    } else o.elements.items[i] = .empty;
                } else if (o.sparse) |s| _ = s.remove(i);
            },
            else => {
                const i = o.shape.lookup(key) orelse return;
                o.shape = try o.shape.toUnique(rt);
                o.shape.remove(rt, i);
                o.slots.items[i] = .undefined;
            },
        }
    }

    // Convenience for building intrinsics and results --------------------------------------

    pub fn put(o: *Object, rt: *Runtime, key: Key, value: Value, attr: Attr) Error!void {
        if (o.data == .array and key == .index and key.index >= o.array_len) o.array_len = key.index + 1;
        return o.rawPut(rt, key, value, attr);
    }

    /// Assign element `i` of an array when it is the next one and nothing on the prototype chain
    /// can have a say. False: nothing was done.
    pub fn appendDense(o: *Object, rt: *Runtime, i: u64, x: Value) Error!bool {
        const f = o.flags;
        if (o.data != .array or i != o.array_len or o.elements.items.len != i or o.sparse != null) return false;
        if (!f.extensible or !f.length_writable or i == std.math.maxInt(u32)) return false;
        var p = o.proto;
        for (0..3) |_| {
            const q = p orelse break;
            if (q.data != .array and cache.Class.of(q.data) != .plain) return false;
            if (q.elements.items.len != 0 or q.sparse != null) return false;
            p = q.proto;
        } else if (p != null) return false;
        try o.elements.append(rt.gpa, x);
        o.array_len += 1;
        return true;
    }

    pub fn putAccessor(o: *Object, rt: *Runtime, key: Key, get_fn: ?*Object, set_fn: ?*Object, attr: Attr) Error!void {
        const a = try rt.heap.create(v.Accessor, .accessor, .{ .cell = undefined, .get = get_fn, .set = set_fn });
        var at = attr;
        at.accessor = true;
        at.writable = false;
        return o.rawPut(rt, key, .{ .accessor = a }, at);
    }

    fn exotic(o: *const Object) ?*const Exotic {
        return if (o.data == .host) o.data.host.tag.exotic else null;
    }

    // [[GetOwnProperty]] ------------------------------------------------------------------

    pub fn getOwn(o: *Object, rt: *Runtime, key: Key) Error!?Prop {
        switch (o.data) {
            .proxy => return proxy.getOwn(rt, o, key),
            else => return o.getOwnNoProxy(rt, key),
        }
    }

    fn getOwnNoProxy(o: *Object, rt: *Runtime, key: Key) Error!?Prop {
        switch (o.data) {
            .array => if (key == .string and key.string == rt.atom(.length))
                return .{ .value = .num(o.array_len), .attr = .{ .writable = o.flags.length_writable } },
            .string => |s| switch (key) {
                .index => |i| if (i < s.len) return .{
                    .value = .{ .string = try rt.charString((try s.view(rt)).at(i)) },
                    .attr = .{ .enumerable = true },
                },
                .string => |k| if (k == rt.atom(.length)) return .{ .value = .num(s.len), .attr = .none },
                else => {},
            },
            .typed_array => |t| if (try typed.numericKey(rt, key)) |idx| {
                const x = (try typed.getElement(rt, t, idx)) orelse return null;
                return .{ .value = x, .attr = .all };
            },
            .mapped_arguments => |m| if (key == .index and key.index < m.slots.len) if (m.slots[key.index]) |slot| {
                const it = o.rawGet(key) orelse return null;
                return .{ .value = m.env.slots[slot], .attr = it.attr };
            },
            .namespace => |m| return module.namespaceGetOwn(rt, m, o, key),
            .host => |h| if (h.tag.exotic) |x| if (try x.get_own(rt, o, key)) |p| return p,
            else => {},
        }
        return itemProp(o.rawGet(key) orelse return null);
    }

    // [[Get]] -----------------------------------------------------------------------------

    /// Get with the object itself as receiver. The result is rooted in temps.
    pub fn get(o: *Object, rt: *Runtime, key: Key) Error!Value {
        return o.getWith(rt, key, .{ .object = o });
    }

    pub fn getWith(start: *Object, rt: *Runtime, key: Key, receiver: Value) Error!Value {
        var o = start;
        while (true) {
            switch (o.data) {
                .proxy => return proxy.get(rt, o, key, receiver),
                .typed_array => |t| if (try typed.numericKey(rt, key)) |idx|
                    return (try typed.getElement(rt, t, idx)) orelse .undefined,
                .array, .string, .mapped_arguments, .namespace, .host => if (try o.getOwnNoProxy(rt, key)) |p| {
                    if (p.attr.accessor) return callGetter(rt, p.get, receiver);
                    try rt.rootValue(p.value);
                    return p.value;
                } else {
                    o = o.proto orelse return .undefined;
                    try rt.tick(1);
                    continue;
                },
                else => {},
            }
            if (o.rawGet(key)) |it| {
                if (it.attr.accessor) return callGetter(rt, it.value.accessor.get, receiver);
                try rt.rootValue(it.value);
                return it.value;
            }
            o = o.proto orelse return .undefined;
            try rt.tick(1);
        }
    }

    fn callGetter(rt: *Runtime, g: ?*Object, receiver: Value) Error!Value {
        const f = g orelse return .undefined;
        return rt.call(.{ .object = f }, receiver, &.{});
    }

    // [[HasProperty]] ---------------------------------------------------------------------

    pub fn has(start: *Object, rt: *Runtime, key: Key) Error!bool {
        var o = start;
        while (true) {
            switch (o.data) {
                .proxy => return proxy.has(rt, o, key),
                .typed_array => |t| if (try typed.numericKey(rt, key)) |idx| return typed.validIndex(t, idx),
                .namespace => |m| return module.namespaceHas(rt, m, o, key),
                else => {},
            }
            if (try o.getOwnNoProxy(rt, key) != null) return true;
            o = o.proto orelse return false;
            try rt.tick(1);
        }
    }

    pub fn hasOwn(o: *Object, rt: *Runtime, key: Key) Error!bool {
        return try o.getOwn(rt, key) != null;
    }

    // [[Set]] -----------------------------------------------------------------------------

    /// Assignment that throws on failure, as strict code does.
    pub fn set(o: *Object, rt: *Runtime, key: Key, value: Value) Error!void {
        if (!try o.setWith(rt, key, value, .{ .object = o }))
            return rt.throwType("Cannot assign to read only property '{f}'", .{rt.fmtKey(key)});
    }

    pub fn setWith(start: *Object, rt: *Runtime, key: Key, value: Value, receiver: Value) Error!bool {
        // The common case: an existing writable data property of an ordinary receiver.
        if (receiver == .object and receiver.object == start) switch (start.data) {
            .proxy, .typed_array, .namespace, .mapped_arguments, .string, .host => {},
            else => switch (key) {
                .index => |i| if (i < start.elements.items.len and start.elements.items[i] != .empty) {
                    start.elements.items[i] = value;
                    return true;
                },
                else => if (start.shape.lookup(key)) |i| {
                    const a = start.shape.entry(i).attr;
                    if (a.writable and !a.accessor) {
                        start.slots.items[i] = value;
                        return true;
                    }
                },
            },
        };
        if (receiver == .object and receiver.object == start) if (start.exotic()) |x| if (x.set) |f|
            if (try f(rt, start, key, value)) |ok| return ok;
        var o = start;
        while (true) {
            switch (o.data) {
                .proxy => return proxy.set(rt, o, key, value, receiver),
                .typed_array => |t| if (try typed.numericKey(rt, key)) |idx| {
                    if (receiver == .object and receiver.object == o) {
                        try typed.setElement(rt, t, idx, value);
                        return true;
                    }
                    if (!typed.validIndex(t, idx)) return true;
                },
                .namespace => return false,
                else => {},
            }
            const gives_way = key != .index and if (o.exotic()) |x| x.names_give_way else false;
            if (if (gives_way) if (o.rawGet(key)) |it| itemProp(it) else null else try o.getOwnNoProxy(rt, key)) |p| {
                if (p.attr.accessor) {
                    const f = p.set orelse return false;
                    _ = try rt.call(.{ .object = f }, receiver, &.{value});
                    return true;
                }
                if (!p.attr.writable) return false;
                break;
            }
            o = o.proto orelse break;
            try rt.tick(1);
        }
        if (receiver != .object) return false;
        const r = receiver.object;
        if (try r.getOwn(rt, key)) |p| {
            if (p.attr.accessor or !p.attr.writable) return false;
            return r.defineOwn(rt, key, .{ .value = value });
        }
        return r.defineOwn(rt, key, Desc.data(value, .all));
    }

    // [[DefineOwnProperty]] ---------------------------------------------------------------

    pub fn defineOwn(o: *Object, rt: *Runtime, key: Key, d: Desc) Error!bool {
        switch (o.data) {
            .proxy => return proxy.defineOwn(rt, o, key, d),
            .array => {
                if (key == .string and key.string == rt.atom(.length)) return o.defineLength(rt, d);
                if (key == .index and key.index >= o.array_len) {
                    if (!o.flags.length_writable) return false;
                    if (!try o.ordinaryDefine(rt, key, d)) return false;
                    o.array_len = key.index + 1;
                    return true;
                }
            },
            .typed_array => |t| if (try typed.numericKey(rt, key)) |idx| {
                if (!typed.validIndex(t, idx)) return false;
                if (d.configurable == false or d.enumerable == false or d.isAccessor() or d.writable == false) return false;
                if (d.value) |x| try typed.setElement(rt, t, idx, x);
                return true;
            },
            .mapped_arguments => |m| if (key == .index and key.index < m.slots.len) if (m.slots[key.index]) |slot| {
                var nd = d;
                // Freezing a mapped argument captures its current value.
                if (d.isData() and d.value == null and d.writable == false) nd.value = m.env.slots[slot];
                if (!try o.ordinaryDefine(rt, key, nd)) return false;
                if (d.isAccessor()) {
                    m.slots[key.index] = null;
                } else {
                    if (d.value) |x| m.env.slots[slot] = x;
                    if (d.writable == false) m.slots[key.index] = null;
                }
                return true;
            },
            .namespace => |m| return module.namespaceDefine(rt, m, o, key, d),
            .host => |h| if (h.tag.exotic) |x| {
                if (d.isAccessor()) {
                    if (try x.get_own(rt, o, key) != null) return false;
                } else if (x.set) |f| {
                    if (try f(rt, o, key, d.value orelse .undefined)) |ok| return ok;
                } else if (try x.get_own(rt, o, key) != null) return false;
            },
            else => {},
        }
        return o.ordinaryDefine(rt, key, d);
    }

    /// Validate `d` against `cur` (ValidateAndApplyPropertyDescriptor without the apply).
    pub fn compatible(extensible: bool, d: Desc, cur: ?Prop) bool {
        const c = cur orelse return extensible;
        if (!c.attr.configurable) {
            if (d.configurable == true) return false;
            if (d.enumerable) |e| if (e != c.attr.enumerable) return false;
            if (d.isAccessor() != c.attr.accessor and (d.isAccessor() or d.isData())) return false;
            if (c.attr.accessor) {
                if (d.get) |g| if (g.asObject() != c.get) return false;
                if (d.set) |s| if (s.asObject() != c.set) return false;
            } else if (!c.attr.writable) {
                if (d.writable == true) return false;
                if (d.value) |x| if (!sameValueFlat(x, c.value)) return false;
            }
        }
        return true;
    }

    fn ordinaryDefine(o: *Object, rt: *Runtime, key: Key, d: Desc) Error!bool {
        const cur = try o.getOwnNoProxy(rt, key);
        // Comparing strings may need them flat, which can fail; do it before validating.
        if (cur) |c| if (d.value) |x| {
            if (x == .string) _ = try x.string.view(rt);
            if (c.value == .string) _ = try c.value.string.view(rt);
        };
        if (!compatible(o.flags.extensible, d, cur)) return false;
        const old: Attr = if (cur) |c| c.attr else .none;
        var attr: Attr = .{
            .enumerable = d.enumerable orelse old.enumerable,
            .configurable = d.configurable orelse old.configurable,
        };
        if (d.isAccessor() or (!d.isData() and old.accessor)) {
            attr.accessor = true;
            const g = if (d.get) |g| g.asObject() else if (old.accessor) cur.?.get else null;
            const s = if (d.set) |s| s.asObject() else if (old.accessor) cur.?.set else null;
            if (cur != null and old.accessor and attr == old and cur.?.get == g and cur.?.set == s) return true;
            try o.putAccessor(rt, key, g, s, attr);
            return true;
        }
        attr.writable = d.writable orelse (old.writable and !old.accessor);
        const value: Value = d.value orelse if (cur != null and !old.accessor) cur.?.value else .undefined;
        // String wrapper characters are virtual and can only be redefined as they are.
        if (o.data == .string and cur != null and o.rawGet(key) == null) return true;
        try o.rawPut(rt, key, value, attr);
        return true;
    }

    fn defineLength(o: *Object, rt: *Runtime, d: Desc) Error!bool {
        var new_len = o.array_len;
        if (d.value) |x| {
            const n = try rt.toUint32(x);
            const f = try rt.toNumber(x);
            if (@as(f64, @floatFromInt(n)) != f) return rt.throwRange("Invalid array length", .{});
            new_len = n;
        }
        if (d.configurable == true or d.enumerable == true or d.isAccessor()) return false;
        if (!o.flags.length_writable) {
            if (d.writable == true or new_len != o.array_len) return false;
            return true;
        }
        const ok = try o.setArrayLength(rt, new_len);
        if (d.writable == false) o.flags.length_writable = false;
        return ok;
    }

    /// Set `length`, deleting elements past the end. False when a non-configurable element
    /// stopped the truncation.
    pub fn setArrayLength(o: *Object, rt: *Runtime, n: u32) Error!bool {
        if (n < o.array_len) {
            if (o.sparse) |s| {
                try rt.tick(s.map.capacity());
                var doomed: std.ArrayList(u32) = .empty;
                defer doomed.deinit(rt.gpa);
                var it = s.map.iterator();
                var stop: ?u32 = null;
                while (it.next()) |e| if (e.key_ptr.* >= n) {
                    if (!e.value_ptr.attr.configurable) {
                        if (stop == null or e.key_ptr.* > stop.?) stop = e.key_ptr.*;
                    } else try doomed.append(rt.gpa, e.key_ptr.*);
                };
                for (doomed.items) |i| if (stop == null or i > stop.?) {
                    _ = s.remove(i);
                };
                if (stop) |i| {
                    o.array_len = i + 1;
                    return false;
                }
            }
            if (n < o.elements.items.len) {
                if (n == 0) o.elements.clearAndFree(rt.gpa) else o.elements.shrinkRetainingCapacity(n);
            }
        }
        o.array_len = n;
        return true;
    }

    // [[Delete]] --------------------------------------------------------------------------

    pub fn delete(o: *Object, rt: *Runtime, key: Key) Error!bool {
        switch (o.data) {
            .proxy => return proxy.delete(rt, o, key),
            .typed_array => |t| if (try typed.numericKey(rt, key)) |idx| return !typed.validIndex(t, idx),
            .namespace => |m| return module.namespaceDelete(rt, m, o, key),
            .host => |h| if (h.tag.exotic) |x| {
                if (x.delete) |f| {
                    if (try f(rt, o, key)) |ok| return ok;
                } else if (try x.get_own(rt, o, key) != null) return false;
            },
            else => {},
        }
        const p = (try o.getOwnNoProxy(rt, key)) orelse return true;
        if (!p.attr.configurable) return false;
        try o.rawDelete(rt, key);
        if (o.data == .mapped_arguments and key == .index) {
            const m = o.data.mapped_arguments;
            if (key.index < m.slots.len) m.slots[key.index] = null;
        }
        return true;
    }

    // [[OwnPropertyKeys]] -----------------------------------------------------------------

    /// Own keys in specification order, rooted in temps. Private symbols are left out.
    pub fn ownKeys(o: *Object, rt: *Runtime) Error!std.ArrayList(Key) {
        const gpa = rt.gpa;
        if (o.data == .proxy) return proxy.ownKeys(rt, o);
        var out: std.ArrayList(Key) = .empty;
        errdefer out.deinit(gpa);
        if (o.data == .namespace) {
            try module.namespaceKeys(rt, o.data.namespace, &out);
        }
        if (o.exotic()) |x| try x.keys(rt, o, &out);
        const virtual: usize = switch (o.data) {
            .string => |s| s.len,
            .typed_array => |t| typed.length(t) orelse 0,
            else => 0,
        };
        try rt.tick(virtual + o.elements.items.len + o.shape.count);
        try out.ensureUnusedCapacity(gpa, virtual + o.elements.items.len + o.shape.count);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        for (0..virtual) |i| out.appendAssumeCapacity(.{ .index = @intCast(i) });
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        for (o.elements.items, 0..) |x, i| if (x != .empty) out.appendAssumeCapacity(.{ .index = @intCast(i) });
        if (o.sparse) |s| {
            const start = out.items.len;
            // The keys are also sorted.
            try rt.tick(@as(u64, s.map.capacity()) * 8);
            try out.ensureUnusedCapacity(gpa, s.map.count());
            var it = s.map.keyIterator();
            // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
            while (it.next()) |i| out.appendAssumeCapacity(.{ .index = i.* });
            std.sort.pdq(Key, out.items[start..], {}, struct {
                fn lt(_: void, a: Key, b: Key) bool {
                    return a.index < b.index;
                }
            }.lt);
        }
        if (o.data == .array or o.data == .string) try out.append(gpa, rt.key(.length));
        var symbols = false;
        for (o.shape.entries()) |e| {
            if (e.deleted) continue;
            switch (e.key) {
                .string => |s| {
                    try rt.heap.root(&s.cell);
                    try out.append(gpa, e.key);
                },
                else => symbols = true,
            }
        }
        if (symbols) for (o.shape.entries()) |e| {
            if (e.deleted or e.key != .symbol or e.key.symbol.private) continue;
            try rt.heap.root(&e.key.symbol.cell);
            try out.append(gpa, e.key);
        };
        return out;
    }

    // Prototype and extensibility ---------------------------------------------------------

    pub fn getProto(o: *Object, rt: *Runtime) Error!?*Object {
        return if (o.data == .proxy) proxy.getProto(rt, o) else o.proto;
    }

    pub fn setProto(o: *Object, rt: *Runtime, p: ?*Object) Error!bool {
        if (o.data == .proxy) return proxy.setProto(rt, o, p);
        if (o.proto == p) return true;
        if (!o.flags.extensible or o.flags.immutable_proto or o.data == .namespace) return false;
        var c = p;
        while (c) |x| {
            if (x == o) return false;
            if (x.data == .proxy) break;
            c = x.proto;
            try rt.tick(1);
        }
        o.proto = p;
        return true;
    }

    pub fn isExtensible(o: *Object, rt: *Runtime) Error!bool {
        return if (o.data == .proxy) proxy.isExtensible(rt, o) else o.flags.extensible;
    }

    pub fn preventExtensions(o: *Object, rt: *Runtime) Error!bool {
        if (o.data == .proxy) return proxy.preventExtensions(rt, o);
        if (o.data == .typed_array and !typed.isFixedLength(o.data.typed_array) or o.flags.stays_extensible) return false;
        o.flags.extensible = false;
        return true;
    }

    // Private elements: raw own properties keyed by private symbols ------------------------

    pub fn privateGet(o: *Object, key: Key) ?Prop {
        return itemProp(o.rawGet(key) orelse return null);
    }

    // Derived operations ------------------------------------------------------------------

    /// CreateDataPropertyOrThrow.
    pub fn createData(o: *Object, rt: *Runtime, key: Key, value: Value) Error!void {
        if (o.data == .array and key == .index and o.sparse == null and o.flags.extensible) {
            const i = key.index;
            if (i == o.elements.items.len and (i < o.array_len or o.flags.length_writable)) {
                try o.elements.append(rt.gpa, value);
                o.array_len = @max(o.array_len, i + 1);
                return;
            }
        }
        if (!try o.defineOwn(rt, key, Desc.data(value, .all)))
            return rt.throwType("Cannot define property '{f}'", .{rt.fmtKey(key)});
    }

    pub fn defineOrThrow(o: *Object, rt: *Runtime, key: Key, d: Desc) Error!void {
        if (!try o.defineOwn(rt, key, d))
            return rt.throwType("Cannot redefine property: {f}", .{rt.fmtKey(key)});
    }

    pub fn deleteOrThrow(o: *Object, rt: *Runtime, key: Key) Error!void {
        if (!try o.delete(rt, key))
            return rt.throwType("Cannot delete property '{f}'", .{rt.fmtKey(key)});
    }

    /// GetMethod: undefined and null become null, anything not callable throws.
    pub fn getMethod(o: *Object, rt: *Runtime, key: Key) Error!?*Object {
        return rt.asMethod(try o.get(rt, key), key);
    }

    // GC ----------------------------------------------------------------------------------

    pub fn trace(o: *Object, h: *heap.Heap) void {
        h.visit(&o.shape.cell);
        if (o.proto) |p| h.visit(&p.cell);
        for (o.slots.items) |x| h.visitValue(x);
        for (o.elements.items) |x| h.visitValue(x);
        if (o.sparse) |s| {
            var it = s.map.valueIterator();
            while (it.next()) |x| h.visitValue(x.value);
        }
        switch (o.data) {
            .ordinary, .array, .arguments, .boolean, .number, .date, .array_buffer => {},
            .host => |x| if (x.tag.trace) |f| f(x.ptr, h),
            .err => |e| if (e.source) |x| h.visit(&x.cell),
            // Weak containers are finished by trace.weak.
            .weak_set, .weak_ref => {},
            .weak_map => |w| {
                var it = w.map.iterator();
                while (it.next()) |e| if (e.key_ptr.*.marked) h.visitValue(e.value_ptr.*);
            },
            .mapped_arguments => |m| h.visit(&m.env.cell),
            .closure => |c| {
                h.visit(&c.code.cell);
                if (c.env) |e| h.visit(&e.cell);
                if (c.home) |x| h.visit(&x.cell);
                if (c.fields) |x| h.visit(&x.cell);
            },
            .native => |n| {
                h.visit(&n.realm.cell);
                for (n.slots) |x| h.visitValue(x);
            },
            .bound => |b| {
                h.visit(&b.target.cell);
                h.visitValue(b.this);
                for (b.args) |x| h.visitValue(x);
            },
            .string => |s| h.visit(&s.cell),
            .symbol => |s| h.visit(&s.cell),
            .bigint => |b| h.visit(&b.cell),
            .regexp => |r| {
                h.visit(&r.source.cell);
                h.visit(&r.flags.cell);
                for (r.program.group_names) |g| if (g) |s| h.visit(&s.cell);
            },
            .map, .set => |m| for (m.entries.items) |e| {
                h.visitValue(e.key);
                h.visitValue(e.value);
            },
            .fin_reg => |f| {
                h.visit(&f.cleanup.cell);
                h.visit(&f.realm.cell);
                for (f.items.items) |i| h.visitValue(i.held);
            },
            .promise => |p| {
                h.visitValue(p.result);
                for (p.reactions.items) |r| visitReaction(h, r);
            },
            .coroutine => |c| c.trace(h),
            .typed_array => |t| h.visit(&t.buffer.cell),
            .data_view => |t| h.visit(&t.buffer.cell),
            .proxy => |p| {
                if (p.target) |x| h.visit(&x.cell);
                if (p.handler) |x| h.visit(&x.cell);
            },
            .namespace => |m| h.visit(&m.cell),
            .array_iter => |i| if (i.target) |x| h.visit(&x.cell),
            .map_iter => |i| if (i.target) |x| h.visit(&x.cell),
            .string_iter => |i| h.visit(&i.string.cell),
            .segments => |i| h.visit(&i.string.cell),
            .intl => |x| if (x.bound) |f| h.visit(&f.cell),
            .regexp_iter => |i| {
                h.visit(&i.regexp.cell);
                h.visit(&i.string.cell);
            },
            .sync_iter => |i| {
                h.visit(&i.iter.cell);
                h.visitValue(i.next);
            },
            .helper => |i| {
                h.visit(&i.iter.cell);
                h.visitValue(i.next);
                h.visitValue(i.func);
                if (i.inner) |x| h.visit(&x.cell);
                h.visitValue(i.inner_next);
            },
            .for_in => |f| {
                if (f.object) |x| h.visit(&x.cell);
                for (f.keys.items) |k| visitKey(h, k);
                var it = f.seen.keyIterator();
                while (it.next()) |k| visitKey(h, k.*);
            },
        }
    }

    pub fn deinit(o: *Object, gpa: std.mem.Allocator) void {
        o.slots.deinit(gpa);
        o.elements.deinit(gpa);
        if (o.sparse) |s| {
            s.map.deinit(gpa);
            gpa.destroy(s);
        }
        switch (o.data) {
            .mapped_arguments => |m| {
                gpa.free(m.slots);
                gpa.destroy(m);
            },
            .native => |n| gpa.free(n.slots),
            .bound => |b| {
                gpa.free(b.args);
                gpa.destroy(b);
            },
            .regexp => |r| {
                r.program.release(gpa);
                gpa.destroy(r);
            },
            .map, .set => |m| {
                m.deinit(gpa);
                gpa.destroy(m);
            },
            .weak_map, .weak_set => |w| {
                w.map.deinit(gpa);
                gpa.destroy(w);
            },
            .fin_reg => |f| {
                f.items.deinit(gpa);
                gpa.destroy(f);
            },
            .promise => |p| {
                p.reactions.deinit(gpa);
                gpa.destroy(p);
            },
            .coroutine => |c| {
                c.deinit(gpa);
                gpa.destroy(c);
            },
            .array_buffer => |b| {
                gpa.free(b.bytes);
                gpa.destroy(b);
            },
            .for_in => |f| {
                f.keys.deinit(gpa);
                f.seen.deinit(gpa);
                gpa.destroy(f);
            },
            .host => |h| if (h.tag.finalize) |f| f(h.ptr),
            inline .typed_array, .data_view, .regexp_iter, .helper, .intl => |p| gpa.destroy(p),
            else => {},
        }
    }
};

fn visitKey(h: *heap.Heap, k: Key) void {
    switch (k) {
        .string => |x| h.visit(&x.cell),
        .symbol => |x| h.visit(&x.cell),
        .index => {},
    }
}

pub fn visitReaction(h: *heap.Heap, r: Reaction) void {
    h.visitValue(r.promise);
    h.visitValue(r.resolve);
    h.visitValue(r.reject);
    h.visitValue(r.on_fulfilled);
    h.visitValue(r.on_rejected);
    if (r.coroutine) |c| h.visit(&c.cell);
}

/// SameValue for values whose strings are already flat.
pub fn sameValueFlat(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .undefined, .null, .empty => true,
        .bool => |x| x == b.bool,
        .number => |x| (x != x and b.number != b.number) or
            (x == b.number and std.math.signbit(x) == std.math.signbit(b.number)),
        .string => |x| x.flat().eql(b.string.flat()),
        .symbol => |x| x == b.symbol,
        .bigint => |x| x.eql(b.bigint),
        .object => |x| x == b.object,
        else => false,
    };
}
