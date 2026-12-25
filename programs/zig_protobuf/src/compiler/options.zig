//! Options as written become fields of the *Options messages. The value of each is encoded
//! against the descriptor of its field, and the whole is then decoded into the typed message:
//! custom options stay in it as unknown fields, which is where extensions live.

const std = @import("std");
const wire = @import("../wire.zig");
const binary = @import("../binary.zig");
const lexer = @import("lexer.zig");
const link = @import("link.zig");
const floatFromDouble = @import("parser.zig").floatFromDouble;
const pb = @import("../google/protobuf/descriptor.pb.zig");

const Allocator = std.mem.Allocator;
const List = std.ArrayList;
const Error = link.Error;
const Linker = link.Linker;
const Field = pb.FieldDescriptorProto;
const Target = pb.FieldOptions.OptionTargetType;
const mut = link.mut;

const max_depth = 100;

pub const Options = struct {
    l: *Linker,
    file: *link.File,
    /// Custom options are encoded as their own fields say (packed, MessageSet, features), so
    /// the options of descriptor.proto come first, in the whole file.
    round: enum { standard, custom } = .standard,
    /// Which option was set on what, for `checkTargets`.
    used: List(struct { field: *const Field, target: Target, on: []const u8 }) = .empty,

    pub fn interpretFile(o: *Options) Error!void {
        const f = o.file.proto;
        const package = f.package orelse "";
        try o.one(&f.options, "FileOptions", .TARGET_TYPE_FILE, try o.l.join(package, "file"));
        for (mut(f.message_type)) |*m| try o.message(package, m);
        for (mut(f.enum_type)) |*e| try o.enumeration(package, e);
        for (mut(f.extension)) |*x| try o.one(&x.options, "FieldOptions", .TARGET_TYPE_FIELD, try o.l.join(package, x.name.?));
        for (mut(f.service)) |*s| {
            const name = try o.l.join(package, s.name.?);
            try o.one(&s.options, "ServiceOptions", .TARGET_TYPE_SERVICE, name);
            for (mut(s.method)) |*m| try o.one(&m.options, "MethodOptions", .TARGET_TYPE_METHOD, try o.l.join(name, m.name.?));
        }
    }

    fn message(o: *Options, scope: []const u8, m: *pb.DescriptorProto) Error!void {
        const name = try o.l.join(scope, m.name.?);
        try o.one(&m.options, "MessageOptions", .TARGET_TYPE_MESSAGE, name);
        for (mut(m.field)) |*x| try o.one(&x.options, "FieldOptions", .TARGET_TYPE_FIELD, try o.l.join(name, x.name.?));
        for (mut(m.extension)) |*x| try o.one(&x.options, "FieldOptions", .TARGET_TYPE_FIELD, try o.l.join(name, x.name.?));
        for (mut(m.oneof_decl)) |*x| try o.one(&x.options, "OneofOptions", .TARGET_TYPE_ONEOF, try o.l.join(name, x.name.?));
        for (mut(m.extension_range)) |*r| try o.one(&r.options, "ExtensionRangeOptions", .TARGET_TYPE_EXTENSION_RANGE, name);
        for (mut(m.nested_type)) |*n| try o.message(name, n);
        for (mut(m.enum_type)) |*e| try o.enumeration(name, e);
    }

    fn enumeration(o: *Options, scope: []const u8, e: *pb.EnumDescriptorProto) Error!void {
        const name = try o.l.join(scope, e.name.?);
        try o.one(&e.options, "EnumOptions", .TARGET_TYPE_ENUM, name);
        for (mut(e.value)) |*v| try o.one(&v.options, "EnumValueOptions", .TARGET_TYPE_ENUM_ENTRY, try o.l.join(scope, v.name.?));
    }

    pub fn checkTargets(o: *Options) Error!void {
        for (o.used.items) |u| {
            const allowed = if (u.field.options) |x| x.targets else continue;
            if (allowed.len == 0) continue;
            if (std.mem.indexOfScalar(Target, allowed, u.target) == null)
                return o.l.fail("{s}: option \"{s}\" cannot be set on {s}", .{ u.on, u.field.name.?, @tagName(u.target)["TARGET_TYPE_".len..] });
        }
    }

    /// `slot` is a `?*const XOptions` with uninterpreted options, or null.
    fn one(o: *Options, slot: anytype, comptime type_name: []const u8, target: Target, scope: []const u8) Error!void {
        const T = @typeInfo(@typeInfo(@TypeOf(slot.*)).optional.child).pointer.child;
        const written = slot.* orelse return;
        if (written.uninterpreted_option.len == 0) return;
        const root = o.l.symbols.get("google.protobuf." ++ type_name) orelse return o.l.fail("descriptor.proto has no {s}", .{type_name});

        var bytes: List(u8) = .empty;
        var seen: std.StringHashMapUnmanaged(bool) = .empty;
        var later: List(pb.UninterpretedOption) = .empty;
        if (o.round == .custom) {
            var before = written.*;
            before.uninterpreted_option = &.{};
            const known = binary.encodeAlloc(o.l.arena, before) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return o.l.fail("{s}: options cannot be encoded: {s}", .{ scope, @errorName(err) }),
            };
            try bytes.appendSlice(o.l.arena, known);
        }
        for (written.uninterpreted_option) |*u| if (o.round == .standard and u.name[0].is_extension.?) {
            try later.append(o.l.arena, u.*);
        } else try o.option(&bytes, &seen, root.what.message, "google.protobuf." ++ type_name, u, target, scope);

        const typed = try o.l.arena.create(T);
        typed.* = binary.decode(T, o.l.arena, bytes.items, .{ .max_memory = std.math.maxInt(usize) }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingRequired => return o.l.fail("{s}: an option lacks a required field", .{scope}),
            else => return o.l.fail("{s}: options cannot be encoded: {s}", .{ scope, @errorName(err) }),
        };
        if (T == pb.MessageOptions and written.map_entry == true) typed.map_entry = true;
        typed.uninterpreted_option = later.items;
        slot.* = typed;
    }

    fn option(o: *Options, out: *List(u8), seen: *std.StringHashMapUnmanaged(bool), root: *pb.DescriptorProto, root_name: []const u8, u: *const pb.UninterpretedOption, target: Target, scope: []const u8) Error!void {
        const l = o.l;
        var m = root;
        var m_name = root_name;
        var path: List(*const Field) = .empty;
        var key: List(u8) = .empty;
        for (u.name, 0..) |part, i| {
            const name = part.name_part.?;
            const x: *const Field = if (part.is_extension.?) blk: {
                const s = try l.lookup(o.file, scope, name, false) orelse return l.fail("{s}: option \"({s})\" is not known; is its file imported?", .{ scope, name });
                if (s.what != .extension) return l.fail("{s}: \"{s}\" is not an extension", .{ scope, name });
                if (!std.mem.eql(u8, s.what.extension.extendee.?[1..], m_name))
                    return l.fail("{s}: option \"({s})\" extends {s}, not {s}", .{ scope, name, s.what.extension.extendee.?[1..], m_name });
                break :blk s.what.extension;
            } else fieldByName(m, name) orelse return l.fail("{s}: option \"{s}\" is not known", .{ scope, name });
            if (i == 0) {
                if (std.mem.eql(u8, name, "uninterpreted_option")) return l.fail("{s}: \"uninterpreted_option\" cannot be set", .{scope});
                if (root == m and x.name != null and std.mem.eql(u8, name, "map_entry")) return l.fail("{s}: map_entry cannot be set: use map<KeyType, ValueType>", .{scope});
                try o.used.append(l.arena, .{ .field = x, .target = target, .on = scope });
            } else if (path.items.len == 1 and std.mem.eql(u8, path.items[0].name.?, "features")) {
                try o.used.append(l.arena, .{ .field = x, .target = target, .on = scope });
            }
            try path.append(l.arena, x);
            try key.print(l.arena, "{d}.", .{x.number.?});
            const last = i + 1 == u.name.len;
            const known = try seen.getOrPut(l.arena, try l.arena.dupe(u8, key.items));
            if (known.found_existing and (last or known.value_ptr.*) and x.label != .LABEL_REPEATED)
                return l.fail("{s}: option \"{s}\" is already set", .{ scope, name });
            if (!known.found_existing) known.value_ptr.* = last;
            if (!last) {
                if (!isMessage(x)) return l.fail("{s}: option \"{s}\" is not a message", .{ scope, name });
                if (x.label == .LABEL_REPEATED) return l.fail("{s}: option \"{s}\" is a repeated message: set it with {{ }}", .{ scope, name });
                m_name = x.type_name.?[1..];
                m = l.message(x.type_name.?);
            }
        }
        if (std.mem.eql(u8, path.items[0].name.?, "features") and o.file.syntax() != .editions)
            return l.fail("{s}: features are only for editions", .{scope});

        // The innermost value, then the messages around it.
        const last = path.items[path.items.len - 1];
        var body: List(u8) = .empty;
        var t: Text = .{ .o = o, .scope = scope };
        const value = try t.plain(last, u);
        if (last.label == .LABEL_REPEATED and packable(last) and l.featuresOf(last).is_packed) {
            try emit(l, &body, last, value, true);
        } else try emit(l, &body, last, value, false);
        var i = path.items.len - 1;
        while (i > 0) {
            i -= 1;
            var around: List(u8) = .empty;
            try emit(l, &around, path.items[i], body.items, false);
            body = around;
        }
        try out.appendSlice(l.arena, body.items);
    }
};

fn fieldByName(m: *const pb.DescriptorProto, name: []const u8) ?*const Field {
    for (m.field) |*x| if (std.mem.eql(u8, x.name.?, name)) return x;
    return null;
}

fn isMessage(x: *const Field) bool {
    return x.type == .TYPE_MESSAGE or x.type == .TYPE_GROUP;
}

fn packable(x: *const Field) bool {
    return switch (x.type.?) {
        .TYPE_STRING, .TYPE_BYTES, .TYPE_MESSAGE, .TYPE_GROUP => false,
        else => true,
    };
}

fn appendVarint(l: *Linker, out: *List(u8), v: u64) Error!void {
    wire.putVarint(try out.addManyAsSlice(l.arena, wire.varintLen(v)), v);
}

/// A field with its tag. `value` is the value without a length.
fn emit(l: *Linker, out: *List(u8), x: *const Field, value: []const u8, as_packed: bool) Error!void {
    const number: u32 = @intCast(x.number.?);
    if (x.extendee) |e| if (l.message(e).options) |o| if (o.message_set_wire_format == true) {
        // group 1 { type_id = 2, message = 3 }
        try out.appendSlice(l.arena, &.{ 0x0b, 0x10 });
        try appendVarint(l, out, number);
        try out.append(l.arena, 0x1a);
        try appendVarint(l, out, value.len);
        try out.appendSlice(l.arena, value);
        return out.append(l.arena, 0x0c);
    };
    if (!as_packed and l.isDelimited(x)) {
        try appendVarint(l, out, wire.tagValue(number, .sgroup));
        try out.appendSlice(l.arena, value);
        return appendVarint(l, out, wire.tagValue(number, .egroup));
    }
    const w: wire.WireType = if (as_packed) .len else switch (x.type.?) {
        .TYPE_STRING, .TYPE_BYTES, .TYPE_MESSAGE => .len,
        .TYPE_DOUBLE, .TYPE_FIXED64, .TYPE_SFIXED64 => .i64,
        .TYPE_FLOAT, .TYPE_FIXED32, .TYPE_SFIXED32 => .i32,
        else => .varint,
    };
    try appendVarint(l, out, wire.tagValue(number, w));
    if (w == .len) try appendVarint(l, out, value.len);
    try out.appendSlice(l.arena, value);
}

/// A scalar as written, before its type is known.
const Scalar = union(enum) {
    word: []const u8,
    int: struct { negative: bool, magnitude: u64 },
    float: f64,
    string: []const u8,
};

/// Values, and the text format of aggregates.
const Text = struct {
    o: *Options,
    scope: []const u8,
    lex: lexer.Lexer = .init(""),
    tok: lexer.Token = undefined,
    depth: usize = 0,

    fn fail(t: *Text, comptime fmt: []const u8, args: anytype) Error {
        return t.o.l.fail("{s}: " ++ fmt, .{t.scope} ++ args);
    }

    fn plain(t: *Text, x: *const Field, u: *const pb.UninterpretedOption) Error![]const u8 {
        if (isMessage(x)) {
            const text = u.aggregate_value orelse return t.fail("option \"{s}\" is a message: set it with {{ }}", .{x.name.?});
            t.lex = .init(text);
            try t.advance();
            const body = try t.message(x.type_name.?, null);
            return body;
        }
        if (u.aggregate_value != null) return t.fail("option \"{s}\" is not a message", .{x.name.?});
        return t.scalar(x, if (u.identifier_value) |v|
            .{ .word = v }
        else if (u.positive_int_value) |v|
            .{ .int = .{ .negative = false, .magnitude = v } }
        else if (u.negative_int_value) |v|
            .{ .int = .{ .negative = true, .magnitude = @abs(v) } }
        else if (u.double_value) |v|
            .{ .float = v }
        else
            .{ .string = u.string_value.? }, false);
    }

    /// The octets of the value, without tag or length.
    fn scalar(t: *Text, x: *const Field, v: Scalar, in_text: bool) Error![]const u8 {
        const l = t.o.l;
        var out: List(u8) = .empty;
        switch (x.type.?) {
            .TYPE_INT32, .TYPE_SINT32, .TYPE_SFIXED32, .TYPE_INT64, .TYPE_SINT64, .TYPE_SFIXED64 => {
                const wide = switch (x.type.?) {
                    .TYPE_INT64, .TYPE_SINT64, .TYPE_SFIXED64 => true,
                    else => false,
                };
                if (v != .int) return t.fail("\"{s}\" needs an integer", .{x.name.?});
                const limit = @as(u64, if (wide) 1 << 63 else 1 << 31) - @intFromBool(!v.int.negative);
                if (v.int.magnitude > limit) return t.fail("value out of range for \"{s}\"", .{x.name.?});
                const n: i64 = @bitCast(if (v.int.negative) 0 -% v.int.magnitude else v.int.magnitude);
                switch (x.type.?) {
                    .TYPE_INT32, .TYPE_INT64 => try appendVarint(l, &out, @bitCast(n)),
                    .TYPE_SINT32, .TYPE_SINT64 => try appendVarint(l, &out, wire.zigzag(n)),
                    .TYPE_SFIXED32 => std.mem.writeInt(i32, try out.addManyAsArray(l.arena, 4), @intCast(n), .little),
                    else => std.mem.writeInt(i64, try out.addManyAsArray(l.arena, 8), n, .little),
                }
            },
            .TYPE_UINT32, .TYPE_FIXED32, .TYPE_UINT64, .TYPE_FIXED64 => {
                const wide = x.type.? == .TYPE_UINT64 or x.type.? == .TYPE_FIXED64;
                if (v != .int or (v.int.negative and !(in_text and v.int.magnitude == 0))) return t.fail("\"{s}\" needs an integer that is not negative", .{x.name.?});
                const n = v.int.magnitude;
                if (!wide and n > std.math.maxInt(u32)) return t.fail("value out of range for \"{s}\"", .{x.name.?});
                switch (x.type.?) {
                    .TYPE_FIXED32 => std.mem.writeInt(u32, try out.addManyAsArray(l.arena, 4), @intCast(n), .little),
                    .TYPE_FIXED64 => std.mem.writeInt(u64, try out.addManyAsArray(l.arena, 8), n, .little),
                    else => try appendVarint(l, &out, n),
                }
            },
            .TYPE_FLOAT, .TYPE_DOUBLE => {
                const d: f64 = switch (v) {
                    .float => |f| f,
                    .int => |i| if (i.negative) -@as(f64, @floatFromInt(i.magnitude)) else @floatFromInt(i.magnitude),
                    .word => |w| if (std.mem.eql(u8, w, "inf") or (in_text and std.ascii.eqlIgnoreCase(w, "infinity")))
                        std.math.inf(f64)
                    else if (std.mem.eql(u8, w, "nan"))
                        std.math.nan(f64)
                    else
                        return t.fail("\"{s}\" needs a number", .{x.name.?}),
                    .string => return t.fail("\"{s}\" needs a number", .{x.name.?}),
                };
                if (x.type.? == .TYPE_FLOAT) {
                    std.mem.writeInt(u32, try out.addManyAsArray(l.arena, 4), @bitCast(floatFromDouble(d)), .little);
                } else std.mem.writeInt(u64, try out.addManyAsArray(l.arena, 8), @bitCast(d), .little);
            },
            .TYPE_BOOL => {
                const b = switch (v) {
                    .word => |w| if (std.mem.eql(u8, w, "true") or (in_text and (std.mem.eql(u8, w, "True") or std.mem.eql(u8, w, "t"))))
                        true
                    else if (std.mem.eql(u8, w, "false") or (in_text and (std.mem.eql(u8, w, "False") or std.mem.eql(u8, w, "f"))))
                        false
                    else
                        null,
                    .int => |i| if (in_text and !i.negative and i.magnitude < 2) i.magnitude == 1 else null,
                    else => null,
                } orelse return t.fail("\"{s}\" needs \"true\" or \"false\"", .{x.name.?});
                try out.append(l.arena, @intFromBool(b));
            },
            .TYPE_ENUM => {
                const e = l.enumeration(x.type_name.?);
                const n: i32 = switch (v) {
                    .word => |w| for (e.value) |ev| {
                        if (std.mem.eql(u8, ev.name.?, w)) break ev.number.?;
                    } else return t.fail("{s} has no value \"{s}\"", .{ x.type_name.?[1..], w }),
                    .int => |i| blk: {
                        if (!in_text or i.magnitude > std.math.maxInt(i32)) return t.fail("\"{s}\" needs the name of an enum value", .{x.name.?});
                        const n: i32 = @intCast(i.magnitude);
                        const s = if (i.negative) -n else n;
                        if (l.featuresOf(e).closed) for (e.value) |ev| {
                            if (ev.number.? == s) break;
                        } else return t.fail("{s} has no value {d}", .{ x.type_name.?[1..], s });
                        break :blk s;
                    },
                    else => return t.fail("\"{s}\" needs the name of an enum value", .{x.name.?}),
                };
                try appendVarint(l, &out, @bitCast(@as(i64, n)));
            },
            .TYPE_STRING, .TYPE_BYTES => {
                if (v != .string) return t.fail("\"{s}\" needs a string", .{x.name.?});
                return v.string;
            },
            else => return t.fail("\"{s}\" cannot be set this way", .{x.name.?}),
        }
        return out.items;
    }

    // ---- text format ----

    fn advance(t: *Text) Error!void {
        t.tok = t.lex.next() catch return t.fail("{s} in an option value", .{t.lex.message});
    }

    fn accept(t: *Text, s: []const u8) Error!bool {
        if (!t.tok.is(s)) return false;
        try t.advance();
        return true;
    }

    fn expect(t: *Text, s: []const u8) Error!void {
        if (!try t.accept(s)) return t.fail("expected \"{s}\" in an option value, found \"{s}\"", .{ s, t.tok.text });
    }

    const Item = struct { field: *const Field, value: []const u8 };

    fn byNumber(_: void, a: Item, b: Item) bool {
        return a.field.number.? < b.field.number.?;
    }

    /// Fields up to `close`, or the end. The result is in order of field number.
    fn message(t: *Text, type_name: []const u8, close: ?[]const u8) Error![]const u8 {
        const l = t.o.l;
        if (t.depth >= max_depth) return t.fail("option value nested too deeply", .{});
        t.depth += 1;
        defer t.depth -= 1;
        const m = l.message(type_name);
        var items: List(Item) = .empty;
        while (true) {
            if (close) |c| {
                if (try t.accept(c)) break;
                if (t.tok.kind == .end) return t.fail("an option value ends too early", .{});
            } else if (t.tok.kind == .end) break;

            if (std.mem.eql(u8, type_name, ".google.protobuf.Any") and t.tok.is("[")) {
                if (try t.any(m, &items)) continue;
            }
            const x = try t.fieldName(m, type_name);
            const colon = try t.accept(":");
            if (!colon and !isMessage(x)) return t.fail("expected \":\" after \"{s}\"", .{x.name.?});
            if (x.label == .LABEL_REPEATED and try t.accept("[")) {
                if (!try t.accept("]")) while (true) {
                    try items.append(l.arena, .{ .field = x, .value = try t.value(x) });
                    if (try t.accept("]")) break;
                    try t.expect(",");
                };
            } else {
                if (x.label != .LABEL_REPEATED) for (items.items) |i| {
                    if (i.field == x) return t.fail("\"{s}\" is set twice", .{x.name.?});
                    if (x.oneof_index != null and i.field.extendee == null and x.extendee == null and i.field.oneof_index == x.oneof_index)
                        return t.fail("\"{s}\" and \"{s}\" are in one oneof", .{ i.field.name.?, x.name.? });
                };
                try items.append(l.arena, .{ .field = x, .value = try t.value(x) });
            }
            if (!try t.accept(",")) _ = try t.accept(";");
        }
        for (m.field) |*x| if (l.featuresOf(x).required or x.label == .LABEL_REQUIRED) {
            for (items.items) |i| {
                if (i.field == x) break;
            } else return t.fail("the required field \"{s}\" is missing", .{x.name.?});
        };

        std.sort.block(Item, items.items, {}, byNumber);
        var out: List(u8) = .empty;
        var i: usize = 0;
        while (i < items.items.len) {
            const x = items.items[i].field;
            if (x.label == .LABEL_REPEATED and packable(x) and l.featuresOf(x).is_packed) {
                var all: List(u8) = .empty;
                while (i < items.items.len and items.items[i].field == x) : (i += 1) try all.appendSlice(l.arena, items.items[i].value);
                try emit(l, &out, x, all.items, true);
            } else {
                try emit(l, &out, x, items.items[i].value, false);
                i += 1;
            }
        }
        return out.items;
    }

    fn fieldName(t: *Text, m: *const pb.DescriptorProto, type_name: []const u8) Error!*const Field {
        const l = t.o.l;
        if (try t.accept("[")) {
            var name: List(u8) = .empty;
            while (!t.tok.is("]")) {
                if (t.tok.kind != .identifier and !t.tok.is(".")) return t.fail("bad extension name in an option value", .{});
                try name.appendSlice(l.arena, t.tok.text);
                try t.advance();
            }
            try t.advance();
            if (name.items.len == 0) return t.fail("bad extension name in an option value", .{});
            const s = try l.lookup(t.o.file, t.scope, name.items, false) orelse return t.fail("extension \"{s}\" is not known", .{name.items});
            if (s.what != .extension or !std.mem.eql(u8, s.what.extension.extendee.?, type_name))
                return t.fail("\"{s}\" is not an extension of {s}", .{ name.items, type_name[1..] });
            return s.what.extension;
        }
        if (t.tok.kind != .identifier) return t.fail("expected a field name in an option value, found \"{s}\"", .{t.tok.text});
        const name = t.tok.text;
        try t.advance();
        for (m.field) |*x| {
            // A group goes by the name of its type.
            if (x.type == .TYPE_GROUP) {
                const own = x.type_name.?[(std.mem.lastIndexOfScalar(u8, x.type_name.?, '.') orelse 0) + 1 ..];
                if (std.mem.eql(u8, own, name) or std.mem.eql(u8, x.name.?, name)) return x;
            } else if (std.mem.eql(u8, x.name.?, name)) return x;
        }
        return t.fail("{s} has no field \"{s}\"", .{ type_name[1..], name });
    }

    /// `[type.googleapis.com/pkg.Type] { ... }`. False when it is an extension after all.
    fn any(t: *Text, m: *const pb.DescriptorProto, items: *List(Item)) Error!bool {
        const l = t.o.l;
        const lex = t.lex;
        const tok = t.tok;
        try t.advance();
        var url: List(u8) = .empty;
        while (!t.tok.is("]")) {
            if (t.tok.kind == .end) return t.fail("bad type URL in an option value", .{});
            try url.appendSlice(l.arena, t.tok.text);
            try t.advance();
        }
        const slash = std.mem.lastIndexOfScalar(u8, url.items, '/') orelse {
            t.lex = lex;
            t.tok = tok;
            return false;
        };
        try t.advance();
        const s = l.symbols.get(url.items[slash + 1 ..]);
        if (s == null or s.?.what != .message) return t.fail("\"{s}\" is not a known message", .{url.items[slash + 1 ..]});
        _ = try t.accept(":");
        const close: []const u8 = if (try t.accept("<")) ">" else blk: {
            try t.expect("{");
            break :blk "}";
        };
        const body = try t.message(try std.fmt.allocPrint(l.arena, ".{s}", .{s.?.name}), close);
        for ([_][]const u8{ "type_url", "value" }, [_][]const u8{ url.items, body }) |name, v| {
            const x = fieldByName(m, name) orelse return t.fail("Any has no {s}", .{name});
            try items.append(l.arena, .{ .field = x, .value = v });
        }
        if (!try t.accept(",")) _ = try t.accept(";");
        return true;
    }

    fn value(t: *Text, x: *const Field) Error![]const u8 {
        const l = t.o.l;
        if (isMessage(x)) {
            if (try t.accept("<")) return t.message(x.type_name.?, ">");
            try t.expect("{");
            return t.message(x.type_name.?, "}");
        }
        const negative = try t.accept("-");
        const tok = t.tok;
        switch (tok.kind) {
            .string => {
                if (negative) return t.fail("a string cannot be negative", .{});
                var s: List(u8) = .empty;
                while (t.tok.kind == .string) {
                    lexer.unquote(l.arena, &s, t.tok.text) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadEscape => return t.fail("bad escape in a string", .{}),
                    };
                    try t.advance();
                }
                return t.scalar(x, .{ .string = s.items }, true);
            },
            .identifier => {
                try t.advance();
                if (!negative) return t.scalar(x, .{ .word = tok.text }, true);
                if (std.ascii.eqlIgnoreCase(tok.text, "inf") or std.ascii.eqlIgnoreCase(tok.text, "infinity")) return t.scalar(x, .{ .float = -std.math.inf(f64) }, true);
                if (std.ascii.eqlIgnoreCase(tok.text, "nan")) return t.scalar(x, .{ .float = std.math.nan(f64) }, true);
                return t.fail("\"{s}\" cannot be negative", .{tok.text});
            },
            .integer, .float => {
                try t.advance();
                if ((x.type == .TYPE_FLOAT or x.type == .TYPE_DOUBLE) and tok.kind == .integer and tok.text.len > 1 and tok.text[0] == '0')
                    return t.fail("\"{s}\" needs a decimal number", .{x.name.?});
                if (tok.kind == .integer) if (lexer.integer(tok.text)) |v| return t.scalar(x, .{ .int = .{ .negative = negative, .magnitude = v } }, true);
                const v = std.fmt.parseFloat(f64, tok.text) catch return t.fail("bad number \"{s}\"", .{tok.text});
                return t.scalar(x, .{ .float = if (negative) -v else v }, true);
            },
            else => return t.fail("expected a value for \"{s}\", found \"{s}\"", .{ x.name.?, tok.text }),
        }
    }
};
