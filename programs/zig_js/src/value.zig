//! The JavaScript value: a tagged union, so a wrong-type access is a checked error in safe
//! builds rather than a forged pointer.
const std = @import("std");
const heap = @import("heap.zig");
const String = @import("string.zig").String;
const Object = @import("object.zig").Object;
const Env = @import("env.zig").Env;
const BigInt = @import("bigint.zig").BigInt;

/// What engine calls can fail with. `Throw` is a JavaScript exception held in
/// `Runtime.exception`; the other two cannot be caught by scripts.
pub const Error = error{ Throw, OutOfMemory, Terminated };

pub const Symbol = struct {
    cell: heap.Cell,
    description: ?*String,
    /// `#name` class elements are keyed by private symbols, which reflection never reports.
    private: bool = false,
    /// In the `Symbol.for` registry (and so not allowed as a WeakMap key).
    registered: bool = false,
    hash: u32,
};

/// Getter/setter pair; lives in a property slot whose shape entry has the accessor flag.
pub const Accessor = struct {
    cell: heap.Cell,
    get: ?*Object,
    set: ?*Object,
};

pub const Value = union(enum) {
    undefined,
    null,
    bool: bool,
    number: f64,
    string: *String,
    symbol: *Symbol,
    bigint: *BigInt,
    object: *Object,

    // Internal tags. They live in slots and on the operand stack and never reach a script.
    /// Array hole or uninitialized binding.
    empty,
    accessor: *Accessor,
    /// Saved environment under a `catch_target`.
    env: ?*Env,
    /// Bytecode offset of an active exception handler.
    catch_target: u32,
    /// Return address of a `finally` subroutine.
    ret_addr: u32,

    pub const nan: Value = .{ .number = std.math.nan(f64) };
    pub const zero: Value = .{ .number = 0 };

    pub fn num(x: anytype) Value {
        return switch (@typeInfo(@TypeOf(x))) {
            .int, .comptime_int => .{ .number = @floatFromInt(x) },
            else => .{ .number = x },
        };
    }

    /// Constructors taking the payload as an argument. `x = .{ .string = f(x) }` writes x's
    /// tag before `f` reads it; `x = .str(f(x))` cannot.
    pub fn str(s: *String) Value {
        return .{ .string = s };
    }
    pub fn double(n: f64) Value {
        return .{ .number = n };
    }
    pub fn obj(o: *Object) Value {
        return .{ .object = o };
    }

    pub fn from(o: ?*Object) Value {
        return if (o) |p| .{ .object = p } else .null;
    }

    pub fn orUndef(o: ?*Object) Value {
        return if (o) |p| .{ .object = p } else .undefined;
    }

    pub fn isUndefined(v: Value) bool {
        return v == .undefined;
    }
    pub fn isNullish(v: Value) bool {
        return v == .undefined or v == .null;
    }
    pub fn isObject(v: Value) bool {
        return v == .object;
    }
    pub fn isEmpty(v: Value) bool {
        return v == .empty;
    }
    pub fn asObject(v: Value) ?*Object {
        return if (v == .object) v.object else null;
    }
    pub fn isCallable(v: Value) bool {
        return v == .object and v.object.flags.callable;
    }
    pub fn isConstructor(v: Value) bool {
        return v == .object and v.object.flags.constructor;
    }
};

/// A property key. Strings are interned atoms and never spell an array index, so equality is
/// identity.
pub const Key = union(enum) {
    index: u32,
    string: *String,
    symbol: *Symbol,

    pub fn eql(a: Key, b: Key) bool {
        return switch (a) {
            .index => |i| b == .index and b.index == i,
            .string => |s| b == .string and b.string == s,
            .symbol => |s| b == .symbol and b.symbol == s,
        };
    }

    pub fn isString(k: Key, s: *const String) bool {
        return k == .string and k.string == s;
    }

    pub fn hash(k: Key) u32 {
        return switch (k) {
            .index => |i| i *% 0x9e3779b1,
            .string => |s| s.hash,
            .symbol => |s| s.hash,
        };
    }

    pub const Context = struct {
        /// Strings are hashed with the runtime's seed already. A table whose keys a script
        /// picks among the indices needs it too, or the script can pick colliding ones.
        seed: u32 = 0,
        pub fn hash(c: Context, k: Key) u64 {
            if (k == .index) return std.hash.int(@as(u64, c.seed) << 32 | k.index);
            return @as(u64, k.hash()) *% 0x9e3779b97f4a7c15;
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.eql(b);
        }
    };
};

/// Property attributes, kept beside the key in a shape.
pub const Attr = packed struct(u8) {
    writable: bool = false,
    enumerable: bool = false,
    configurable: bool = false,
    accessor: bool = false,
    _: u4 = 0,

    /// What assignment creates: writable, enumerable, configurable.
    pub const all: Attr = .{ .writable = true, .enumerable = true, .configurable = true };
    /// What built-in methods have: writable and configurable, not enumerable.
    pub const hidden: Attr = .{ .writable = true, .configurable = true };
    pub const config: Attr = .{ .configurable = true };
    pub const none: Attr = .{};
};

/// A property descriptor with absent fields.
pub const Desc = struct {
    value: ?Value = null,
    get: ?Value = null,
    set: ?Value = null,
    writable: ?bool = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    pub fn isAccessor(d: Desc) bool {
        return d.get != null or d.set != null;
    }
    pub fn isData(d: Desc) bool {
        return d.value != null or d.writable != null;
    }
    pub fn data(v: Value, a: Attr) Desc {
        return .{ .value = v, .writable = a.writable, .enumerable = a.enumerable, .configurable = a.configurable };
    }
};

/// An existing own property: a complete descriptor.
pub const Prop = struct {
    value: Value = .undefined,
    get: ?*Object = null,
    set: ?*Object = null,
    attr: Attr,

    pub fn desc(p: Prop) Desc {
        if (p.attr.accessor) return .{
            .get = Value.orUndef(p.get),
            .set = Value.orUndef(p.set),
            .enumerable = p.attr.enumerable,
            .configurable = p.attr.configurable,
        };
        return Desc.data(p.value, p.attr);
    }
};
