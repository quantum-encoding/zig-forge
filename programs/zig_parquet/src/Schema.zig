//! The tree of a file's columns, with the levels that the format derives from it.

const std = @import("std");
const format = @import("format.zig");
const Schema = @This();

pub const Error = error{ InvalidSchema, OutOfMemory };

/// Groups within groups, at most. Levels are therefore below 128.
pub const depth_max = 100;

/// Depth first; the root is the first. The children of node `i` begin at `i + 1`, and the
/// next sibling of any node is at its `end`.
nodes: []const Node,
/// The nodes that are columns.
leaves: []const u32,

pub const Node = struct {
    name: []const u8,
    repetition: format.Repetition,
    /// None for a group.
    type: ?format.Type,
    /// Bytes of a FIXED_LEN_BYTE_ARRAY.
    length: u31,
    logical: Logical,
    field_id: ?i32,
    parent: u32,
    end: u32,
    /// Columns before this node, and before `end`.
    first_leaf: u32,
    end_leaf: u32,
    /// The definition level from which on this node is there, and its repetition level.
    def: u8,
    rep: u8,
};

pub const Unit = enum { seconds, millis, micros, nanos };
/// `utc` is false for the time of a place that is not told.
pub const Time = struct { utc: bool, unit: Unit };

/// What the values mean. An annotation that does not fit the physical type is left out.
pub const Logical = union(enum) {
    none,
    string,
    @"enum",
    json,
    bson,
    uuid,
    float16,
    /// Months, days and milliseconds.
    interval,
    date,
    null,
    file,
    map,
    list,
    decimal: struct { precision: u31, scale: u31 },
    time: Time,
    timestamp: Time,
    int: struct { bits: u7, signed: bool },
    variant,
    geometry: ?[]const u8,
    geography: struct { crs: ?[]const u8, algorithm: format.EdgeInterpolation },
    /// How many elements each vector has.
    finite_vector: u31,
};

pub fn init(arena: std.mem.Allocator, elements: []const format.SchemaElement) Error!Schema {
    if (elements.len == 0 or elements.len > std.math.maxInt(u32)) return error.InvalidSchema;
    const nodes = try arena.alloc(Node, elements.len);
    var leaves: std.ArrayList(u32) = .empty;
    // The groups that are open, and how many children each still waits for.
    var open: [depth_max + 1]struct { node: u32, left: u32 } = undefined;
    var depth: usize = 0;
    for (elements, nodes, 0..) |*e, *n, i| {
        const root = i == 0;
        if (!root) {
            if (depth == 0) return error.InvalidSchema;
            open[depth - 1].left -= 1;
        }
        const parent: ?*const Node = if (root) null else &nodes[open[depth - 1].node];
        const members = e.num_children orelse 0;
        if (members < 0) return error.InvalidSchema;
        const group = root or members > 0;
        if (group and e.type != null and !root) return error.InvalidSchema;
        const repetition: format.Repetition = if (root) .required else e.repetition orelse return error.InvalidSchema;
        n.* = .{
            .name = e.name,
            .repetition = repetition,
            .type = if (group) null else e.type orelse return error.InvalidSchema,
            .length = 0,
            .logical = .none,
            .field_id = e.field_id,
            .parent = if (root) 0 else open[depth - 1].node,
            .end = @intCast(i + 1),
            .first_leaf = @intCast(leaves.items.len),
            .end_leaf = @intCast(leaves.items.len),
            .def = if (parent) |p| p.def else 0,
            .rep = if (parent) |p| p.rep else 0,
        };
        switch (repetition) {
            .required => {},
            .optional => n.def += 1,
            .repeated => {
                n.def += 1;
                n.rep += 1;
            },
            _ => return error.InvalidSchema,
        }
        if (n.type) |t| switch (t) {
            .fixed_len_byte_array => {
                const length = e.type_length orelse return error.InvalidSchema;
                if (length <= 0) return error.InvalidSchema;
                n.length = @intCast(length);
            },
            _ => return error.InvalidSchema,
            else => {},
        };
        n.logical = logical(e, n);
        if (group and members > 0) {
            if (depth == open.len) return error.InvalidSchema;
            open[depth] = .{ .node = @intCast(i), .left = @intCast(members) };
            depth += 1;
            continue;
        }
        if (!group) {
            try leaves.append(arena, @intCast(i));
            n.end_leaf += 1;
        }
        while (depth > 0 and open[depth - 1].left == 0) : (depth -= 1) {
            const done = &nodes[open[depth - 1].node];
            done.end = @intCast(i + 1);
            done.end_leaf = @intCast(leaves.items.len);
        }
    }
    if (depth != 0) return error.InvalidSchema;
    return .{ .nodes = nodes, .leaves = try leaves.toOwnedSlice(arena) };
}

fn logical(e: *const format.SchemaElement, n: *const Node) Logical {
    const l: Logical = if (e.logical_type) |l| switch (l) {
        .string => .string,
        .map => .map,
        .list => .list,
        .@"enum" => .@"enum",
        .decimal => |d| decimal(d.precision, d.scale),
        .date => .date,
        .time => |t| if (unit(t.unit)) |u| .{ .time = .{ .utc = t.utc, .unit = u } } else .none,
        .timestamp => |t| if (unit(t.unit)) |u| .{ .timestamp = .{ .utc = t.utc, .unit = u } } else .none,
        .integer => |x| switch (x.bits) {
            8, 16, 32, 64 => .{ .int = .{ .bits = @intCast(x.bits), .signed = x.signed } },
            else => .none,
        },
        .null => .null,
        .json => .json,
        .bson => .bson,
        .uuid => .uuid,
        .float16 => .float16,
        .variant => .variant,
        .geometry => |g| .{ .geometry = g.crs },
        .geography => |g| .{ .geography = .{ .crs = g.crs, .algorithm = g.algorithm orelse .spherical } },
        .file => .file,
        .finite_vector => |v| if (v.num_elements > 0) .{ .finite_vector = @intCast(v.num_elements) } else .none,
        .unknown => .none,
    } else if (e.converted_type) |c| switch (c) {
        .utf8 => .string,
        .map, .map_key_value => .map,
        .list => .list,
        .@"enum" => .@"enum",
        .decimal => decimal(e.precision orelse 0, e.scale orelse 0),
        .date => .date,
        .time_millis => .{ .time = .{ .utc = true, .unit = .millis } },
        .time_micros => .{ .time = .{ .utc = true, .unit = .micros } },
        .timestamp_millis => .{ .timestamp = .{ .utc = true, .unit = .millis } },
        .timestamp_micros => .{ .timestamp = .{ .utc = true, .unit = .micros } },
        .uint_8 => .{ .int = .{ .bits = 8, .signed = false } },
        .uint_16 => .{ .int = .{ .bits = 16, .signed = false } },
        .uint_32 => .{ .int = .{ .bits = 32, .signed = false } },
        .uint_64 => .{ .int = .{ .bits = 64, .signed = false } },
        .int_8 => .{ .int = .{ .bits = 8, .signed = true } },
        .int_16 => .{ .int = .{ .bits = 16, .signed = true } },
        .int_32 => .{ .int = .{ .bits = 32, .signed = true } },
        .int_64 => .{ .int = .{ .bits = 64, .signed = true } },
        .json => .json,
        .bson => .bson,
        .interval => .interval,
        _ => .none,
    } else .none;
    return if (fits(l, n)) l else .none;
}

fn unit(u: format.TimeUnit) ?Unit {
    return switch (u) {
        .millis => .millis,
        .micros => .micros,
        .nanos => .nanos,
        .unknown => null,
    };
}

fn decimal(precision: i32, scale: i32) Logical {
    if (precision <= 0 or scale < 0 or scale > precision) return .none;
    return .{ .decimal = .{ .precision = @intCast(precision), .scale = @intCast(scale) } };
}

fn fits(l: Logical, n: *const Node) bool {
    const t = n.type orelse return switch (l) {
        .none, .map, .list, .variant, .file, .finite_vector => true,
        else => false,
    };
    return switch (l) {
        .none, .null => true,
        .string, .@"enum", .json, .bson, .geometry, .geography => t == .byte_array,
        .uuid => t == .fixed_len_byte_array and n.length == 16,
        .float16 => t == .fixed_len_byte_array and n.length == 2,
        .interval => t == .fixed_len_byte_array and n.length == 12,
        .date => t == .int32,
        .decimal => |d| switch (t) {
            .int32 => d.precision <= 9,
            .int64 => d.precision <= 18,
            .byte_array => true,
            .fixed_len_byte_array => d.precision <= digits(n.length),
            else => false,
        },
        .time => |x| t == if (x.unit == .millis) format.Type.int32 else .int64,
        .timestamp => t == .int64 or t == .fixed_len_byte_array and n.length == 12,
        .int => |x| t == if (x.bits == 64) format.Type.int64 else .int32,
        .map, .list, .variant, .file, .finite_vector => false,
    };
}

/// Decimal digits that every number of so many bytes with a sign can have.
fn digits(length: u31) u64 {
    // log10(2), a little less than it is, which matters to no length that occurs.
    return (@as(u64, length) * 8 - 1) * 30102999566398 / 100000000000000;
}

/// The children of a group: `while (it.next()) |index|`.
pub const Children = struct {
    schema: *const Schema,
    at: u32,
    end: u32,
    pub fn next(c: *Children) ?u32 {
        if (c.at >= c.end) return null;
        defer c.at = c.schema.nodes[c.at].end;
        return c.at;
    }
};

pub fn children(s: *const Schema, node: u32) Children {
    return .{ .schema = s, .at = node + 1, .end = s.nodes[node].end };
}

/// The only child of a node.
fn single(s: *const Schema, node: u32) ?u32 {
    if (s.nodes[node].end == node + 1 or s.nodes[node + 1].end != s.nodes[node].end) return null;
    return node + 1;
}

/// What a group is to those who read it.
pub const Shape = union(enum) {
    leaf,
    @"struct",
    /// `repeated` is the node that repeats. It is the element itself if `element` is the
    /// same.
    list: struct { repeated: u32, element: u32 },
    /// The value is missing in a map that has only keys.
    map: struct { repeated: u32, key: u32, value: ?u32 },
};

/// The rules of LogicalTypes.md, with those for older files. Whether `node` repeats
/// without an annotation is for the caller to look at first.
pub fn shape(s: *const Schema, node: u32) Shape {
    const n = &s.nodes[node];
    if (n.type != null) return .leaf;
    switch (n.logical) {
        .list, .finite_vector => {
            const r = s.single(node) orelse return .@"struct";
            const rn = &s.nodes[r];
            if (rn.repetition != .repeated) return .@"struct";
            const whole: Shape = .{ .list = .{ .repeated = r, .element = r } };
            if (rn.type != null) return whole;
            const e = s.single(r) orelse return whole;
            if (s.nodes[e].repetition == .repeated) return whole;
            if (std.mem.eql(u8, rn.name, "array")) return whole;
            if (std.mem.endsWith(u8, rn.name, "_tuple") and std.mem.eql(u8, rn.name[0 .. rn.name.len - 6], n.name)) return whole;
            return .{ .list = .{ .repeated = r, .element = e } };
        },
        .map => {
            const r = s.single(node) orelse return .@"struct";
            if (s.nodes[r].repetition != .repeated or s.nodes[r].type != null) return .@"struct";
            var it = s.children(r);
            const key = it.next() orelse return .@"struct";
            const value = it.next();
            if (it.next() != null or s.nodes[key].repetition == .repeated) return .@"struct";
            return .{ .map = .{ .repeated = r, .key = key, .value = value } };
        },
        else => return .@"struct",
    }
}

/// The column or group with this path, its names joined by dots.
pub fn findNode(s: *const Schema, path: []const u8) ?u32 {
    for (1..s.nodes.len) |i| if (s.matches(@intCast(i), path)) return @intCast(i);
    return null;
}

fn matches(s: *const Schema, node: u32, path: []const u8) bool {
    var rest = path;
    var at = node;
    while (true) {
        const n = &s.nodes[at];
        if (!std.mem.endsWith(u8, rest, n.name)) return false;
        rest = rest[0 .. rest.len - n.name.len];
        at = n.parent;
        if (at == 0) return rest.len == 0;
        if (rest.len == 0 or rest[rest.len - 1] != '.') return false;
        rest = rest[0 .. rest.len - 1];
    }
}

/// Write the path of a node, its names joined by dots.
pub fn writePath(s: *const Schema, node: u32, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var names: [depth_max + 1]u32 = undefined;
    var n: usize = 0;
    var at = node;
    while (at != 0) : (at = s.nodes[at].parent) {
        names[n] = at;
        n += 1;
    }
    while (n > 0) {
        n -= 1;
        try w.writeAll(s.nodes[names[n]].name);
        if (n > 0) try w.writeByte('.');
    }
}

test digits {
    // Of LogicalTypes.md: floor(log10(2^(8n - 1) - 1)).
    for ([_]u64{ 2, 4, 6, 9, 11, 14, 16, 18, 21, 23, 26, 28, 31, 33, 35, 38 }, 1..) |want, n| try std.testing.expectEqual(want, digits(@intCast(n)));
}

const Of = struct { name: []const u8, repetition: format.Repetition = .optional, type: ?format.Type = null, children: ?i32 = null, converted: ?format.ConvertedType = null, logical: ?format.LogicalType = null, length: ?i32 = null };

fn testInit(arena: std.mem.Allocator, of: []const Of) !Schema {
    const all = try arena.alloc(format.SchemaElement, of.len);
    for (all, of) |*e, o| e.* = .{ .type = o.type, .type_length = o.length, .repetition = o.repetition, .name = o.name, .num_children = o.children, .converted_type = o.converted, .scale = null, .precision = null, .field_id = null, .logical_type = o.logical };
    return .init(arena, all);
}

test "the examples of lists and maps in LogicalTypes.md" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root: Of = .{ .name = "m", .children = 1 };
    const list: Of = .{ .name = "my_list", .children = 1, .converted = .list };
    const str: Of = .{ .name = "str", .repetition = .required, .type = .byte_array, .converted = .utf8 };
    const num: Of = .{ .name = "num", .repetition = .required, .type = .int32 };
    // Node 2 repeats; which one is the element?
    const lists = .{
        // List<String> of three levels, and the same with another name.
        .{ 3, &[_]Of{ root, list, .{ .name = "list", .repetition = .repeated, .children = 1 }, str } },
        .{ 3, &[_]Of{ root, list, .{ .name = "element", .repetition = .repeated, .children = 1 }, str } },
        // The rules 1 to 5 for older files, 4 twice.
        .{ 2, &[_]Of{ root, list, .{ .name = "element", .repetition = .repeated, .type = .int32 } } },
        .{ 2, &[_]Of{ root, list, .{ .name = "element", .repetition = .repeated, .children = 2 }, str, num } },
        .{ 2, &[_]Of{ root, list, .{ .name = "array", .repetition = .repeated, .children = 1, .converted = .list }, .{ .name = "array", .repetition = .repeated, .type = .int32 } } },
        .{ 2, &[_]Of{ root, list, .{ .name = "other", .repetition = .repeated, .children = 1, .converted = .list }, .{ .name = "x", .repetition = .repeated, .type = .int32 } } },
        .{ 2, &[_]Of{ root, list, .{ .name = "array", .repetition = .repeated, .children = 1 }, str } },
        .{ 2, &[_]Of{ root, list, .{ .name = "my_list_tuple", .repetition = .repeated, .children = 1 }, str } },
        .{ 3, &[_]Of{ root, list, .{ .name = "your_list_tuple", .repetition = .repeated, .children = 1 }, str } },
        .{ 3, &[_]Of{ root, list, .{ .name = "element", .repetition = .repeated, .children = 1 }, .{ .name = "str", .type = .byte_array } } },
    };
    inline for (lists) |x| {
        const s = try testInit(a, x[1]);
        try std.testing.expectEqual(Shape{ .list = .{ .repeated = 2, .element = x[0] } }, s.shape(1));
        // The list may be missing, and may be empty.
        try std.testing.expectEqual(1, s.nodes[1].def);
        try std.testing.expectEqual(2, s.nodes[2].def);
        try std.testing.expectEqual(1, s.nodes[2].rep);
    }
    // Map<String, Integer>, as MAP and as MAP_KEY_VALUE.
    for ([_]format.ConvertedType{ .map, .map_key_value }) |c| {
        const s = try testInit(a, &.{ root, .{ .name = "my_map", .children = 1, .converted = c }, .{ .name = "map", .repetition = .repeated, .children = 2 }, str, num });
        try std.testing.expectEqual(Shape{ .map = .{ .repeated = 2, .key = 3, .value = 4 } }, s.shape(1));
        try std.testing.expectEqual(4, s.findNode("my_map.map.num"));
        try std.testing.expectEqual(null, s.findNode("map.num"));
    }
    // What only says that it is a list or a map.
    inline for (.{
        &[_]Of{ root, .{ .name = "l", .children = 2, .converted = .list }, str, num },
        &[_]Of{ root, .{ .name = "l", .children = 1, .converted = .list }, str },
        &[_]Of{ root, .{ .name = "m", .children = 1, .converted = .map }, .{ .name = "map", .children = 2 }, str, num },
        &[_]Of{ root, .{ .name = "m", .children = 1, .converted = .map }, .{ .name = "map", .repetition = .repeated, .children = 3 }, str, num, num },
    }) |x| try std.testing.expectEqual(Shape.@"struct", (try testInit(a, x)).shape(1));
}

test "what is no schema" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root: Of = .{ .name = "m", .children = 1 };
    const num: Of = .{ .name = "num", .type = .int32 };
    const all = .{
        &[_]Of{},
        &[_]Of{ root, .{ .name = "g", .type = .int32, .children = 1 }, num },
        &[_]Of{ root, .{ .name = "g", .children = -1 } },
        &[_]Of{ root, .{ .name = "g" } },
        &[_]Of{ root, .{ .name = "g", .children = 0 } },
        &[_]Of{ root, num, num },
        &[_]Of{ root, .{ .name = "g", .children = 2 }, num },
        &[_]Of{ root, .{ .name = "f", .type = .fixed_len_byte_array } },
        &[_]Of{ root, .{ .name = "f", .type = .fixed_len_byte_array, .length = 0 } },
        &[_]Of{ root, .{ .name = "f", .type = @enumFromInt(8) } },
        &[_]Of{ root, .{ .name = "f", .type = .int32, .repetition = @enumFromInt(3) } },
    };
    inline for (all) |x| try std.testing.expectError(error.InvalidSchema, testInit(a, x));
    // Groups in groups: the root, the most that there may be, and a column.
    var deep: [depth_max + 3]Of = @splat(.{ .name = "g", .children = 1, .repetition = .repeated });
    deep[depth_max + 1] = num;
    const s = try testInit(a, deep[0 .. depth_max + 2]);
    try std.testing.expectEqual(depth_max + 1, s.nodes[depth_max + 1].def);
    deep[depth_max + 1] = deep[0];
    deep[depth_max + 2] = num;
    try std.testing.expectError(error.InvalidSchema, testInit(a, &deep));
}

test "annotations that do not fit their type are left out" {
    const T = struct { format.Type, i32, format.LogicalType, bool };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]T{
        .{ .int32, 0, .uuid, false },
        .{ .fixed_len_byte_array, 16, .uuid, true },
        .{ .fixed_len_byte_array, 15, .uuid, false },
        .{ .fixed_len_byte_array, 3, .float16, false },
        .{ .int64, 0, .date, false },
        .{ .int32, 0, .string, false },
        .{ .int32, 0, .{ .decimal = .{ .precision = 9, .scale = 2 } }, true },
        .{ .int32, 0, .{ .decimal = .{ .precision = 10, .scale = 2 } }, false },
        .{ .int64, 0, .{ .decimal = .{ .precision = 19, .scale = 2 } }, false },
        .{ .fixed_len_byte_array, 16, .{ .decimal = .{ .precision = 38, .scale = 38 } }, true },
        .{ .fixed_len_byte_array, 16, .{ .decimal = .{ .precision = 39, .scale = 2 } }, false },
        .{ .byte_array, 0, .{ .decimal = .{ .precision = 5, .scale = 6 } }, false },
        .{ .int64, 0, .{ .time = .{ .utc = true, .unit = .millis } }, false },
        .{ .int32, 0, .{ .time = .{ .utc = true, .unit = .nanos } }, false },
        .{ .fixed_len_byte_array, 12, .{ .timestamp = .{ .utc = true, .unit = .nanos } }, true },
        .{ .int32, 0, .{ .timestamp = .{ .utc = true, .unit = .millis } }, false },
        .{ .int64, 0, .{ .integer = .{ .bits = 32, .signed = true } }, false },
        .{ .int32, 0, .{ .integer = .{ .bits = 24, .signed = true } }, false },
        .{ .int32, 0, .list, false },
    }) |x| {
        const s = try testInit(arena.allocator(), &.{ .{ .name = "m", .children = 1 }, .{ .name = "x", .type = x[0], .length = x[1], .logical = x[2] } });
        try std.testing.expectEqual(x[3], s.nodes[1].logical != .none);
    }
}
