//! The rules of the language that are left once names and options have their meaning.

const std = @import("std");
const link = @import("link.zig");
const parser = @import("parser.zig");
const pb = @import("../google/protobuf/descriptor.pb.zig");

const Error = link.Error;
const Linker = link.Linker;
const File = link.File;
const Field = pb.FieldDescriptorProto;
const mut = link.mut;

pub fn file(l: *Linker, f: *File) Error!void {
    const package = f.proto.package orelse "";
    for (mut(f.proto.message_type)) |*m| settleRanges(m);
    for (mut(f.proto.message_type)) |*m| try message(l, f, try l.join(package, m.name.?), m);
    for (f.proto.enum_type) |*e| try enumeration(l, f, try l.join(package, e.name.?), e);
    for (mut(f.proto.extension)) |*x| try field(l, f, package, x);
}

fn isSet(m: *const pb.DescriptorProto) bool {
    return if (m.options) |o| o.message_set_wire_format == true else false;
}

/// `to max` goes further in a MessageSet. Extensions may stand before what they extend, so
/// this comes before any check.
fn settleRanges(m: *pb.DescriptorProto) void {
    for (mut(m.extension_range)) |*r| {
        if (r.end == parser.max_marker) r.end = if (isSet(m)) std.math.maxInt(i32) else parser.max_field + 1;
    }
    for (mut(m.nested_type)) |*n| settleRanges(n);
}

fn message(l: *Linker, f: *File, name: []const u8, m: *pb.DescriptorProto) Error!void {
    const set = isSet(m);
    for (m.extension_range) |r| {
        if (r.start.? < 1) return l.fail("{s}: extension numbers start at 1", .{name});
        if (r.end.? <= r.start.?) return l.fail("{s}: an extension range ends before it starts", .{name});
        if (!set and r.end.? > parser.max_field + 1) return l.fail("{s}: extension numbers go to {d}", .{ name, parser.max_field });
    }
    for (m.reserved_range) |r| {
        if (r.start.? < 1) return l.fail("{s}: reserved numbers start at 1", .{name});
        if (r.end.? <= r.start.?) return l.fail("{s}: a reserved range ends before it starts", .{name});
    }
    if (f.syntax() == .proto3) {
        if (m.extension_range.len > 0) return l.fail("{s}: extension ranges are not allowed in proto3", .{name});
        if (set) return l.fail("{s}: MessageSet is not supported in proto3", .{name});
    }
    if (set and m.field.len > 0) return l.fail("{s}: a MessageSet cannot have fields, only extensions", .{name});

    // Ranges, in order of their start.
    const Range = struct { start: i32, end: i32, what: []const u8 };
    var ranges: std.ArrayList(Range) = .empty;
    for (m.extension_range) |r| try ranges.append(l.arena, .{ .start = r.start.?, .end = r.end.?, .what = "extension" });
    for (m.reserved_range) |r| try ranges.append(l.arena, .{ .start = r.start.?, .end = r.end.?, .what = "reserved" });
    std.sort.block(Range, ranges.items, {}, struct {
        fn before(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.before);
    for (ranges.items, 0..) |r, i| if (i > 0 and ranges.items[i - 1].end > r.start)
        return l.fail("{s}: {s} range {d} to {d} overlaps with {s} range {d} to {d}", .{ name, r.what, r.start, r.end - 1, ranges.items[i - 1].what, ranges.items[i - 1].start, ranges.items[i - 1].end - 1 });

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    for (m.reserved_name) |n| if ((try reserved.getOrPut(l.arena, n)).found_existing) return l.fail("{s}: \"{s}\" is reserved twice", .{ name, n });

    var numbers: std.AutoHashMapUnmanaged(i32, []const u8) = .empty;
    for (mut(m.field)) |*x| {
        const n = x.number.?;
        const slot = try numbers.getOrPut(l.arena, n);
        if (slot.found_existing) return l.fail("{s}: number {d} is used by both \"{s}\" and \"{s}\"", .{ name, n, slot.value_ptr.*, x.name.? });
        slot.value_ptr.* = x.name.?;
        // The last range that starts at or before n.
        var lo: usize = 0;
        var hi = ranges.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ranges.items[mid].start <= n) lo = mid + 1 else hi = mid;
        }
        if (lo > 0 and n < ranges.items[lo - 1].end) return l.fail("{s}.{s}: number {d} is in {s} range", .{ name, x.name.?, n, if (ranges.items[lo - 1].what[0] == 'e') "an extension" else "a reserved" });
        if (reserved.contains(x.name.?)) return l.fail("{s}: the name \"{s}\" is reserved", .{ name, x.name.? });
        if (!link.isMapEntry(m)) try field(l, f, name, x);
    }
    try jsonNames(l, name, m);
    if (link.isMapEntry(m)) try mapEntry(l, name, m);
    for (mut(m.extension)) |*x| try field(l, f, name, x);
    for (m.enum_type) |*e| try enumeration(l, f, try l.join(name, e.name.?), e);
    for (mut(m.nested_type)) |*n| try message(l, f, try l.join(name, n.name.?), n);
}

fn mapEntry(l: *Linker, name: []const u8, m: *const pb.DescriptorProto) Error!void {
    switch (m.field[0].type.?) {
        .TYPE_FLOAT, .TYPE_DOUBLE, .TYPE_BYTES, .TYPE_MESSAGE, .TYPE_GROUP => return l.fail("{s}: a map key is an integer, a bool or a string", .{name}),
        .TYPE_ENUM => return l.fail("{s}: a map key cannot be an enum", .{name}),
        else => {},
    }
    if (m.field[1].type == .TYPE_ENUM) {
        if (l.enumeration(m.field[1].type_name.?).value[0].number.? != 0) return l.fail("{s}: an enum used in a map must have 0 as its first value", .{name});
    }
}

fn jsonNames(l: *Linker, name: []const u8, m: *const pb.DescriptorProto) Error!void {
    const strict = l.featuresOf(m).json_strict and !(if (m.options) |o| o.deprecated_legacy_json_field_conflicts == true else false);
    // First the names JSON would use by default, then those it does use.
    for ([_]bool{ false, true }) |custom| {
        const Seen = struct { field: *const Field, custom: bool };
        var seen: std.StringHashMapUnmanaged(Seen) = .empty;
        for (m.field) |*x| {
            const plain = try link.jsonName(l.arena, x.name.?);
            const is_custom = custom and !std.mem.eql(u8, plain, x.json_name.?);
            const slot = try seen.getOrPut(l.arena, if (custom) x.json_name.? else plain);
            if (slot.found_existing) {
                const both = is_custom and slot.value_ptr.custom;
                if (strict or both) return l.fail("{s}: \"{s}\" and \"{s}\" have the same JSON name \"{s}\"", .{ name, slot.value_ptr.field.name.?, x.name.?, slot.key_ptr.* });
            } else slot.value_ptr.* = .{ .field = x, .custom = is_custom };
        }
    }
}

fn field(l: *Linker, f: *File, scope: []const u8, x: *Field) Error!void {
    const name = x.name.?;
    const n = x.number.?;
    const features = l.featuresOf(x);
    const o: pb.FieldOptions = if (x.options) |p| p.* else .{};
    const repeated = x.label == .LABEL_REPEATED;
    if (n < 1) return l.fail("{s}.{s}: field numbers start at 1", .{ scope, name });
    if (n >= 19000 and n <= 19999) return l.fail("{s}.{s}: numbers 19000 to 19999 belong to the implementation", .{ scope, name });
    if (std.mem.startsWith(u8, x.json_name.?, "[") and std.mem.endsWith(u8, x.json_name.?, "]"))
        return l.fail("{s}.{s}: a JSON name in brackets is for extensions", .{ scope, name });

    if (x.extendee) |extendee| {
        const m = l.message(extendee);
        const set = isSet(m);
        if (!set and n > parser.max_field) return l.fail("{s}.{s}: field numbers go to {d}", .{ scope, name, parser.max_field });
        const range = for (m.extension_range) |*r| {
            if (n >= r.start.? and n < r.end.?) break r;
        } else return l.fail("{s}.{s}: {s} has no extension number {d}", .{ scope, name, extendee[1..], n });
        try declared(l, scope, x, range);
        if (x.label == .LABEL_REQUIRED or features.required) return l.fail("{s}.{s}: an extension cannot be required", .{ scope, name });
        if (set and (x.label != .LABEL_OPTIONAL or x.type != .TYPE_MESSAGE)) return l.fail("{s}.{s}: extensions of a MessageSet are optional messages", .{ scope, name });
        const own_json = try link.jsonName(l.arena, name);
        if (!std.mem.eql(u8, own_json, x.json_name.?)) return l.fail("{s}.{s}: json_name is not allowed on an extension", .{ scope, name });
        if (f.syntax() == .proto3 and !isOptions(extendee)) return l.fail("{s}.{s}: proto3 only allows extensions of the options in descriptor.proto", .{ scope, name });
        const key = try std.fmt.allocPrint(l.arena, "{s} {d}", .{ extendee, n });
        const slot = try l.extensions.getOrPut(l.arena, key);
        if (slot.found_existing) return l.fail("{s}.{s}: extension {d} of {s} is already \"{s}\"", .{ scope, name, n, extendee[1..], slot.value_ptr.*.name.? });
        slot.value_ptr.* = x;
    } else if (n > parser.max_field) return l.fail("{s}.{s}: field numbers go to {d}", .{ scope, name, parser.max_field });

    if (x.default_value) |v| {
        if (repeated) return l.fail("{s}.{s}: a repeated field has no default", .{ scope, name });
        if (features.implicit or f.syntax() == .proto3) return l.fail("{s}.{s}: a field without presence has no default", .{ scope, name });
        switch (x.type.?) {
            .TYPE_MESSAGE, .TYPE_GROUP => return l.fail("{s}.{s}: a message has no default", .{ scope, name }),
            .TYPE_ENUM => for (l.enumeration(x.type_name.?).value) |e| {
                if (std.mem.eql(u8, e.name.?, v)) break;
            } else return l.fail("{s}.{s}: {s} has no value \"{s}\"", .{ scope, name, x.type_name.?[1..], v }),
            else => {},
        }
    }
    const scalar = switch (x.type.?) {
        .TYPE_STRING, .TYPE_BYTES, .TYPE_MESSAGE, .TYPE_GROUP => false,
        else => true,
    };
    if (o.@"packed") |p| {
        if (p and !(repeated and scalar)) return l.fail("{s}.{s}: only repeated numbers, bools and enums can be packed", .{ scope, name });
        if (f.syntax() == .editions) return l.fail("{s}.{s}: \"packed\" is not used in editions: use features.repeated_field_encoding", .{ scope, name });
    }
    if ((o.lazy == true or o.unverified_lazy == true) and x.type != .TYPE_MESSAGE and x.type != .TYPE_GROUP)
        return l.fail("{s}.{s}: only a message can be lazy", .{ scope, name });
    if (o.jstype) |j| if (j != .JS_NORMAL) switch (x.type.?) {
        .TYPE_INT64, .TYPE_UINT64, .TYPE_SINT64, .TYPE_FIXED64, .TYPE_SFIXED64 => {},
        else => return l.fail("{s}.{s}: jstype is for 64-bit integers", .{ scope, name }),
    };
    if (x.type == .TYPE_ENUM and !repeated and features.implicit and l.featuresOf(l.enumeration(x.type_name.?)).closed)
        return l.fail("{s}.{s}: {s} is a closed enum, which needs a field with presence", .{ scope, name, x.type_name.?[1..] });
    if (f.syntax() == .proto3 and x.type == .TYPE_ENUM and l.featuresOf(l.enumeration(x.type_name.?)).closed)
        return l.fail("{s}.{s}: {s} is a proto2 enum, which proto3 cannot use", .{ scope, name, x.type_name.?[1..] });
    if (o.features) |s| {
        if (s.field_presence) |p| {
            if (repeated) return l.fail("{s}.{s}: a repeated field has no presence", .{ scope, name });
            if (x.oneof_index != null) return l.fail("{s}.{s}: a field of a oneof always has presence", .{ scope, name });
            if (x.extendee != null and p != .EXPLICIT) return l.fail("{s}.{s}: an extension always has presence", .{ scope, name });
            if (p == .IMPLICIT and (x.type == .TYPE_MESSAGE or x.type == .TYPE_GROUP)) return l.fail("{s}.{s}: a message always has presence", .{ scope, name });
        }
        if (s.repeated_field_encoding) |e| {
            if (!repeated) return l.fail("{s}.{s}: repeated_field_encoding is for repeated fields", .{ scope, name });
            if (e == .PACKED and !scalar) return l.fail("{s}.{s}: only repeated numbers, bools and enums can be packed", .{ scope, name });
        }
        const map = x.type == .TYPE_MESSAGE and link.isMapEntry(l.message(x.type_name.?));
        const string_map = map and for (l.message(x.type_name.?).field) |y| {
            if (y.type == .TYPE_STRING) break true;
        } else false;
        if (s.utf8_validation != null and x.type != .TYPE_STRING and !string_map) return l.fail("{s}.{s}: utf8_validation is for strings", .{ scope, name });
        if (s.message_encoding != null and (map or x.type != .TYPE_MESSAGE)) return l.fail("{s}.{s}: message_encoding is for messages", .{ scope, name });
    }
}

fn isOptions(extendee: []const u8) bool {
    const names = [_][]const u8{ "File", "Message", "Field", "Enum", "EnumValue", "Service", "Method", "Oneof", "ExtensionRange" };
    const prefix = ".google.protobuf.";
    if (!std.mem.startsWith(u8, extendee, prefix)) return false;
    for (names) |n| {
        const rest = extendee[prefix.len..];
        if (std.mem.startsWith(u8, rest, n) and std.mem.eql(u8, rest[n.len..], "Options")) return true;
    }
    return false;
}

/// A range that lists its extensions takes no others.
fn declared(l: *Linker, scope: []const u8, x: *const Field, r: *const pb.DescriptorProto.ExtensionRange) Error!void {
    const o = r.options orelse return;
    if (o.declaration.len == 0 and o.verification != .DECLARATION) return;
    const name = try l.join(scope, x.name.?);
    for (o.declaration) |d| {
        if (d.number != x.number) continue;
        if (d.reserved == true) return l.fail("{s}: extension number {d} is reserved", .{ name, x.number.? });
        if (d.full_name) |n| if (!std.mem.eql(u8, n[@min(1, n.len)..], name)) return l.fail("{s}: extension number {d} is declared for \"{s}\"", .{ name, x.number.?, n });
        if (d.type) |t| {
            const own = x.type_name orelse blk: {
                var buf: [16]u8 = undefined;
                const tag = @tagName(x.type.?)["TYPE_".len..];
                break :blk try l.arena.dupe(u8, std.ascii.lowerString(&buf, tag));
            };
            if (!std.mem.eql(u8, t, own)) return l.fail("{s}: extension number {d} is declared with type \"{s}\"", .{ name, x.number.?, t });
        }
        if ((d.repeated == true) != (x.label == .LABEL_REPEATED)) return l.fail("{s}: extension number {d} is declared with another label", .{ name, x.number.? });
        return;
    }
    return l.fail("{s}: extension number {d} is not declared by its range", .{ name, x.number.? });
}

fn enumeration(l: *Linker, f: *const File, name: []const u8, e: *const pb.EnumDescriptorProto) Error!void {
    const features = l.featuresOf(e);
    if (!features.closed and e.value[0].number.? != 0) return l.fail("{s}: the first value of an open enum is 0", .{name});

    const alias = if (e.options) |o| o.allow_alias else null;
    var numbers: std.AutoHashMapUnmanaged(i32, []const u8) = .empty;
    var aliased = false;
    for (e.value) |v| {
        const slot = try numbers.getOrPut(l.arena, v.number.?);
        if (slot.found_existing) {
            aliased = true;
            if (alias != true) return l.fail("{s}: \"{s}\" and \"{s}\" have the same number; allow_alias would allow it", .{ name, slot.value_ptr.*, v.name.? });
        } else slot.value_ptr.* = v.name.?;
    }
    if (alias == true and !aliased) return l.fail("{s}: allow_alias is set, but there are no aliases", .{name});

    for (e.reserved_range, 0..) |r, i| {
        if (r.end.? < r.start.?) return l.fail("{s}: a reserved range ends before it starts", .{name});
        for (e.reserved_range[0..i]) |q| if (r.start.? <= q.end.? and q.start.? <= r.end.?) return l.fail("{s}: reserved ranges overlap", .{name});
        for (e.value) |v| if (v.number.? >= r.start.? and v.number.? <= r.end.?) return l.fail("{s}: \"{s}\" uses the reserved number {d}", .{ name, v.name.?, v.number.? });
    }
    for (e.reserved_name, 0..) |r, i| {
        for (e.reserved_name[0..i]) |q| if (std.mem.eql(u8, q, r)) return l.fail("{s}: \"{s}\" is reserved twice", .{ name, r });
        for (e.value) |v| if (std.mem.eql(u8, v.name.?, r)) return l.fail("{s}: the name \"{s}\" is reserved", .{ name, r });
    }

    // Languages that shorten FOO_BAR_BAZ of enum FooBar to Baz need the short names to differ.
    // Only proto2 can turn this off.
    const legacy = f.syntax() == .proto2 and if (e.options) |o| o.deprecated_legacy_json_field_conflicts == true else false;
    if (!legacy) {
        var short: std.StringHashMapUnmanaged(pb.EnumValueDescriptorProto) = .empty;
        for (e.value) |v| {
            const slot = try short.getOrPut(l.arena, try shortName(l.arena, e.name.?, v.name.?));
            if (slot.found_existing) {
                if (slot.value_ptr.number.? != v.number.?) return l.fail("{s}: \"{s}\" and \"{s}\" are the same without case, underscores and the name of the enum", .{ name, slot.value_ptr.name.?, v.name.? });
            } else slot.value_ptr.* = v;
        }
    }
}

fn shortName(arena: std.mem.Allocator, prefix: []const u8, value: []const u8) Error![]const u8 {
    // The prefix is matched without case and underscores; something must be left after it.
    var i: usize = 0;
    var j: usize = 0;
    var rest = value;
    while (i < value.len and j < prefix.len) {
        if (value[i] == '_') {
            i += 1;
        } else if (prefix[j] == '_') {
            j += 1;
        } else if (std.ascii.toLower(value[i]) == std.ascii.toLower(prefix[j])) {
            i += 1;
            j += 1;
        } else break;
    }
    while (j < prefix.len and prefix[j] == '_') j += 1;
    if (j == prefix.len) {
        while (i < value.len and value[i] == '_') i += 1;
        if (i < value.len) rest = value[i..];
    }
    // As CamelCase: a letter after an underscore is a capital, all others are small.
    var out: std.ArrayList(u8) = .empty;
    var up = true;
    for (rest) |c| {
        if (c == '_') {
            up = true;
        } else {
            try out.append(arena, if (up) std.ascii.toUpper(c) else std.ascii.toLower(c));
            up = false;
        }
    }
    return out.items;
}
