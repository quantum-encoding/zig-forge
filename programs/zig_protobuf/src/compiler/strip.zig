//! Options as protoc gives them out. Those with `retention = RETENTION_SOURCE` are for the
//! compiler alone and left out.

const std = @import("std");
const wire = @import("../wire.zig");
const binary = @import("../binary.zig");
const link = @import("link.zig");
const pb = @import("../google/protobuf/descriptor.pb.zig");

const Error = link.Error;
const Linker = link.Linker;
const mut = link.mut;

pub fn file(l: *Linker, original: *const pb.FileDescriptorProto) Error!pb.FileDescriptorProto {
    var f = original.*;
    try one(l, &f.options, "FileOptions");
    f.message_type = try messages(l, f.message_type);
    f.enum_type = try enums(l, f.enum_type);
    f.extension = try fields(l, f.extension);
    const services = try l.arena.dupe(pb.ServiceDescriptorProto, f.service);
    for (services) |*s| {
        try one(l, &s.options, "ServiceOptions");
        s.method = try l.arena.dupe(pb.MethodDescriptorProto, s.method);
        for (mut(s.method)) |*m| try one(l, &m.options, "MethodOptions");
    }
    f.service = services;
    return f;
}

fn messages(l: *Linker, from: []const pb.DescriptorProto) Error![]pb.DescriptorProto {
    const out = try l.arena.dupe(pb.DescriptorProto, from);
    for (out) |*m| {
        try one(l, &m.options, "MessageOptions");
        m.field = try fields(l, m.field);
        m.extension = try fields(l, m.extension);
        m.enum_type = try enums(l, m.enum_type);
        m.nested_type = try messages(l, m.nested_type);
        m.oneof_decl = try l.arena.dupe(pb.OneofDescriptorProto, m.oneof_decl);
        for (mut(m.oneof_decl)) |*o| try one(l, &o.options, "OneofOptions");
        m.extension_range = try l.arena.dupe(pb.DescriptorProto.ExtensionRange, m.extension_range);
        for (mut(m.extension_range)) |*r| try one(l, &r.options, "ExtensionRangeOptions");
    }
    return out;
}

fn fields(l: *Linker, from: []const pb.FieldDescriptorProto) Error![]pb.FieldDescriptorProto {
    const out = try l.arena.dupe(pb.FieldDescriptorProto, from);
    for (out) |*x| try one(l, &x.options, "FieldOptions");
    return out;
}

fn enums(l: *Linker, from: []const pb.EnumDescriptorProto) Error![]pb.EnumDescriptorProto {
    const out = try l.arena.dupe(pb.EnumDescriptorProto, from);
    for (out) |*e| {
        try one(l, &e.options, "EnumOptions");
        e.value = try l.arena.dupe(pb.EnumValueDescriptorProto, e.value);
        for (mut(e.value)) |*v| try one(l, &v.options, "EnumValueOptions");
    }
    return out;
}

fn one(l: *Linker, slot: anytype, comptime type_name: []const u8) Error!void {
    const T = @typeInfo(@typeInfo(@TypeOf(slot.*)).optional.child).pointer.child;
    const o = slot.* orelse return;
    const bytes = binary.encodeAlloc(l.arena, o.*) catch |err| return broken(l, err);
    const out = normal(l, ".google.protobuf." ++ type_name, bytes, 0) catch |err| return broken(l, err);
    if (std.mem.eql(u8, out, bytes)) return;
    if (T == pb.ExtensionRangeOptions and out.len == 0) {
        slot.* = null; // protoc keeps the others, empty
        return;
    }
    const typed = try l.arena.create(T);
    typed.* = binary.decode(T, l.arena, out, .{ .max_memory = std.math.maxInt(usize) }) catch |err| return broken(l, err);
    slot.* = typed;
}

fn broken(l: *Linker, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => l.fail("options cannot be encoded: {s}", .{@errorName(err)}),
    };
}

const Item = struct {
    number: u32,
    field: ?*const pb.FieldDescriptorProto,
    /// Its values are in one packed range.
    is_packed: bool = false,
    /// Whole, with its tag; of a message or a packed range, only what is in it.
    bytes: std.ArrayList(u8) = .empty,

    fn before(_: void, a: Item, b: Item) bool {
        // What has no descriptor comes last, in the order it was in.
        if (a.field == null or b.field == null) return a.field != null and b.field == null;
        return a.number < b.number;
    }
};

/// As protoc does when it strips: the parts of one message together, in order of field number.
fn normal(l: *Linker, type_name: []const u8, bytes: []const u8, depth: usize) ![]const u8 {
    if (depth >= 100) return error.TooDeep;
    const m = l.message(type_name);
    var items: std.ArrayList(Item) = .empty;
    var in: wire.Cursor = .{ .buf = bytes };
    while (!in.atEnd()) {
        const start = in.pos;
        const tag = try in.tag();
        const after = in.pos;
        try in.skip(tag, 100);
        const x: ?*const pb.FieldDescriptorProto = for (m.field) |*x| {
            if (x.number.? == tag.number) break x;
        } else l.extensions.get(try std.fmt.allocPrint(l.arena, "{s} {d}", .{ type_name, tag.number }));
        if (x) |f| if (f.options) |o| if (o.retention == .RETENTION_SOURCE) continue;
        const deep = x != null and (x.?.type == .TYPE_MESSAGE or x.?.type == .TYPE_GROUP) and (tag.wire == .len or tag.wire == .sgroup);
        const is_packed = !deep and tag.wire == .len and x != null and x.?.type != .TYPE_STRING and x.?.type != .TYPE_BYTES;
        const body = if (!deep and !is_packed) bytes[start..in.pos] else if (tag.wire == .sgroup) bytes[after .. in.pos - wire.tagLen(tag.number)] else blk: {
            var c: wire.Cursor = .{ .buf = bytes, .pos = after };
            break :blk try c.range();
        };
        const item = for (items.items) |*i| {
            if (i.number == tag.number and (i.is_packed and is_packed or (deep and x.?.label != .LABEL_REPEATED))) break i;
        } else blk: {
            try items.append(l.arena, .{ .number = tag.number, .field = x, .is_packed = is_packed });
            break :blk &items.items[items.items.len - 1];
        };
        try item.bytes.appendSlice(l.arena, body);
    }
    std.sort.block(Item, items.items, {}, Item.before);
    var out: std.ArrayList(u8) = .empty;
    for (items.items) |i| {
        const x = i.field;
        if (i.is_packed) {
            try varint(l, &out, wire.tagValue(i.number, .len));
            try varint(l, &out, i.bytes.items.len);
        }
        if (x == null or (x.?.type != .TYPE_MESSAGE and x.?.type != .TYPE_GROUP)) {
            try out.appendSlice(l.arena, i.bytes.items);
            continue;
        }
        const body = try normal(l, x.?.type_name.?, i.bytes.items, depth + 1);
        const group = l.isDelimited(x.?);
        try varint(l, &out, wire.tagValue(i.number, if (group) .sgroup else .len));
        if (!group) try varint(l, &out, body.len);
        try out.appendSlice(l.arena, body);
        if (group) try varint(l, &out, wire.tagValue(i.number, .egroup));
    }
    return out.items;
}

fn varint(l: *Linker, out: *std.ArrayList(u8), v: u64) !void {
    wire.putVarint(try out.addManyAsSlice(l.arena, wire.varintLen(v)), v);
}
