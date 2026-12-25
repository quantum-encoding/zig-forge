//! What generated code says about a message: `T._pb`, a comptime table that the binary and
//! JSON codecs are driven by.

const std = @import("std");
const wire = @import("wire.zig");

/// Numbered as FieldDescriptorProto.Type.
pub const Kind = enum(u8) {
    double = 1,
    float = 2,
    int64 = 3,
    uint64 = 4,
    int32 = 5,
    fixed64 = 6,
    fixed32 = 7,
    bool = 8,
    string = 9,
    group = 10,
    message = 11,
    bytes = 12,
    uint32 = 13,
    @"enum" = 14,
    sfixed32 = 15,
    sfixed64 = 16,
    sint32 = 17,
    sint64 = 18,

    pub fn wireType(k: Kind) wire.WireType {
        return switch (k) {
            .double, .fixed64, .sfixed64 => .i64,
            .float, .fixed32, .sfixed32 => .i32,
            .string, .bytes, .message => .len,
            .group => .sgroup,
            else => .varint,
        };
    }

    pub fn packable(k: Kind) bool {
        return switch (k) {
            .string, .bytes, .message, .group => false,
            else => true,
        };
    }

    pub fn isMessage(k: Kind) bool {
        return k == .message or k == .group;
    }
};

pub const Cardinality = enum {
    /// `x: T = zero`: zero and unset are the same, and not written.
    implicit,
    /// `x: ?T = null`.
    explicit,
    /// `x: ?T = null`, and null is an error on the way in and out.
    required,
    /// `x: []const T = &.{}`.
    repeated,
    /// `x: Map(K, V) = .{}`.
    map,
};

pub const Field = struct {
    number: u32,
    /// The member of the Zig struct, or of the union when `oneof` is set.
    name: [:0]const u8,
    proto: []const u8,
    json: []const u8,
    /// Of a map, the kind of its values.
    kind: Kind,
    card: Cardinality = .explicit,
    is_packed: bool = false,
    /// Strings (of a map, keys and values) must be UTF-8.
    utf8: bool = false,
    /// The struct member that is the union.
    oneof: ?[:0]const u8 = null,
    key: Kind = .int32,
};

/// Fields are in order of number.
pub const Message = struct {
    name: []const u8,
    fields: []const Field = &.{},
    /// MessageSet: extensions travel as groups of type and content.
    message_set: bool = false,
};

pub const Enum = struct {
    name: []const u8,
    /// A number without a name is an unknown field, not a value.
    closed: bool = false,
    /// In order of declaration; with aliases, the first name of a number is its name.
    values: []const Value,

    pub const Value = struct { name: []const u8, number: i32 };
};

/// The Zig type of one value of `f`, which is a field of `T`.
pub fn Element(comptime T: type, comptime f: Field) type {
    if (f.oneof) |o| {
        const U = @typeInfo(@FieldType(T, o)).optional.child;
        const M = @FieldType(U, f.name);
        return if (f.kind.isMessage()) @typeInfo(M).pointer.child else M;
    }
    const M = @FieldType(T, f.name);
    return switch (f.card) {
        .implicit => M,
        .explicit, .required => if (f.kind.isMessage()) @typeInfo(@typeInfo(M).optional.child).pointer.child else @typeInfo(M).optional.child,
        .repeated => @typeInfo(M).pointer.child,
        .map => M.Value,
    };
}

/// Index into `T._pb.fields`, or its length when there is no such field.
pub fn indexOf(comptime T: type, number: u32) usize {
    const fields = T._pb.fields;
    const dense_len = 64;
    const table = comptime blk: {
        @setEvalBranchQuota(100_000);
        var t: [dense_len]u16 = @splat(fields.len);
        for (fields, 0..) |f, i| if (f.number < dense_len) {
            t[f.number] = i;
        };
        break :blk t;
    };
    const numbers = comptime blk: {
        @setEvalBranchQuota(100_000);
        var n: [fields.len]u32 = undefined;
        for (fields, &n) |f, *to| to.* = f.number;
        break :blk n;
    };
    if (number < dense_len) return table[number];
    return std.sort.binarySearch(u32, &numbers, number, orderU32) orelse fields.len;
}

fn orderU32(a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

fn orderI32(a: i32, b: i32) std.math.Order {
    return std.math.order(a, b);
}

/// Whether `number` has a name in the enum `E`.
pub fn enumHas(comptime E: type, number: i32) bool {
    const sorted = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var n: [E._pb.values.len]i32 = undefined;
        for (E._pb.values, &n) |v, *to| to.* = v.number;
        std.mem.sortUnstable(i32, &n, {}, std.sort.asc(i32));
        break :blk n;
    };
    return std.sort.binarySearch(i32, &sorted, number, orderI32) != null;
}

pub fn enumName(comptime E: type, number: i32) ?[]const u8 {
    for (E._pb.values) |v| if (v.number == number) return v.name;
    return null;
}

pub fn enumNumber(comptime E: type, name: []const u8) ?i32 {
    for (E._pb.values) |v| if (std.mem.eql(u8, v.name, name)) return v.number;
    return null;
}

/// Every message type that a value of `T` can hold, itself included.
pub fn reachable(comptime T: type) []const type {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var seen: []const type = &.{T};
        var next: usize = 0;
        while (next < seen.len) : (next += 1) {
            const M = seen[next];
            for (M._pb.fields) |f| {
                if (!f.kind.isMessage()) continue;
                const E = Element(M, f);
                for (seen) |S| {
                    if (S == E) break;
                } else seen = seen ++ .{E};
            }
        }
        return seen;
    }
}

/// Whether a value of `T` can hold a map or a required field.
pub fn needsFinish(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(10_000_000);
        for (reachable(T)) |M| {
            for (M._pb.fields) |f| if (f.card == .map or f.card == .required) return true;
        }
        return false;
    }
}
