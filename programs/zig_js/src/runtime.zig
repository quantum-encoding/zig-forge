//! One JavaScript agent: heap, atoms, stacks, limits, jobs and the host's capabilities.
//! Nothing here reads a clock, a file, the environment or randomness; the host supplies what
//! scripts may observe.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const string = @import("string.zig");
const number = @import("number.zig");
const convert = @import("convert.zig");
const vm = @import("vm.zig");
const regexp = @import("regexp.zig");
const promise = @import("builtins/promise.zig");
const bytecode = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const Realm = @import("realm.zig").Realm;
const Shape = @import("shape.zig").Shape;
const cache = @import("cache.zig");
const obj = @import("object.zig");
const Object = obj.Object;
const Module = @import("module.zig").Module;
const String = string.String;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

/// Property names the engine itself uses. The tag is the spelling.
pub const Name = enum {
    @"*default*",
    @"-0",
    AggregateError,
    @"^",
    __proto__,
    anonymous,
    apply,
    arguments,
    async,
    as,
    at,
    bigint,
    boolean,
    buffer,
    byteLength,
    byteOffset,
    call,
    callee,
    caller,
    cause,
    concat,
    configurable,
    construct,
    constructor,
    default,
    defineProperty,
    deleteProperty,
    done,
    enumerable,
    errors,
    eval,
    exec,
    false,
    flags,
    fulfilled,
    function,
    get,
    getOwnPropertyDescriptor,
    getPrototypeOf,
    global,
    globalThis,
    groups,
    has,
    hasIndices,
    ignoreCase,
    index,
    indices,
    input,
    isExtensible,
    join,
    lastIndex,
    length,
    let,
    maxByteLength,
    message,
    multiline,
    name,
    next,
    null,
    number,
    object,
    of,
    ownKeys,
    preventExtensions,
    promise,
    prototype,
    proxy,
    raw,
    reason,
    reject,
    rejected,
    resolve,
    @"return",
    revoke,
    set,
    setPrototypeOf,
    size,
    source,
    status,
    sticky,
    string,
    symbol,
    test262,
    then,
    throw,
    toISOString,
    toJSON,
    toString,
    toLocaleString,
    true,
    undefined,
    unicode,
    unicodeSets,
    dotAll,
    value,
    valueOf,
    writable,
};

pub const WellKnown = enum {
    asyncIterator,
    hasInstance,
    isConcatSpreadable,
    iterator,
    match,
    matchAll,
    replace,
    search,
    species,
    split,
    toPrimitive,
    toStringTag,
    unscopables,
};

/// Everything a script can learn from or do to the outside goes through these. Each may be
/// null: then the feature is inert or refused.
pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Milliseconds since the epoch, for `Date`. Null: the clock stands at 0.
    now: ?*const fn (ctx: ?*anyopaque) f64 = null,
    /// Offset of local time from UTC in minutes at `ms` (UTC, or local when `is_local`).
    tz_offset: ?*const fn (ctx: ?*anyopaque, ms: f64, is_local: bool) f64 = null,
    /// The name of the local time zone in the IANA database, for `Intl`; empty if not known.
    tz_name: ?*const fn (ctx: ?*anyopaque) []const u8 = null,
    /// Uniform random bits, for `Math.random`. Null: a fixed-seed generator.
    random: ?*const fn (ctx: ?*anyopaque) u64 = null,
    /// Called every few thousand instructions; return true to stop the script.
    interrupt: ?*const fn (ctx: ?*anyopaque) bool = null,
    /// Resolve and load what `r` names; refuse a `kind` it does not know, and give JSON as
    /// `module.json`. Return a module from `Runtime.compileModule` (the same
    /// one for the same resolved name and kind). `referrer` is null outside modules. Null hook: every
    /// import fails.
    load_module: ?*const fn (ctx: ?*anyopaque, rt: *Runtime, referrer: ?*Module, r: @import("module.zig").Request) Error!*Module = null,
    /// `import(specifier)`: settle `p` later, with `module.finishImport` once everything the module
    /// imports can be had from `load_module` at once, or by rejecting it. Null hook:
    /// `load_module` is called on the spot.
    import_module: ?*const fn (ctx: ?*anyopaque, rt: *Runtime, referrer: ?*Module, r: @import("module.zig").Request, p: *Object) Error!void = null,
    /// Fill in a module's `import.meta`, on its first use.
    import_meta: ?*const fn (ctx: ?*anyopaque, rt: *Runtime, m: *Module, meta: *Object) Error!void = null,
    /// `visit` the cells the host holds. Runs inside a collection: it may not allocate.
    roots: ?*const fn (ctx: ?*anyopaque, h: *heap.Heap) void = null,
    /// Marking is over and nothing is freed yet: cells that are not `marked` are about to die. Drop
    /// what refers to them. It may free but not allocate.
    marked: ?*const fn (ctx: ?*anyopaque, h: *heap.Heap) void = null,
    /// A promise was rejected with no handler (`handled` false), or got one later.
    rejection: ?*const fn (ctx: ?*anyopaque, rt: *Runtime, p: Value, reason: Value, handled: bool) void = null,
};

pub const Options = struct {
    host: Host = .{},
    /// Bytes for everything: heap, stacks, compiled code.
    memory_limit: usize = 256 << 20,
    /// Bytecode instructions plus the work units native code reports. Null: no limit.
    instruction_limit: ?u64 = null,
    /// Values on the JavaScript stack.
    stack_values: usize = 128 << 10,
    /// Nested JavaScript calls.
    max_frames: usize = 10_000,
    /// Native stack the engine may use below the caller's frame. Must be well under the
    /// calling thread's stack size.
    native_stack: usize = 1 << 20,
    gc_stress: bool = false,
    /// Seeds string hashing, against collision attacks. Supply random bits.
    hash_seed: u32 = 0x811c9dc5,
};

pub const Job = struct {
    pub const Kind = enum { reaction, thenable, import, module, host };
    kind: Kind,
    realm: ?*Realm,
    reaction: obj.Reaction = .{ .kind = .then },
    /// reaction: whether the promise was fulfilled. thenable: [promise, thenable, then].
    ok: bool = true,
    value: Value = .undefined,
    a: Value = .undefined,
    b: Value = .undefined,
    module: ?*Module = null,
};

/// Work units between interrupt checks.
const slice_units = 4096;

pub const Runtime = struct {
    heap: heap.Heap,
    gpa: std.mem.Allocator,
    host: Host,
    atoms: string.Atoms = .{},
    names: std.EnumArray(Name, *String) = undefined,
    symbols: std.EnumArray(WellKnown, *v.Symbol) = undefined,
    /// False until every entry of `names` and `symbols` is set.
    ready: bool = false,
    has_realm: bool = false,
    root_shapes: std.EnumArray(cache.Class, *Shape) = undefined,
    /// Where functions keep `prototype`, and where they inherit `Symbol.hasInstance`.
    prototype_cache: cache.Cache = .{},
    instance_cache: cache.Cache = .{},
    /// `{ length, [Symbol.iterator], callee }` of a sloppy function's `arguments`.
    arguments_shape: ?*Shape = null,
    /// `{ value, done }`.
    iter_result_shape: ?*Shape = null,
    empty_string: *String = undefined,
    chars: [256]?*String = @splat(null),
    next_shape_id: u64 = 0,
    next_symbol_hash: u32 = 0x9e3779b9,
    symbol_registry: std.AutoArrayHashMapUnmanaged(*String, *v.Symbol) = .empty,

    stack: []Value = &.{},
    sp: usize = 0,
    frames: []vm.Frame = &.{},
    nframes: usize = 0,
    realm: *Realm = undefined,
    /// The pending exception while `error.Throw` propagates.
    exception: Value = .undefined,
    /// What a `throw` last threw that was no Error, and where: such a value carries no place.
    thrown: struct { value: Value = .undefined, at: @FieldType(obj.Data, "err") = .{} } = .{},
    /// Where the source being compiled is wrong.
    syntax_at: u32 = 0,
    /// Source position of the last uncaught throw, for diagnostics.
    jobs: std.ArrayList(Job) = .empty,
    jobs_head: usize = 0,
    current_job: ?Job = null,
    finalizers_pending: bool = false,
    /// WeakRef targets observed in the current job.
    kept_alive: std.ArrayList(*heap.Cell) = .empty,
    /// Values the embedder pinned.
    pinned: std.AutoArrayHashMapUnmanaged(*heap.Cell, u32) = .empty,

    native_limit: usize = 0,
    native_stack: usize,
    entry_depth: u32 = 0,
    /// Work units until the next slow check, and those left after it.
    fuel: u64 = 0,
    fuel_left: ?u64,
    /// Work charged where nothing could be thrown, collected by the next `tick`.
    debt: u64 = 0,
    prng: u64 = 0x2545f4914f6cdd1d,
    async_seq: u64 = 0,
    /// Objects being joined, to cut cycles.
    joining: std.ArrayList(*Object) = .empty,
    /// Case-folding pairs for RegExp /i and /iu, built on first use.
    case_pairs: [2]?[]const [2]u21 = .{ null, null },

    pub fn create(parent: std.mem.Allocator, opts: Options) error{OutOfMemory}!*Runtime {
        const rt = try parent.create(Runtime);
        rt.* = .{
            .heap = .{ .parent = parent, .limit = opts.memory_limit },
            .gpa = undefined,
            .host = opts.host,
            .native_stack = opts.native_stack,
            .fuel_left = null,
        };
        rt.gpa = rt.heap.allocator();
        errdefer rt.destroy();
        rt.atoms.seed = opts.hash_seed;
        rt.enter();
        defer rt.leave();
        // The budget and the host's interrupt are for scripts, not for building the realm.
        rt.fuel = std.math.maxInt(u64);
        rt.init(opts) catch return error.OutOfMemory;
        rt.heap.stress = opts.gc_stress;
        rt.fuel_left = opts.instruction_limit;
        rt.fuel = 0;
        rt.debt = 0;
        return rt;
    }

    fn init(rt: *Runtime, opts: Options) Error!void {
        rt.stack = try rt.gpa.alloc(Value, opts.stack_values);
        rt.frames = try rt.gpa.alloc(vm.Frame, opts.max_frames);
        rt.heap.disabled += 1;
        defer rt.heap.disabled -= 1;
        rt.empty_string = try rt.atoms.intern(rt, .{ .latin1 = "" }, null);
        for (std.enums.values(Name)) |n| rt.names.set(n, try rt.atoms.intern(rt, .{ .latin1 = @tagName(n) }, null));
        for (std.enums.values(cache.Class)) |c| rt.root_shapes.set(c, try Shape.createRoot(rt));
        for (std.enums.values(WellKnown)) |s| {
            const d = try string.concat(rt, try string.fromLatin1(rt, "Symbol."), try string.fromLatin1(rt, @tagName(s)));
            rt.symbols.set(s, try rt.newSymbol(d));
        }
        rt.ready = true;
        rt.realm = try Realm.create(rt);
        rt.heap.release(0);
    }

    pub fn destroy(rt: *Runtime) void {
        const parent = rt.heap.parent;
        const gpa = rt.gpa;
        rt.jobs.deinit(gpa);
        rt.joining.deinit(gpa);
        rt.kept_alive.deinit(gpa);
        rt.pinned.deinit(gpa);
        rt.symbol_registry.deinit(gpa);
        rt.heap.deinit();
        rt.atoms.set.deinit(gpa);
        for (rt.case_pairs) |c| if (c) |x| gpa.free(x);
        gpa.free(rt.stack);
        gpa.free(rt.frames);
        std.debug.assert(rt.heap.bytes == 0);
        parent.destroy(rt);
    }

    // Entry from the host -----------------------------------------------------------------

    /// Every host entry point brackets itself with `enter`/`leave`, which fix the native
    /// stack budget and drop temporary roots.
    pub fn enter(rt: *Runtime) void {
        if (rt.entry_depth == 0) {
            const here = @frameAddress();
            rt.native_limit = here -| rt.native_stack;
        }
        rt.entry_depth += 1;
    }

    pub fn leave(rt: *Runtime) void {
        rt.entry_depth -= 1;
        if (rt.entry_depth == 0) rt.heap.release(0);
    }

    // Limits ------------------------------------------------------------------------------

    pub inline fn checkStack(rt: *Runtime) Error!void {
        if (@frameAddress() < rt.native_limit) return rt.stackOverflow();
    }

    pub fn stackOverflow(rt: *Runtime) Error {
        @branchHint(.cold);
        return rt.throwRange("Maximum call stack size exceeded", .{});
    }

    /// Charge `n` work units.
    pub inline fn tick(rt: *Runtime, n: u64) Error!void {
        if (rt.fuel >= n) {
            rt.fuel -= n;
        } else try rt.refuel(n);
    }

    /// Charge work from a place that cannot fail, such as the allocator or the collector.
    pub inline fn charge(rt: *Runtime, n: u64) void {
        if (rt.fuel >= n) {
            rt.fuel -= n;
        } else {
            rt.debt +|= n - rt.fuel;
            rt.fuel = 0;
        }
    }

    fn refuel(rt: *Runtime, n: u64) Error!void {
        @branchHint(.cold);
        const need = n - rt.fuel +| rt.debt;
        rt.fuel = 0;
        rt.debt = 0;
        if (rt.fuel_left) |*left| {
            if (left.* < need) {
                left.* = 0;
                return error.Terminated;
            }
            left.* -= need;
            const more = @min(left.*, slice_units);
            left.* -= more;
            rt.fuel = more;
        } else rt.fuel = slice_units;
        if (rt.host.interrupt) |f| if (f(rt.host.ctx)) return error.Terminated;
    }

    /// Replace the remaining instruction budget.
    pub fn setInstructionLimit(rt: *Runtime, n: ?u64) void {
        rt.fuel = 0;
        rt.debt = 0;
        rt.fuel_left = n;
    }

    // Names, strings and symbols ----------------------------------------------------------

    pub inline fn atom(rt: *const Runtime, n: Name) *String {
        return rt.names.get(n);
    }

    pub inline fn key(rt: *const Runtime, n: Name) Key {
        return .{ .string = rt.names.get(n) };
    }

    pub inline fn emptyKey(rt: *const Runtime) Key {
        return .{ .string = rt.empty_string };
    }

    pub inline fn sym(rt: *const Runtime, s: WellKnown) Key {
        return .{ .symbol = rt.symbols.get(s) };
    }

    pub fn intern(rt: *Runtime, view: string.View) Error!*String {
        return rt.atoms.intern(rt, view, null);
    }

    pub fn internString(rt: *Runtime, s: *String) Error!*String {
        if (s.atom) {
            try rt.heap.root(&s.cell);
            return s;
        }
        try rt.heap.root(&s.cell);
        return rt.atoms.intern(rt, try s.view(rt), s);
    }

    /// The shared one-character string.
    pub fn charString(rt: *Runtime, c: u16) Error!*String {
        if (c < 256) {
            if (rt.chars[c]) |s| return s;
            const s = try rt.atoms.intern(rt, .{ .latin1 = &.{@intCast(c)} }, null);
            rt.chars[c] = s;
            return s;
        }
        const buf = try rt.gpa.dupe(u16, &.{c});
        errdefer rt.gpa.free(buf);
        return rt.heap.create(String, .string, .{ .cell = undefined, .len = 1, .data = .{ .wide = buf } });
    }

    pub fn newSymbol(rt: *Runtime, description: ?*String) Error!*v.Symbol {
        rt.next_symbol_hash = rt.next_symbol_hash *% 0x01000193 +% 0x9e3779b9;
        return rt.heap.create(v.Symbol, .symbol, .{
            .cell = undefined,
            .description = description,
            .hash = rt.next_symbol_hash,
        });
    }

    pub fn rootValue(rt: *Runtime, x: Value) Error!void {
        switch (x) {
            .string => |p| try rt.heap.root(&p.cell),
            .symbol => |p| try rt.heap.root(&p.cell),
            .bigint => |p| try rt.heap.root(&p.cell),
            .object => |p| try rt.heap.root(&p.cell),
            else => {},
        }
    }

    // Diagnostics -------------------------------------------------------------------------

    pub const StrFmt = struct {
        view: ?string.View,
        pub fn format(f: StrFmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const s = f.view orelse return w.writeAll("...");
            var i: usize = 0;
            var n: usize = 0;
            while (i < s.len()) : (n += 1) {
                if (n == 80) return w.writeAll("...");
                const c = s.codePoint(i);
                i += c.len;
                var buf: [4]u8 = undefined;
                try w.writeAll(string.encodeUtf8(c.cp, &buf));
            }
        }
    };

    pub fn fmtStr(_: *Runtime, s: *String) StrFmt {
        return .{ .view = if (s.data == .rope) null else s.flat() };
    }

    pub fn fmtView(_: *Runtime, view: string.View) StrFmt {
        return .{ .view = view };
    }

    pub const KeyFmt = struct {
        key: Key,
        pub fn format(f: KeyFmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (f.key) {
                .index => |i| try w.print("{d}", .{i}),
                .string => |s| try (StrFmt{ .view = s.flat() }).format(w),
                .symbol => |s| {
                    try w.writeAll("Symbol(");
                    if (s.description) |d| try (StrFmt{ .view = if (d.data == .rope) null else d.flat() }).format(w);
                    try w.writeAll(")");
                },
            }
        }
    };

    pub fn fmtKey(_: *Runtime, k: Key) KeyFmt {
        return .{ .key = k };
    }

    pub const ValueFmt = struct {
        value: Value,
        pub fn format(f: ValueFmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (f.value) {
                .undefined => try w.writeAll("undefined"),
                .null => try w.writeAll("null"),
                .bool => |b| try w.writeAll(if (b) "true" else "false"),
                .number => |n| {
                    var buf: [number.max_string]u8 = undefined;
                    try w.writeAll(number.toString(&buf, n));
                },
                .string => |s| {
                    try w.writeByte('"');
                    try (StrFmt{ .view = if (s.data == .rope) null else s.flat() }).format(w);
                    try w.writeByte('"');
                },
                .symbol => |s| try (KeyFmt{ .key = .{ .symbol = s } }).format(w),
                .bigint => try w.writeAll("a BigInt"),
                .object => |o| try w.writeAll(if (o.flags.callable) "function" else if (o.data == .array) "[object Array]" else "#<Object>"),
                else => try w.writeAll("?"),
            }
        }
    };

    pub fn fmtValue(_: *Runtime, x: Value) ValueFmt {
        return .{ .value = x };
    }

    // Exceptions --------------------------------------------------------------------------

    fn throwError(rt: *Runtime, which: Realm.Slot, comptime fmt: []const u8, args: anytype) Error {
        @branchHint(.cold);
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print(fmt, args) catch {};
        var msg = w.buffered();
        // A truncated message may end inside a code point.
        while (msg.len > 0 and w.end == buf.len and msg[msg.len - 1] >= 0x80) msg = msg[0 .. msg.len - 1];
        if (!rt.ready) return error.OutOfMemory;
        const e = try rt.newError(which, try string.fromUtf8(rt, msg));
        rt.exception = .{ .object = e };
        return error.Throw;
    }

    pub fn newError(rt: *Runtime, which: Realm.Slot, msg: *String) Error!*Object {
        try rt.heap.root(&msg.cell);
        const e = try Object.create(rt, rt.realm.get(which), .{ .err = rt.position() });
        try e.put(rt, rt.key(.message), .{ .string = msg }, .hidden);
        return e;
    }

    /// The code that is running, if any is.
    pub fn active(rt: *Runtime) ?*const @import("bytecode.zig").Code {
        return if (rt.nframes == 0) null else rt.frames[rt.nframes - 1].code;
    }

    /// Where the innermost JavaScript frame is.
    pub fn position(rt: *Runtime) @FieldType(obj.Data, "err") {
        if (rt.nframes == 0) return .{};
        const f = &rt.frames[rt.nframes - 1];
        return .{ .source = f.code.source, .pos = f.code.position(f.pc) };
    }

    /// Where an uncaught value was thrown, if that is known.
    pub fn placeOf(rt: *Runtime, x: Value) Error!@FieldType(obj.Data, "err") {
        if (x == .object and x.object.data == .err) return x.object.data.err;
        return if (rt.thrown.at.source != null and try @import("convert.zig").sameValue(rt, x, rt.thrown.value)) rt.thrown.at else .{};
    }

    pub fn throwType(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error {
        return rt.throwError(.type_error_prototype, fmt, args);
    }
    pub fn throwRange(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error {
        return rt.throwError(.range_error_prototype, fmt, args);
    }
    pub fn throwReference(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error {
        return rt.throwError(.reference_error_prototype, fmt, args);
    }
    pub fn throwSyntaxMsg(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error {
        return rt.throwError(.syntax_error_prototype, fmt, args);
    }
    /// A defect in the engine, reported instead of crashing.
    pub fn throwInternal(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error {
        return rt.throwError(.error_prototype, "internal error: " ++ fmt, args);
    }

    /// A SyntaxError in source being parsed; the message carries line and column.
    pub fn throwSyntax(rt: *Runtime, src: string.View, pos: usize, comptime fmt: []const u8, args: anytype) Error {
        @branchHint(.cold);
        const at = lineColumn(src, pos);
        rt.syntax_at = std.math.lossyCast(u32, pos);
        return rt.throwError(.syntax_error_prototype, fmt ++ " ({d}:{d})", args ++ .{ at[0], at[1] });
    }

    pub fn throwValue(rt: *Runtime, x: Value) Error {
        rt.exception = x;
        return error.Throw;
    }

    /// Take the pending exception.
    pub fn catchValue(rt: *Runtime) Error!Value {
        const x = rt.exception;
        rt.exception = .undefined;
        try rt.rootValue(x);
        return x;
    }

    // Keys --------------------------------------------------------------------------------

    pub fn toKeyString(rt: *Runtime, s: *String) Error!Key {
        if (s.atom) {
            // Atoms made as plain strings (one character, "") may still spell an index.
            if (s.len <= 10) if (s.flat().arrayIndex()) |i| return .{ .index = i };
            try rt.heap.root(&s.cell);
            return .{ .string = s };
        }
        if (s.len <= 10) if ((try s.view(rt)).arrayIndex()) |i| return .{ .index = i };
        return .{ .string = try rt.internString(s) };
    }

    pub fn keyToString(rt: *Runtime, k: Key) Error!*String {
        return switch (k) {
            .string => |s| s,
            .index => |i| rt.numberString(@floatFromInt(i)),
            .symbol => |s| if (s.description) |d| d else rt.empty_string,
        };
    }

    /// The value a script sees for a key: a string or symbol.
    pub fn keyToValue(rt: *Runtime, k: Key) Error!Value {
        return switch (k) {
            .symbol => |s| .{ .symbol = s },
            else => .{ .string = try rt.keyToString(k) },
        };
    }

    pub fn numberString(rt: *Runtime, x: f64) Error!*String {
        var buf: [number.max_string]u8 = undefined;
        return string.fromLatin1(rt, number.toString(&buf, x));
    }

    // Calls -------------------------------------------------------------------------------

    pub const call = vm.call;
    pub const construct = vm.construct;
    pub const toPrimitive = convert.toPrimitive;
    pub const toNumber = convert.toNumber;
    pub const toNumeric = convert.toNumeric;
    pub const toInteger = convert.toInteger;
    pub const toLength = convert.toLength;
    pub const toIndex = convert.toIndex;
    pub const toUint32 = convert.toUint32;
    pub const toInt32 = convert.toInt32;
    pub const toBoolean = convert.toBoolean;
    pub const toStr = convert.toStr;
    pub const toKey = convert.toKey;
    pub const toObject = convert.toObject;
    pub const strictEquals = convert.strictEquals;
    pub const looseEquals = convert.looseEquals;
    pub const sameValue = convert.sameValue;
    pub const sameValueZero = convert.sameValueZero;

    /// GetMethod's check on a value already read.
    pub fn asMethod(rt: *Runtime, f: Value, k: Key) Error!?*Object {
        if (f.isNullish()) return null;
        if (!f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtKey(k)});
        return f.object;
    }

    /// GetV: property of any value, without wrapping primitives observably.
    pub fn getV(rt: *Runtime, x: Value, k: Key) Error!Value {
        const o: *Object = switch (x) {
            .object => |o| return o.getWith(rt, k, x),
            .string => |s| blk: {
                switch (k) {
                    .index => |i| if (i < s.len) return .{ .string = try rt.charString((try s.view(rt)).at(i)) },
                    .string => |n| if (n == rt.atom(.length)) return .num(s.len),
                    .symbol => {},
                }
                break :blk rt.realm.get(.string_prototype);
            },
            .number => rt.realm.get(.number_prototype),
            .bool => rt.realm.get(.boolean_prototype),
            .symbol => rt.realm.get(.symbol_prototype),
            .bigint => rt.realm.get(.bigint_prototype),
            else => return rt.throwType("Cannot read properties of {f} (reading '{f}')", .{ rt.fmtValue(x), rt.fmtKey(k) }),
        };
        return o.getWith(rt, k, x);
    }

    pub fn invoke(rt: *Runtime, x: Value, k: Key, args: []const Value) Error!Value {
        const f = try rt.getV(x, k);
        if (!f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtKey(k)});
        return rt.call(f, x, args);
    }

    pub fn newObject(rt: *Runtime) Error!*Object {
        return Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
    }

    pub fn newArray(rt: *Runtime, items: []const Value) Error!*Object {
        const a = try Object.create(rt, rt.realm.get(.array_prototype), .array);
        try a.elements.appendSlice(rt.gpa, items);
        a.array_len = @intCast(items.len);
        return a;
    }

    pub fn iterResult(rt: *Runtime, x: Value, done: bool) Error!Value {
        const o = try rt.newObject();
        if (rt.iter_result_shape == null) {
            const s = try o.shape.add(rt, rt.key(.value), .all);
            rt.iter_result_shape = try s.add(rt, rt.key(.done), .all);
        }
        try o.slots.ensureTotalCapacityPrecise(rt.gpa, 2);
        // zig-lens-ignore: ASSUME-CAPACITY reserved on the line above
        o.slots.appendSliceAssumeCapacity(&.{ x, .{ .bool = done } });
        o.shape = rt.iter_result_shape.?;
        return .{ .object = o };
    }

    // Regular expressions -----------------------------------------------------------------

    pub const RegExpSite = struct { src: ?string.View = null, pos: usize = 0 };

    /// Compile a pattern, turning a rejection into a SyntaxError.
    pub fn compileRegExp(rt: *Runtime, pattern: string.View, flags: regexp.Flags, site: RegExpSite) Error!*regexp.Program {
        var err: regexp.Diagnostic = .{};
        return regexp.compile(rt, pattern, flags, &err) catch |e| switch (e) {
            error.BadPattern => {
                if (site.src) |s| return rt.throwSyntax(s, site.pos, "Invalid regular expression: /{f}/: {s}", .{ rt.fmtView(pattern), err.message });
                return rt.throwSyntaxMsg("Invalid regular expression: /{f}/: {s}", .{ rt.fmtView(pattern), err.message });
            },
            else => |x| return x,
        };
    }

    // Jobs --------------------------------------------------------------------------------

    pub fn enqueue(rt: *Runtime, j: Job) Error!void {
        try rt.jobs.append(rt.gpa, j);
    }

    pub fn hasJobs(rt: *const Runtime) bool {
        return rt.jobs_head < rt.jobs.items.len or rt.finalizers_pending;
    }

    /// Run one job. False when there was none. Exceptions thrown by a job's own code settle
    /// promises; only termination and memory errors come out.
    pub fn runJob(rt: *Runtime) Error!bool {
        rt.enter();
        defer rt.leave();
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        if (rt.jobs_head >= rt.jobs.items.len) {
            // Between scripts nothing is mid-turn, so WeakRef targets need no more protection.
            if (rt.nframes == 0) rt.kept_alive.clearRetainingCapacity();
            if (!rt.finalizers_pending) return false;
            rt.finalizers_pending = false;
            try promise.runFinalizers(rt);
            rt.kept_alive.clearRetainingCapacity();
            return true;
        }
        const j = rt.jobs.items[rt.jobs_head];
        rt.jobs_head += 1;
        // The job's values stay reachable through `current_job` while it runs.
        const saved = rt.current_job;
        rt.current_job = j;
        defer rt.current_job = saved;
        if (rt.jobs_head == rt.jobs.items.len) {
            rt.jobs.clearRetainingCapacity();
            rt.jobs_head = 0;
        } else if (rt.jobs_head > 1024 and rt.jobs_head > rt.jobs.items.len / 2) {
            const rest = rt.jobs.items.len - rt.jobs_head;
            std.mem.copyForwards(Job, rt.jobs.items[0..rest], rt.jobs.items[rt.jobs_head..]);
            rt.jobs.shrinkRetainingCapacity(rest);
            rt.jobs_head = 0;
        }
        const realm = rt.realm;
        defer rt.realm = realm;
        if (j.realm) |r| rt.realm = r;
        promise.runJob(rt, j) catch |e| switch (e) {
            error.Throw => rt.exception = .undefined,
            else => return e,
        };
        rt.kept_alive.clearRetainingCapacity();
        return true;
    }

    /// Run jobs until none are left.
    pub fn runJobs(rt: *Runtime) Error!void {
        while (try rt.runJob()) {}
    }

    // Garbage collection ------------------------------------------------------------------

    fn traceJob(h: *heap.Heap, j: Job) void {
        if (j.realm) |r| h.visit(&r.cell);
        obj.visitReaction(h, j.reaction);
        h.visitValue(j.value);
        h.visitValue(j.a);
        h.visitValue(j.b);
        if (j.module) |m| h.visit(&m.cell);
    }

    pub fn traceRoots(rt: *Runtime, h: *heap.Heap) void {
        if (rt.ready) {
            for (rt.names.values) |s| h.visit(&s.cell);
            for (rt.symbols.values) |s| h.visit(&s.cell);
            for (rt.root_shapes.values) |s| h.visit(&s.cell);
            if (rt.iter_result_shape) |s| h.visit(&s.cell);
            if (rt.arguments_shape) |s| h.visit(&s.cell);
            h.visit(&rt.empty_string.cell);
            h.visit(&rt.realm.cell);
        }
        for (rt.chars) |c| if (c) |s| h.visit(&s.cell);
        for (rt.symbol_registry.keys(), rt.symbol_registry.values()) |k, s| {
            h.visit(&k.cell);
            h.visit(&s.cell);
        }
        for (rt.stack[0..rt.sp]) |x| h.visitValue(x);
        for (rt.frames[0..rt.nframes]) |*f| f.trace(h);
        h.visitValue(rt.exception);
        h.visitValue(rt.thrown.value);
        if (rt.thrown.at.source) |s| h.visit(&s.cell);
        for (rt.jobs.items[rt.jobs_head..]) |j| traceJob(h, j);
        if (rt.current_job) |j| traceJob(h, j);
        for (rt.kept_alive.items) |c| h.visit(c);
        for (rt.pinned.keys()) |c| h.visit(c);
        if (rt.host.roots) |f| f(rt.host.ctx, h);
    }
};

/// 1-based line and column of an offset.
pub fn lineColumn(src: string.View, pos: usize) [2]usize {
    var line: usize = 1;
    var start: usize = 0;
    const end = @min(pos, src.len());
    for (0..end) |i| {
        const c = src.at(i);
        if (c == '\n' or c == 0x2028 or c == 0x2029 or (c == '\r' and !(i + 1 < src.len() and src.at(i + 1) == '\n'))) {
            line += 1;
            start = i + 1;
        }
    }
    return .{ line, end - start + 1 };
}
