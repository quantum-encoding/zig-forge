//! Arrow's types, schemas and arrays, as they are in its IPC format.

const std = @import("std");
const flat = @import("flat.zig");
const value = @import("value.zig");
const Unit = @import("Schema.zig").Unit;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Int = struct { bits: u8, signed: bool };
pub const Decimal = struct { precision: i32, scale: i32, bytes: u8 };

/// In the order of the union `Type` in Schema.fbs, where they count from one.
pub const Type = union(enum(u8)) {
    null,
    int: Int,
    float: enum { half, single, double },
    binary,
    utf8,
    bool,
    decimal: Decimal,
    date: enum { day, milli },
    time: struct { unit: Unit, bits: u8 },
    /// Without a time zone it is the time on some clock.
    timestamp: struct { unit: Unit, zone: ?[]const u8 },
    interval: enum { year_month, day_time, month_day_nano },
    list,
    @"struct",
    @"union": Union,
    fixed_size_binary: u31,
    fixed_size_list: u31,
    /// A list of structs with a key and a value.
    map: struct { sorted: bool },
    duration: Unit,
    large_binary,
    large_utf8,
    large_list,
    run_end_encoded,
    binary_view,
    utf8_view,
    list_view,
    large_list_view,

    pub const Union = struct {
        dense: bool,
        /// For each child, what stands for it in the array.
        ids: []const u7,
    };

    /// Bytes of a value in the buffer of values, where all have the same.
    pub fn width(t: *const Type) ?usize {
        return switch (t.*) {
            .int => |i| i.bits / 8,
            .float => |p| switch (p) {
                .half => 2,
                .single => 4,
                .double => 8,
            },
            .decimal => |d| d.bytes,
            .date => |d| if (d == .day) 4 else 8,
            .time => |x| x.bits / 8,
            .timestamp, .duration => 8,
            .interval => |i| switch (i) {
                .year_month => 4,
                .day_time => 8,
                .month_day_nano => 16,
            },
            .fixed_size_binary => |n| n,
            .@"union" => 1,
            .binary_view, .utf8_view => 16,
            else => null,
        };
    }

    /// Bytes of an offset or size, if there are any.
    pub fn offsetWidth(t: *const Type) ?usize {
        return switch (t.*) {
            .binary, .utf8, .list, .map, .list_view => 4,
            .large_binary, .large_utf8, .large_list, .large_list_view => 8,
            .@"union" => |u| if (u.dense) 4 else null,
            else => null,
        };
    }

    /// Which buffers its arrays have, in the order of the IPC format; only that unions have
    /// `data` before `offsets`.
    pub const Layout = struct { validity: bool = true, offsets: bool = false, sizes: bool = false, data: bool = false, views: bool = false };

    pub fn layout(t: *const Type) Layout {
        return switch (t.*) {
            .null, .run_end_encoded => .{ .validity = false },
            .@"struct", .fixed_size_list => .{},
            .@"union" => |u| .{ .validity = false, .offsets = u.dense, .data = true },
            .binary, .utf8, .large_binary, .large_utf8 => .{ .offsets = true, .data = true },
            .list, .large_list, .map => .{ .offsets = true },
            .list_view, .large_list_view => .{ .offsets = true, .sizes = true },
            .binary_view, .utf8_view => .{ .data = true, .views = true },
            else => .{ .data = true },
        };
    }

    fn eql(a: *const Type, b: *const Type) bool {
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        return switch (a.*) {
            .timestamp => |x| x.unit == b.timestamp.unit and (x.zone == null) == (b.timestamp.zone == null) and std.mem.eql(u8, x.zone orelse "", b.timestamp.zone orelse ""),
            .@"union" => |x| x.dense == b.@"union".dense and std.mem.eql(u7, x.ids, b.@"union".ids),
            inline else => |x, tag| std.meta.eql(x, @field(b, @tagName(tag))),
        };
    }
};

pub const KeyValue = struct { key: []const u8, value: []const u8 };

pub const Field = struct {
    name: []const u8 = "",
    nullable: bool = true,
    /// Of the values, also where there is a dictionary.
    type: Type,
    dictionary: ?Encoding = null,
    children: []const Field = &.{},
    metadata: []const KeyValue = &.{},

    pub const Encoding = struct { id: i64, index: Int = .{ .bits = 32, .signed = true }, ordered: bool = false };

    /// The same arrays can be of both.
    pub fn same(a: *const Field, b: *const Field) bool {
        if ((a.dictionary == null) != (b.dictionary == null)) return false;
        if (a.dictionary) |d| if (d.id != b.dictionary.?.id or !std.meta.eql(d.index, b.dictionary.?.index)) return false;
        return a.sameValues(b);
    }

    /// As `same`, but without the outermost dictionaries.
    pub fn sameValues(a: *const Field, b: *const Field) bool {
        if (!a.type.eql(&b.type) or a.children.len != b.children.len) return false;
        for (a.children, b.children) |*x, *y| if (!x.same(y)) return false;
        return true;
    }

    /// The name of its extension type.
    pub fn extension(f: *const Field) ?[]const u8 {
        for (f.metadata) |*m| if (std.mem.eql(u8, m.key, "ARROW:extension:name")) return m.value;
        return null;
    }
};

pub const Schema = struct {
    fields: []const Field,
    metadata: []const KeyValue = &.{},
};

pub const SchemaError = flat.Error || error{ InvalidSchema, UnsupportedType, OutOfMemory };

/// Levels of fields in each other.
pub const depth_max = 64;

/// Everything that is returned points into `t` or is in `arena`.
pub fn readSchema(arena: Allocator, t: *const flat.Table) SchemaError!struct { Schema, std.builtin.Endian } {
    const endian: std.builtin.Endian = switch (try t.get(i16, 0, 0)) {
        0 => .little,
        1 => .big,
        else => return error.InvalidSchema,
    };
    // Fields can share their bytes, so that a few of them could look like any number.
    var budget = t.b.len / 8;
    const fields = try readFields(arena, t, 1, &budget, 0);
    return .{ .{ .fields = fields, .metadata = try readMetadata(arena, t, 2, &budget) }, endian };
}

pub fn readMetadata(arena: Allocator, t: *const flat.Table, id: u16, budget: *usize) SchemaError![]const KeyValue {
    const v = try t.vector(id, 4) orelse return &.{};
    try spend(budget, v.len);
    const all = try arena.alloc(KeyValue, v.len);
    for (all, 0..) |*m, i| {
        const kv = try v.table(i);
        m.* = .{ .key = try kv.string(0) orelse "", .value = try kv.string(1) orelse "" };
    }
    return all;
}

fn spend(budget: *usize, n: usize) error{InvalidMetadata}!void {
    if (n > budget.*) return error.InvalidMetadata;
    budget.* -= n;
}

fn readFields(arena: Allocator, t: *const flat.Table, id: u16, budget: *usize, depth: u8) SchemaError![]const Field {
    const v = try t.vector(id, 4) orelse return &.{};
    if (v.len == 0) return &.{};
    if (depth == depth_max) return error.InvalidSchema;
    try spend(budget, v.len);
    const all = try arena.alloc(Field, v.len);
    for (all, 0..) |*f, i| {
        const x = try v.table(i);
        f.* = .{
            .name = try x.string(0) orelse "",
            .nullable = try x.get(bool, 1, false),
            .type = undefined,
            .children = try readFields(arena, &x, 5, budget, depth + 1),
            .metadata = try readMetadata(arena, &x, 6, budget),
        };
        f.type = try readType(arena, &x, f.children, budget);
        if (try x.table(4)) |d| {
            if (try d.get(i16, 3, 0) != 0) return error.UnsupportedType;
            f.dictionary = .{ .id = try d.get(i64, 0, 0), .ordered = try d.get(bool, 2, false) };
            if (try d.table(1)) |index| f.dictionary.?.index = try readInt(&index);
        }
    }
    return all;
}

fn readInt(t: *const flat.Table) SchemaError!Int {
    const bits = try t.get(i32, 0, 0);
    return switch (bits) {
        8, 16, 32, 64 => .{ .bits = @intCast(bits), .signed = try t.get(bool, 1, false) },
        else => error.InvalidSchema,
    };
}

fn readUnit(t: *const flat.Table, default: i16) SchemaError!Unit {
    return switch (try t.get(i16, 0, default)) {
        0 => .seconds,
        1 => .millis,
        2 => .micros,
        3 => .nanos,
        else => error.InvalidSchema,
    };
}

fn readType(arena: Allocator, x: *const flat.Table, children: []const Field, budget: *usize) SchemaError!Type {
    const Tag = std.meta.Tag(Type);
    const id = try x.get(u8, 2, 0);
    if (id == 0) return error.InvalidSchema;
    const tag = std.enums.fromInt(Tag, id - 1) orelse return error.UnsupportedType;
    const t = try x.table(3) orelse return error.InvalidSchema;
    const wanted: ?usize = switch (tag) {
        .list, .large_list, .list_view, .large_list_view, .fixed_size_list, .map => 1,
        .run_end_encoded => 2,
        .@"struct", .@"union" => null,
        else => 0,
    };
    if (wanted != null and children.len != wanted) return error.InvalidSchema;
    switch (tag) {
        .int => return .{ .int = try readInt(&t) },
        .float => return .{ .float = switch (try t.get(i16, 0, 0)) {
            0 => .half,
            1 => .single,
            2 => .double,
            else => return error.InvalidSchema,
        } },
        .decimal => {
            const bits = try t.get(i32, 2, 128);
            const most: i32 = switch (bits) {
                32 => 9,
                64 => 18,
                128 => 38,
                256 => 76,
                else => return error.InvalidSchema,
            };
            const precision = try t.get(i32, 0, 0);
            if (precision < 1 or precision > most) return error.InvalidSchema;
            return .{ .decimal = .{ .precision = precision, .scale = try t.get(i32, 1, 0), .bytes = @intCast(@divExact(bits, 8)) } };
        },
        .date => return .{ .date = switch (try t.get(i16, 0, 1)) {
            0 => .day,
            1 => .milli,
            else => return error.InvalidSchema,
        } },
        .time => {
            const unit = try readUnit(&t, 1);
            const bits: u8 = if (unit == .seconds or unit == .millis) 32 else 64;
            if (try t.get(i32, 1, 32) != bits) return error.InvalidSchema;
            return .{ .time = .{ .unit = unit, .bits = bits } };
        },
        .timestamp => {
            const zone = try t.string(1);
            return .{ .timestamp = .{ .unit = try readUnit(&t, 0), .zone = if (zone != null and zone.?.len > 0) zone else null } };
        },
        .interval => return .{ .interval = switch (try t.get(i16, 0, 0)) {
            0 => .year_month,
            1 => .day_time,
            2 => .month_day_nano,
            else => return error.InvalidSchema,
        } },
        .duration => return .{ .duration = try readUnit(&t, 1) },
        .@"union" => {
            const dense = switch (try t.get(i16, 0, 0)) {
                0 => false,
                1 => true,
                else => return error.InvalidSchema,
            };
            if (children.len > 128) return error.InvalidSchema;
            const given = try t.vector(1, 4);
            if (given) |g| if (g.len != children.len) return error.InvalidSchema;
            try spend(budget, children.len);
            const ids = try arena.alloc(u7, children.len);
            var seen: u128 = 0;
            for (ids, 0..) |*to, i| {
                to.* = if (given) |g| std.math.cast(u7, g.get(i32, i, 0)) orelse return error.InvalidSchema else @intCast(i);
                if (seen >> to.* & 1 != 0) return error.InvalidSchema;
                seen |= @as(u128, 1) << to.*;
            }
            return .{ .@"union" = .{ .dense = dense, .ids = ids } };
        },
        inline .fixed_size_binary, .fixed_size_list => |same_tag| {
            const n = std.math.cast(u31, try t.get(i32, 0, 0)) orelse return error.InvalidSchema;
            return @unionInit(Type, @tagName(same_tag), n);
        },
        .map => {
            const pair = &children[0];
            if (pair.type != .@"struct" or pair.children.len != 2 or pair.dictionary != null) return error.InvalidSchema;
            return .{ .map = .{ .sorted = try t.get(bool, 0, false) } };
        },
        .run_end_encoded => {
            const ends = &children[0];
            if (ends.type != .int or !ends.type.int.signed or ends.type.int.bits == 8 or ends.dictionary != null) return error.InvalidSchema;
            return .run_end_encoded;
        },
        inline else => |simple| return @unionInit(Type, @tagName(simple), {}),
    }
}

pub fn bitmap(len: usize) usize {
    return len / 8 + @intFromBool(len % 8 != 0);
}

/// Numbers in buffers are little endian, at any alignment. The functions want an array that
/// `check` has found good, as all are that are read here. Only the indices into a dictionary
/// are not checked there: `lookup` does that.
pub const Array = struct {
    field: *const Field,
    /// The indices, if there is one. `data` has them.
    dictionary: ?*const Dictionary = null,
    len: usize,
    /// A bit for each value, the lowest first, 1 if it is not null. Empty if none is.
    validity: []const u8 = &.{},
    /// Values, the bytes of strings, views, or type ids.
    data: []const u8 = &.{},
    offsets: []const u8 = &.{},
    /// Of list views.
    sizes: []const u8 = &.{},
    /// What long views point into.
    buffers: []const []const u8 = &.{},
    children: []const Array = &.{},

    pub const Error = error{
        /// Lengths or offsets that do not fit each other or the buffers.
        InvalidArray,
    };

    /// Whether the buffers and children are what the type and `len` need. The children have to
    /// be good already. What is good here, `ipc.Writer` can write.
    pub fn check(a: *const Array) Error!void {
        const len = a.len;
        // So that no sum or product of a few of them with sizes of values overflows.
        if (len > std.math.maxInt(usize) >> 8) return error.InvalidArray;
        if (a.validity.len > 0 and a.validity.len < bitmap(len)) return error.InvalidArray;
        for (a.children) |*c| if ((c.dictionary == null) != (c.field.dictionary == null)) return error.InvalidArray;
        if (a.dictionary != null) {
            const d = a.field.dictionary orelse return error.InvalidArray;
            if (a.data.len < len * (d.index.bits / 8)) return error.InvalidArray;
            return;
        }
        const t = &a.field.type;
        if (a.validity.len > 0 and !t.layout().validity) return error.InvalidArray;
        if (a.children.len != a.field.children.len) return error.InvalidArray;
        for (a.children, a.field.children) |*c, *f| if (c.field != f and !c.field.same(f)) return error.InvalidArray;
        if (t.width()) |w| {
            const all = std.math.mul(usize, len, w) catch return error.InvalidArray;
            if (a.data.len < all) return error.InvalidArray;
        }
        switch (t.*) {
            .bool => if (a.data.len < bitmap(len)) return error.InvalidArray,
            .binary, .utf8, .large_binary, .large_utf8 => try a.ends(a.data.len),
            .list, .large_list, .map => try a.ends(a.children[0].len),
            .list_view, .large_list_view => {
                const w = t.offsetWidth().?;
                if (a.offsets.len < len * w or a.sizes.len < len * w) return error.InvalidArray;
                const end = a.children[0].len;
                for (0..len) |i| {
                    const r = a.range(i);
                    if (r.from > end or r.len > end - r.from) return error.InvalidArray;
                }
            },
            .fixed_size_list => |n| {
                const all = std.math.mul(usize, len, n) catch return error.InvalidArray;
                if (a.children[0].len < all) return error.InvalidArray;
            },
            .@"struct" => for (a.children) |*c| {
                if (c.len < len) return error.InvalidArray;
            },
            .binary_view, .utf8_view => for (0..len) |i| {
                if (a.isNull(i)) continue;
                const v = a.data[i * 16 ..][0..16];
                const n = std.mem.readInt(u32, v[0..4], .little);
                if (n <= 12) continue;
                const which = std.mem.readInt(u32, v[8..12], .little);
                const from = std.mem.readInt(u32, v[12..16], .little);
                if (which >= a.buffers.len) return error.InvalidArray;
                const b = a.buffers[which];
                if (from > b.len or n > b.len - from) return error.InvalidArray;
            },
            .@"union" => |*u| {
                if (u.dense and a.offsets.len < len * 4) return error.InvalidArray;
                var lens: [128]?usize = @splat(null);
                for (u.ids, a.children) |id, *c| lens[id] = c.len;
                for (a.data[0..len], 0..) |id, i| {
                    if (id >= lens.len) return error.InvalidArray;
                    const place = if (u.dense) at(a.offsets, 4, i) else i;
                    if (place >= lens[id] orelse return error.InvalidArray) return error.InvalidArray;
                }
            },
            .run_end_encoded => {
                const all = &a.children[0];
                if (all.len != a.children[1].len or all.validity.len > 0) return error.InvalidArray;
                var last: i128 = 0;
                for (0..all.len) |i| {
                    const end = all.integer(i);
                    if (end <= last) return error.InvalidArray;
                    last = end;
                }
                if (last < len) return error.InvalidArray;
            },
            else => {},
        }
    }

    /// Of things that lie one after the other: no offset is before the last one or behind `end`.
    /// There is one more of them than things, but without things there need not be any.
    fn ends(a: *const Array, end: usize) Error!void {
        if (a.len == 0) return;
        const w = a.field.type.offsetWidth().?;
        if (a.offsets.len < (a.len + 1) * w) return error.InvalidArray;
        if (!switch (w) {
            4 => rising(u32, a.offsets, a.len, end),
            else => rising(u64, a.offsets, a.len, end),
        }) return error.InvalidArray;
    }

    fn rising(comptime T: type, b: []const u8, len: usize, end: usize) bool {
        const all = std.mem.bytesAsSlice(T, b[0 .. (len + 1) * @sizeOf(T)]);
        var bad: usize = 0;
        for (all[0..len], all[1..]) |x, y| bad += @intFromBool(x > y);
        return bad == 0 and all[len] <= end;
    }

    /// Whether the array itself says so. That of a run, a member of a union or a value in a
    /// dictionary is not looked at.
    pub fn isNull(a: *const Array, i: usize) bool {
        std.debug.assert(i < a.len);
        if (a.dictionary == null and a.field.type == .null) return true;
        return a.validity.len > 0 and a.validity[i / 8] >> @intCast(i % 8) & 1 == 0;
    }

    /// The values of a type that has them one after the other.
    pub fn values(a: *const Array, comptime T: type) []align(1) const T {
        return std.mem.bytesAsSlice(T, a.data[0 .. a.len * @sizeOf(T)]);
    }

    pub fn boolean(a: *const Array, i: usize) bool {
        std.debug.assert(i < a.len);
        return a.data[i / 8] >> @intCast(i % 8) & 1 != 0;
    }

    fn at(b: []const u8, size: usize, i: usize) usize {
        return @intCast(if (size == 4) std.mem.readInt(u32, b[i * 4 ..][0..4], .little) else std.mem.readInt(u64, b[i * 8 ..][0..8], .little));
    }

    pub const Range = struct { from: usize, len: usize };

    /// Which elements of the child a list or map has, or which bytes of `data` a string.
    pub fn range(a: *const Array, i: usize) Range {
        std.debug.assert(i < a.len);
        if (a.field.type == .fixed_size_list) {
            const n: usize = a.field.type.fixed_size_list;
            return .{ .from = i * n, .len = n };
        }
        const w = a.field.type.offsetWidth().?;
        const from = at(a.offsets, w, i);
        if (a.sizes.len > 0) return .{ .from = from, .len = at(a.sizes, w, i) };
        return .{ .from = from, .len = at(a.offsets, w, i + 1) - from };
    }

    /// A string, or any value of a fixed size.
    pub fn bytes(a: *const Array, i: usize) []const u8 {
        std.debug.assert(i < a.len);
        switch (a.field.type) {
            .binary, .utf8, .large_binary, .large_utf8 => {
                const r = a.range(i);
                return a.data[r.from..][0..r.len];
            },
            .binary_view, .utf8_view => {
                const v = a.data[i * 16 ..][0..16];
                const n = std.mem.readInt(u32, v[0..4], .little);
                if (n <= 12) return v[4..][0..n];
                return a.buffers[std.mem.readInt(u32, v[8..12], .little)][std.mem.readInt(u32, v[12..16], .little)..][0..n];
            },
            else => |*t| {
                const n = t.width().?;
                return a.data[i * n ..][0..n];
            },
        }
    }

    pub const Place = struct { array: *const Array, index: usize };

    /// Where a value of a union is.
    pub fn member(a: *const Array, i: usize) Place {
        std.debug.assert(i < a.len);
        const u = a.field.type.@"union";
        const child = std.mem.findScalar(u7, u.ids, @intCast(a.data[i])).?;
        return .{ .array = &a.children[child], .index = if (u.dense) at(a.offsets, 4, i) else i };
    }

    /// Where a value of an array of runs is.
    pub fn run(a: *const Array, i: usize) Place {
        std.debug.assert(i < a.len);
        const stops = &a.children[0];
        var low: usize = 0;
        var high = stops.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (stops.integer(mid) > i) high = mid else low = mid + 1;
        }
        return .{ .array = &a.children[1], .index = low };
    }

    /// Any integer, or index into a dictionary.
    pub fn integer(a: *const Array, i: usize) i128 {
        std.debug.assert(i < a.len);
        const t = if (a.dictionary != null) a.field.dictionary.?.index else a.field.type.int;
        switch (t.signed) {
            inline else => |signed| switch (t.bits) {
                inline 8, 16, 32, 64 => |n| {
                    const T = switch (n) {
                        8 => if (signed) i8 else u8,
                        16 => if (signed) i16 else u16,
                        32 => if (signed) i32 else u32,
                        else => if (signed) i64 else u64,
                    };
                    return std.mem.readInt(T, a.data[i * @sizeOf(T) ..][0..@sizeOf(T)], .little);
                },
                else => unreachable,
            },
        }
    }

    /// The value in the dictionary that an index stands for.
    pub fn lookup(a: *const Array, i: usize) error{InvalidIndex}!Place {
        const n = std.math.cast(usize, a.integer(i)) orelse return error.InvalidIndex;
        return a.dictionary.?.get(n) orelse error.InvalidIndex;
    }
};

/// The values that indices stand for. A stream can add parts.
pub const Dictionary = struct {
    /// To be read. `add` takes another one.
    parts: std.ArrayList(Array) = .empty,
    /// How many values there are up to the end of each part.
    ends: std.ArrayList(usize) = .empty,
    /// Another one if other values have taken the place of these, not only been added.
    version: u32 = 0,

    pub fn deinit(d: *Dictionary, gpa: Allocator) void {
        d.parts.deinit(gpa);
        d.ends.deinit(gpa);
        d.* = undefined;
    }

    pub fn add(d: *Dictionary, gpa: Allocator, part: Array) (Array.Error || error{OutOfMemory})!void {
        const end = std.math.add(usize, d.len(), part.len) catch return error.InvalidArray;
        try d.ends.ensureUnusedCapacity(gpa, 1);
        try d.parts.append(gpa, part);
        try d.ends.append(gpa, end);
    }

    pub fn len(d: *const Dictionary) usize {
        return d.ends.getLastOrNull() orelse 0;
    }

    pub fn get(d: *const Dictionary, i: usize) ?Array.Place {
        if (i >= d.len()) return null;
        var low: usize = 0;
        var high = d.ends.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (d.ends.items[mid] > i) high = mid else low = mid + 1;
        }
        return .{ .array = &d.parts.items[low], .index = if (low == 0) i else i - d.ends.items[low - 1] };
    }
};

pub const Batch = struct {
    len: usize,
    columns: []const Array,
};

/// Finds indices that are not in their dictionaries, all that `Array.check` does not look at.
/// Each array is looked at once, however many rows see it, and each part of a dictionary once
/// for all batches of a stream. Like pyarrow, it wants good indices also where no row sees them.
pub const Checker = struct {
    gpa: Allocator,
    known: std.AutoHashMapUnmanaged(*const Dictionary, Known) = .empty,

    pub const Error = error{ InvalidIndex, OutOfMemory };

    /// How many values the indices in some arrays need of each dictionary.
    const Needs = std.AutoHashMapUnmanaged(*const Dictionary, usize);
    const Known = struct { version: u32, parts: usize = 0, needs: Needs = .empty };

    pub fn deinit(c: *Checker) void {
        var i = c.known.valueIterator();
        while (i.next()) |k| k.needs.deinit(c.gpa);
        c.known.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn check(c: *Checker, b: *const Batch) Checker.Error!void {
        var needs: Needs = .empty;
        defer needs.deinit(c.gpa);
        for (b.columns) |*a| try c.gather(a, &needs);
        try c.settle(needs);
    }

    fn settle(c: *Checker, needs: Needs) Checker.Error!void {
        var i = needs.iterator();
        while (i.next()) |n| {
            if (n.value_ptr.* > n.key_ptr.*.len()) return error.InvalidIndex;
            try c.dictionary(n.key_ptr.*);
        }
    }

    fn dictionary(c: *Checker, d: *const Dictionary) Checker.Error!void {
        const got = try c.known.getOrPut(c.gpa, d);
        const k = got.value_ptr;
        if (!got.found_existing) k.* = .{ .version = d.version };
        if (k.version != d.version) {
            k.version = d.version;
            k.parts = 0;
            k.needs.clearRetainingCapacity();
        }
        while (k.parts < d.parts.items.len) : (k.parts += 1) try c.gather(&d.parts.items[k.parts], &k.needs);
        // Dictionaries inside of this one can be others by now. `k` does not survive this.
        try c.settle(k.needs);
    }

    fn gather(c: *Checker, a: *const Array, needs: *Needs) Checker.Error!void {
        for (a.children) |*x| try c.gather(x, needs);
        const d = a.dictionary orelse return;
        var len: usize = 0;
        for (0..a.len) |i| {
            if (a.isNull(i)) continue;
            const n = std.math.cast(usize, a.integer(i)) orelse return error.InvalidIndex;
            if (n >= d.len()) return error.InvalidIndex;
            len = @max(len, n + 1);
        }
        const got = try needs.getOrPut(c.gpa, d);
        got.value_ptr.* = @max(len, if (got.found_existing) got.value_ptr.* else 0);
    }
};

pub const RowOptions = struct {
    /// How much one row may have: see `value.Effort`.
    row_max: usize = value.Effort.default,
};

pub const WriteError = value.Error || value.Effort.Error || error{InvalidIndex};

/// Row `i` as a JSON object, in the same way as `value.write`. Durations are numbers.
pub fn writeRow(w: *Io.Writer, b: *const Batch, i: usize, options: RowOptions) WriteError!void {
    var effort: value.Effort = .{ .left = options.row_max };
    try writeObject(w, b.columns, i, &effort);
}

/// Value `i` alone.
pub fn writeValue(w: *Io.Writer, a: *const Array, i: usize, options: RowOptions) WriteError!void {
    var effort: value.Effort = .{ .left = options.row_max };
    try write(w, a, i, &effort);
}

fn writeObject(w: *Io.Writer, all: []const Array, i: usize, effort: *value.Effort) WriteError!void {
    try w.writeByte('{');
    for (all, 0..) |*c, k| {
        if (k > 0) try w.writeByte(',');
        try effort.spend(c.field.name.len);
        try value.writeString(w, c.field.name);
        try w.writeByte(':');
        try write(w, c, i, effort);
    }
    try w.writeByte('}');
}

fn quoted(w: *Io.Writer, comptime f: anytype, args: anytype) WriteError!void {
    try w.writeByte('"');
    try @call(.auto, f, .{w} ++ args);
    try w.writeByte('"');
}

fn write(w: *Io.Writer, a: *const Array, i: usize, effort: *value.Effort) WriteError!void {
    try effort.spend(0);
    if (a.isNull(i)) return w.writeAll("null");
    if (a.dictionary != null) {
        const p = try a.lookup(i);
        return write(w, p.array, p.index, effort);
    }
    switch (a.field.type) {
        .null => unreachable,
        .int => try w.print("{d}", .{a.integer(i)}),
        .float => |p| switch (p) {
            .half => try value.writeFloat(w, a.values(f16)[i]),
            .single => try value.writeFloat(w, a.values(f32)[i]),
            .double => try value.writeFloat(w, a.values(f64)[i]),
        },
        .bool => try w.writeAll(if (a.boolean(i)) "true" else "false"),
        .utf8, .large_utf8, .utf8_view => {
            const b = a.bytes(i);
            try effort.spend(b.len);
            try value.writeString(w, b);
        },
        .binary, .large_binary, .binary_view, .fixed_size_binary => {
            const b = a.bytes(i);
            try effort.spend(b.len);
            if (b.len == 16) {
                // The name is looked for in all of the metadata, for each value.
                try effort.spend(64 * a.field.metadata.len);
                if (std.mem.eql(u8, a.field.extension() orelse "", "arrow.uuid")) return value.writeUuid(w, b[0..16]);
            }
            try quoted(w, base64, .{b});
        },
        .decimal => |d| {
            var b: [32]u8 = undefined;
            @memcpy(b[0..d.bytes], a.bytes(i));
            std.mem.reverse(u8, b[0..d.bytes]);
            try value.writeDecimal(w, b[0..d.bytes], d.scale);
        },
        .date => |d| try quoted(w, value.writeDate, .{switch (d) {
            .day => a.values(i32)[i],
            .milli => @divFloor(a.values(i64)[i], std.time.ms_per_day),
        }}),
        .time => |t| {
            const v: i64 = if (t.bits == 32) a.values(i32)[i] else a.values(i64)[i];
            // Not a time of the day.
            if (v < 0 or v >= 86400 * value.perSecond(t.unit)) return w.print("{d}", .{v});
            try quoted(w, value.writeClock, .{ @as(u64, @intCast(v)), t.unit });
        },
        .timestamp => |t| try quoted(w, value.writeTimestamp, .{ a.values(i64)[i], t.unit, t.zone != null }),
        .duration => try w.print("{d}", .{a.values(i64)[i]}),
        .interval => |k| {
            const b = a.bytes(i);
            const first = std.mem.readInt(i32, b[0..4], .little);
            switch (k) {
                .year_month => try w.print("{{\"months\":{d}}}", .{first}),
                .day_time => try w.print("{{\"days\":{d},\"milliseconds\":{d}}}", .{ first, std.mem.readInt(i32, b[4..8], .little) }),
                .month_day_nano => try w.print("{{\"months\":{d},\"days\":{d},\"nanoseconds\":{d}}}", .{ first, std.mem.readInt(i32, b[4..8], .little), std.mem.readInt(i64, b[8..16], .little) }),
            }
        },
        .list, .large_list, .list_view, .large_list_view, .fixed_size_list => {
            const r = a.range(i);
            try w.writeByte('[');
            for (r.from..r.from + r.len) |k| {
                if (k > r.from) try w.writeByte(',');
                try write(w, &a.children[0], k, effort);
            }
            try w.writeByte(']');
        },
        .map => {
            const r = a.range(i);
            const pairs = &a.children[0];
            try w.writeByte('[');
            for (r.from..r.from + r.len) |k| {
                if (k > r.from) try w.writeByte(',');
                try w.writeAll("{\"key\":");
                try write(w, &pairs.children[0], k, effort);
                try w.writeAll(",\"value\":");
                try write(w, &pairs.children[1], k, effort);
                try w.writeByte('}');
            }
            try w.writeByte(']');
        },
        .@"struct" => try writeObject(w, a.children, i, effort),
        .@"union" => {
            const p = a.member(i);
            try write(w, p.array, p.index, effort);
        },
        .run_end_encoded => {
            const p = a.run(i);
            try write(w, p.array, p.index, effort);
        },
    }
}

fn base64(w: *Io.Writer, b: []const u8) Io.Writer.Error!void {
    try std.base64.standard.Encoder.encodeWriter(w, b);
}

test "fields that share their bytes, and a dictionary of an unknown kind" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 1, 5000 }, [_]?SchemaError{ error.UnsupportedType, error.InvalidMetadata }) |n, want| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var b: flat.Builder = try .init(arena.allocator());
        const s = try b.table(2, .{ .none, .ref });
        try b.refer(0, s.at);
        const v = try b.vector(s.fields[1], n, 4, 4);
        const f = try b.table(5, .{ .none, .none, .{ .i8 = @as(i8, @intFromEnum(Type.bool)) + 1 }, .ref, if (n == 1) .ref else .none });
        for (0..n) |i| try b.refer(v + 4 * i, f.at);
        try b.refer(f.fields[3], (try b.table(1, .{.none})).at);
        if (n == 1) try b.refer(f.fields[4], (try b.table(4, .{ .none, .none, .none, .{ .i16 = 1 } })).at);
        const t: flat.Table = try .root(b.out.items);
        try std.testing.expectError(want.?, readSchema(arena.allocator(), &t));
    }
}

test "a union that does not say what stands for its members" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 128, 129 }) |n| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var b: flat.Builder = try .init(arena.allocator());
        const s = try b.table(2, .{ .none, .ref });
        try b.refer(0, s.at);
        const v = try b.vector(s.fields[1], 1, 4, 4);
        const u = try b.table(6, .{ .none, .none, .{ .i8 = @as(i8, @intFromEnum(Type.@"union")) + 1 }, .ref, .none, .ref });
        try b.refer(v, u.at);
        try b.refer(u.fields[3], (try b.table(1, .{.{ .i16 = 1 }})).at);
        const members = try b.vector(u.fields[5], n, 4, 4);
        for (0..n) |i| {
            const f = try b.table(4, .{ .none, .none, .{ .i8 = @as(i8, @intFromEnum(Type.bool)) + 1 }, .ref });
            try b.refer(members + 4 * i, f.at);
            try b.refer(f.fields[3], (try b.table(1, .{.none})).at);
        }
        const t: flat.Table = try .root(b.out.items);
        const got = readSchema(arena.allocator(), &t);
        if (n == 128) {
            const schema, _ = try got;
            try std.testing.expectEqual(127, schema.fields[0].type.@"union".ids[127]);
        } else try std.testing.expectError(error.InvalidSchema, got);
    }
}
