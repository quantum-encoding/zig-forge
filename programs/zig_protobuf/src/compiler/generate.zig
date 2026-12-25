//! Zig source for a linked file.

const std = @import("std");
const link = @import("link.zig");
const lexer = @import("lexer.zig");
const pb = @import("../google/protobuf/descriptor.pb.zig");

const Allocator = std.mem.Allocator;
const Linker = link.Linker;
const File = link.File;
const Field = pb.FieldDescriptorProto;
const Error = link.Error || std.Io.Writer.Error;
const id = std.zig.fmtId;
/// After a dot, and for the name of a field: there `zig fmt` leaves names like `bool` bare.
const memberId = std.zig.fmtIdP;
const quoted = std.zig.fmtString;

/// The files that come with the library, by the name they have in `runtime.google`.
pub const bundled = [_][]const u8{ "any", "api", "descriptor", "duration", "empty", "field_mask", "source_context", "struct", "timestamp", "type", "wrappers" };

pub fn bundledName(path: []const u8) ?[]const u8 {
    for (bundled) |b| {
        if (path.len == "google/protobuf/".len + b.len + ".proto".len and std.mem.startsWith(u8, path, "google/protobuf/") and
            std.mem.startsWith(u8, path["google/protobuf/".len..], b) and std.mem.endsWith(u8, path, ".proto")) return b;
    }
    return null;
}

pub fn outputPath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const stem = if (std.mem.endsWith(u8, path, ".proto")) path[0 .. path.len - ".proto".len] else path;
    return std.fmt.allocPrint(arena, "{s}.pb.zig", .{stem});
}

/// Names that Zig members got, by element: they differ from the .proto where a name is taken.
pub const Names = struct {
    arena: Allocator,
    /// Messages and enums by full name: "Outer.Inner", ready to be written.
    paths: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Fields, oneofs, services and extensions: the name alone, not quoted.
    members: std.AutoHashMapUnmanaged(*const anyopaque, []const u8) = .empty,
    /// Of a oneof, the name of its union type.
    unions: std.AutoHashMapUnmanaged(*const anyopaque, []const u8) = .empty,

    const Taken = std.StringHashMapUnmanaged(void);

    pub fn add(n: *Names, f: *const File) Error!void {
        var taken: Taken = .empty;
        const package = f.proto.package orelse "";
        for (f.proto.message_type) |*m| try n.message(&taken, package, "", m);
        for (f.proto.enum_type) |*e| try n.typeName(&taken, package, "", e.name.?);
        for (f.proto.service) |*s| try n.members.put(n.arena, s, try n.unique(&taken, s.name.?));
        for (f.proto.extension) |*x| try n.members.put(n.arena, x, try n.unique(&taken, x.name.?));
    }

    fn unique(n: *Names, taken: *Taken, wanted: []const u8) Error![]const u8 {
        var name = wanted;
        while (reserved(name) or taken.contains(name)) name = try std.fmt.allocPrint(n.arena, "{s}_", .{name});
        try taken.put(n.arena, name, {});
        return name;
    }

    fn reserved(name: []const u8) bool {
        if (name[0] != '_') return false;
        for ([_][]const u8{ "_unknown", "_pb", "_defaults", "_rt", "_file", "_service", "_methods" }) |r| if (std.mem.eql(u8, r, name)) return true;
        return name.len > 2 and name[1] == 'i' and std.mem.indexOfNone(u8, name[2..], "0123456789") == null;
    }

    fn typeName(n: *Names, taken: *Taken, scope: []const u8, outer: []const u8, name: []const u8) Error!void {
        const own = try std.fmt.allocPrint(n.arena, "{f}", .{memberId(try n.unique(taken, name))});
        const full = if (scope.len == 0) name else try std.fmt.allocPrint(n.arena, "{s}.{s}", .{ scope, name });
        try n.paths.put(n.arena, full, if (outer.len == 0) own else try std.fmt.allocPrint(n.arena, "{s}.{s}", .{ outer, own }));
    }

    fn message(n: *Names, siblings: *Taken, scope: []const u8, outer: []const u8, m: *const pb.DescriptorProto) Error!void {
        if (link.isMapEntry(m)) return;
        try n.typeName(siblings, scope, outer, m.name.?);
        const full = if (scope.len == 0) m.name.? else try std.fmt.allocPrint(n.arena, "{s}.{s}", .{ scope, m.name.? });
        const path = n.paths.get(full).?;
        var taken: Taken = .empty;
        // The members of a union are a namespace of their own.
        for (m.field) |*x| if (!inOneof(x)) try n.members.put(n.arena, x, try n.unique(&taken, x.name.?));
        for (m.field) |*x| if (inOneof(x)) try n.members.put(n.arena, x, x.name.?);
        for (m.oneof_decl) |*o| try n.members.put(n.arena, o, try n.unique(&taken, o.name.?));
        for (m.nested_type) |*t| try n.message(&taken, full, path, t);
        for (m.enum_type) |*e| try n.typeName(&taken, full, path, e.name.?);
        for (m.oneof_decl) |*o| {
            const camel = try link.jsonName(n.arena, try std.fmt.allocPrint(n.arena, "_{s}", .{o.name.?}));
            try n.unions.put(n.arena, o, try n.unique(&taken, if (camel.len == 0) "Oneof" else camel));
        }
        for (m.extension) |*x| try n.members.put(n.arena, x, try n.unique(&taken, x.name.?));
    }
};

/// Not `optional` in proto3, whose oneof is only in the descriptor.
fn inOneof(x: *const Field) bool {
    return x.oneof_index != null and x.proto3_optional != true;
}

pub const Style = struct {
    /// For the files of the library itself, which reach it by a relative path.
    inside_library: bool = false,
};

pub fn file(l: *Linker, names: *const Names, f: *const File, w: *std.Io.Writer, style: Style) Error!void {
    var g: Generator = .{ .l = l, .names = names, .f = f, .w = w, .style = style, .import_names = try l.arena.alloc(usize, l.files.items.len) };
    const path = f.proto.name.?;
    try w.print("// Generated by zprotoc from {f}. Do not edit.\n\nconst _rt = @import({s});\nconst _file = @This();\n", .{
        quoted(path), if (style.inside_library) "\"../../runtime.zig\"" else "\"protobuf\"",
    });
    // Numbered by place in this file, so that the output is the same whatever else is compiled.
    var count: usize = 0;
    for (f.visible.items) |file_index| {
        if (file_index == f.index) continue;
        const i = count;
        count += 1;
        g.import_names[file_index] = i;
        const dep = l.files.items[file_index].proto.name.?;
        if (!style.inside_library) if (bundledName(dep)) |b| {
            try w.print("const _i{d} = _rt.google.{f};\n", .{ i, memberId(b) });
            continue;
        };
        try w.print("const _i{d} = @import(\"", .{i});
        for (0..std.mem.count(u8, path, "/")) |_| try w.writeAll("../");
        try w.print("{f}\");\n", .{quoted(try outputPath(l.arena, dep))});
    }
    const package = f.proto.package orelse "";
    for (f.proto.message_type) |*m| try g.message(package, m, 0);
    for (f.proto.enum_type) |*e| try g.enumeration(package, e, 0);
    for (f.proto.extension) |*x| try g.extension(package, x, 0);
    for (f.proto.service) |*s| try g.service(package, s);
}

/// The one file to import: each generated file under the path of its .proto.
pub fn index(arena: Allocator, paths: []const []const u8, w: *std.Io.Writer) Error!void {
    try w.writeAll("// Generated by zprotoc. Do not edit.\n\n");
    for (paths) |p| try w.print("pub const {f} = @import(\"{f}\");\n", .{ id(p), quoted(try outputPath(arena, p)) });
}

const Generator = struct {
    l: *Linker,
    names: *const Names,
    f: *const File,
    w: *std.Io.Writer,
    style: Style,
    /// By index of file: the number in `_i<number>`.
    import_names: []usize,

    fn in(g: *Generator, depth: usize) Error!void {
        try g.w.splatByteAll(' ', 4 * depth);
    }

    fn line(g: *Generator, depth: usize, comptime fmt: []const u8, args: anytype) Error!void {
        try g.in(depth);
        try g.w.print(fmt ++ "\n", args);
    }

    fn typeRef(g: *Generator, name: []const u8) Error![]const u8 {
        const s = g.l.symbols.get(name[1..]).?;
        const path = g.names.paths.get(s.name).?;
        if (s.file == g.f.index) return std.fmt.allocPrint(g.l.arena, "_file.{s}", .{path});
        return std.fmt.allocPrint(g.l.arena, "_i{d}.{s}", .{ g.import_names[s.file], path });
    }

    fn element(g: *Generator, x: *const Field) Error![]const u8 {
        return switch (x.type.?) {
            .TYPE_DOUBLE => "f64",
            .TYPE_FLOAT => "f32",
            .TYPE_INT64, .TYPE_SINT64, .TYPE_SFIXED64 => "i64",
            .TYPE_UINT64, .TYPE_FIXED64 => "u64",
            .TYPE_INT32, .TYPE_SINT32, .TYPE_SFIXED32 => "i32",
            .TYPE_UINT32, .TYPE_FIXED32 => "u32",
            .TYPE_BOOL => "bool",
            .TYPE_STRING, .TYPE_BYTES => "[]const u8",
            else => g.typeRef(x.type_name.?),
        };
    }

    fn isMessage(x: *const Field) bool {
        return x.type == .TYPE_MESSAGE or x.type == .TYPE_GROUP;
    }

    fn mapOf(g: *Generator, x: *const Field) ?*const pb.DescriptorProto {
        if (x.type != .TYPE_MESSAGE) return null;
        const m = g.l.message(x.type_name.?);
        return if (link.isMapEntry(m)) m else null;
    }

    fn implicit(g: *Generator, x: *const Field) bool {
        return g.l.featuresOf(x).implicit and x.label == .LABEL_OPTIONAL and !isMessage(x);
    }

    /// Type and default of the member.
    fn member(g: *Generator, x: *const Field) Error![]const u8 {
        const a = g.l.arena;
        if (g.mapOf(x)) |m| return std.fmt.allocPrint(a, "_rt.Map({s}, {s}) = .{{}}", .{ try g.element(&m.field[0]), try g.element(&m.field[1]) });
        const e = try g.element(x);
        if (x.label == .LABEL_REPEATED) return std.fmt.allocPrint(a, "[]const {s} = &.{{}}", .{e});
        if (isMessage(x)) return std.fmt.allocPrint(a, "?*const {s} = null", .{e});
        if (!g.implicit(x)) return std.fmt.allocPrint(a, "?{s} = null", .{e});
        return switch (x.type.?) {
            .TYPE_BOOL => "bool = false",
            .TYPE_STRING, .TYPE_BYTES => "[]const u8 = \"\"",
            .TYPE_ENUM => std.fmt.allocPrint(a, "{s} = .{f}", .{ e, memberId(enumTag(g.l.enumeration(x.type_name.?).value[0].name.?)) }),
            else => std.fmt.allocPrint(a, "{s} = 0", .{e}),
        };
    }

    fn enumTag(name: []const u8) []const u8 {
        return if (std.mem.eql(u8, name, "_pb")) "_pb_" else name;
    }

    fn kind(g: *Generator, x: *const Field) []const u8 {
        if (g.l.isDelimited(x)) return "group";
        const tag = @tagName(x.type.?)["TYPE_".len..];
        const buf = g.l.arena.alloc(u8, tag.len) catch return tag;
        return std.ascii.lowerString(buf, tag);
    }

    /// One entry of `_pb.fields`, or the whole of an extension's.
    fn describe(g: *Generator, x: *const Field, name: []const u8, oneof: ?[]const u8) Error!void {
        const w = g.w;
        const features = g.l.featuresOf(x);
        try w.print(".{{ .number = {d}, .name = \"{f}\", .proto = \"{f}\", .json = \"{f}\"", .{ x.number.?, quoted(name), quoted(x.name.?), quoted(x.json_name.?) });
        if (g.mapOf(x)) |m| {
            const utf8 = g.l.featuresOf(&m.field[0]).utf8;
            try w.print(", .kind = .{f}, .card = .map, .key = .{f}", .{ memberId(g.kind(&m.field[1])), memberId(g.kind(&m.field[0])) });
            if (utf8 and (m.field[0].type == .TYPE_STRING or m.field[1].type == .TYPE_STRING)) try w.writeAll(", .utf8 = true");
        } else {
            try w.print(", .kind = .{f}", .{memberId(g.kind(x))});
            if (x.label == .LABEL_REPEATED) {
                try w.writeAll(", .card = .repeated");
                const scalar = !isMessage(x) and x.type != .TYPE_STRING and x.type != .TYPE_BYTES;
                if (scalar and features.is_packed) try w.writeAll(", .is_packed = true");
            } else if (features.required) {
                try w.writeAll(", .card = .required");
            } else if (g.implicit(x)) try w.writeAll(", .card = .implicit");
            if (x.type == .TYPE_STRING and features.utf8) try w.writeAll(", .utf8 = true");
            if (oneof) |o| try w.print(", .oneof = \"{f}\"", .{quoted(o)});
        }
        try w.writeAll(" }");
    }

    fn message(g: *Generator, scope: []const u8, m: *const pb.DescriptorProto, depth: usize) Error!void {
        const l = g.l;
        const w = g.w;
        const full = try l.join(scope, m.name.?);
        const path = g.names.paths.get(full).?;
        try w.writeByte('\n');
        try g.line(depth, "pub const {s} = struct {{", .{try lastPart(g.l.arena, path)});
        const real_oneofs = blk: {
            var n = m.oneof_decl.len;
            for (m.field) |*x| n -= @intFromBool(x.proto3_optional == true);
            break :blk m.oneof_decl[0..n];
        };
        for (m.field) |*x| if (!inOneof(x)) try g.line(depth + 1, "{f}: {s},", .{ memberId(g.names.members.get(x).?), try g.member(x) });
        for (real_oneofs) |*o| try g.line(depth + 1, "{f}: ?_file.{s}.{f} = null,", .{ memberId(g.names.members.get(o).?), path, memberId(g.names.unions.get(o).?) });
        try g.line(depth + 1, "/// Fields that the schema does not have, as they came; extensions among them.", .{});
        try g.line(depth + 1, "_unknown: []const u8 = \"\",\n", .{});

        try g.in(depth + 1);
        try w.print("pub const _pb: _rt.Message = .{{ .name = \"{f}\"", .{quoted(full)});
        if (m.options) |o| if (o.message_set_wire_format == true) try w.writeAll(", .message_set = true");
        if (m.field.len > 0) {
            const sorted = try l.arena.alloc(*const Field, m.field.len);
            for (sorted, m.field) |*s, *x| s.* = x;
            std.sort.block(*const Field, sorted, {}, struct {
                fn before(_: void, a: *const Field, b: *const Field) bool {
                    return a.number.? < b.number.?;
                }
            }.before);
            try w.writeAll(", .fields = &.{\n");
            for (sorted) |x| {
                try g.in(depth + 2);
                try g.describe(x, g.names.members.get(x).?, if (inOneof(x)) g.names.members.get(&m.oneof_decl[@intCast(x.oneof_index.?)]).? else null);
                try w.writeAll(",\n");
            }
            try g.line(depth + 1, "}} }};", .{});
        } else try w.writeAll(" };\n");

        try g.defaults(m, depth + 1);
        for (real_oneofs, 0..) |*o, i| {
            try w.writeByte('\n');
            try g.line(depth + 1, "pub const {f} = union(enum) {{", .{id(g.names.unions.get(o).?)});
            for (m.field) |*x| if (inOneof(x) and x.oneof_index.? == @as(i32, @intCast(i)))
                try g.line(depth + 2, "{f}: {s}{s},", .{ memberId(x.name.?), if (isMessage(x)) "*const " else "", try g.element(x) });
            try g.line(depth + 1, "}};", .{});
        }
        for (m.nested_type) |*n| if (!link.isMapEntry(n)) try g.message(full, n, depth + 1);
        for (m.enum_type) |*e| try g.enumeration(full, e, depth + 1);
        for (m.extension) |*x| try g.extension(full, x, depth + 1);
        try g.line(depth, "}};", .{});
    }

    /// `[default = …]` of proto2, for `msg.x orelse Msg._defaults.x`.
    fn defaults(g: *Generator, m: *const pb.DescriptorProto, depth: usize) Error!void {
        const w = g.w;
        var any = false;
        for (m.field) |*x| {
            const v = x.default_value orelse continue;
            if (!any) {
                try w.writeByte('\n');
                try g.line(depth, "/// What a field with a declared default stands for while it is null.", .{});
                try g.line(depth, "pub const _defaults = struct {{", .{});
                any = true;
            }
            try g.in(depth + 1);
            try w.print("pub const {f}: {s} = ", .{ id(g.names.members.get(x).?), try g.element(x) });
            switch (x.type.?) {
                .TYPE_STRING => try w.print("\"{f}\"", .{quoted(v)}),
                .TYPE_BYTES => {
                    var raw: std.ArrayList(u8) = .empty;
                    lexer.unquote(g.l.arena, &raw, try std.fmt.allocPrint(g.l.arena, "\"{s}\"", .{v})) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadEscape => unreachable, // written by parser.escape
                    };
                    try w.print("\"{f}\"", .{quoted(raw.items)});
                },
                .TYPE_ENUM => try w.print(".{f}", .{memberId(enumTag(v))}),
                .TYPE_FLOAT, .TYPE_DOUBLE => if (std.mem.endsWith(u8, v, "inf"))
                    try w.print("{s}_rt.inf", .{if (v[0] == '-') "-" else ""})
                else if (std.mem.eql(u8, v, "nan"))
                    try w.writeAll("_rt.nan")
                else if (std.mem.eql(u8, v, "-0"))
                    try w.writeAll("-0.0")
                else
                    try w.writeAll(v),
                else => try w.writeAll(v),
            }
            try w.writeAll(";\n");
        }
        if (any) try g.line(depth, "}};", .{});
    }

    fn enumeration(g: *Generator, scope: []const u8, e: *const pb.EnumDescriptorProto, depth: usize) Error!void {
        const l = g.l;
        const w = g.w;
        const full = try l.join(scope, e.name.?);
        const path = g.names.paths.get(full).?;
        try w.writeByte('\n');
        try g.line(depth, "pub const {s} = enum(i32) {{", .{try lastPart(g.l.arena, path)});
        var first: std.AutoHashMapUnmanaged(i32, []const u8) = .empty;
        for (e.value) |v| {
            const slot = try first.getOrPut(l.arena, v.number.?);
            if (slot.found_existing) continue;
            slot.value_ptr.* = v.name.?;
            try g.line(depth + 1, "{f} = {d},", .{ memberId(enumTag(v.name.?)), v.number.? });
        }
        try g.line(depth + 1, "_,\n", .{});
        for (e.value) |v| {
            const name = first.get(v.number.?).?;
            if (!std.mem.eql(u8, name, v.name.?)) try g.line(depth + 1, "pub const {f}: _file.{s} = .{f};", .{ id(enumTag(v.name.?)), path, memberId(enumTag(name)) });
        }
        try g.in(depth + 1);
        try w.print("pub const _pb: _rt.Enum = .{{ .name = \"{f}\"{s}, .values = &.{{\n", .{ quoted(full), if (l.featuresOf(e).closed) ", .closed = true" else "" });
        for (e.value) |v| try g.line(depth + 2, ".{{ .name = \"{f}\", .number = {d} }},", .{ quoted(v.name.?), v.number.? });
        try g.line(depth + 1, "}} }};", .{});
        try g.line(depth, "}};", .{});
    }

    fn extension(g: *Generator, scope: []const u8, x: *const Field, depth: usize) Error!void {
        const w = g.w;
        try w.writeByte('\n');
        const v = try g.member(x);
        try g.in(depth);
        try w.print("pub const {f} = _rt.Extension({s}, {s}, \"{f}\", ", .{
            id(g.names.members.get(x).?),          try g.typeRef(x.extendee.?), v[0..std.mem.indexOf(u8, v, " = ").?],
            quoted(try g.l.join(scope, x.name.?)),
        });
        try g.describe(x, "value", null);
        try w.writeAll(");\n");
    }

    fn service(g: *Generator, scope: []const u8, s: *const pb.ServiceDescriptorProto) Error!void {
        const w = g.w;
        const full = try g.l.join(scope, s.name.?);
        try w.print("\npub const {f} = struct {{\n    pub const _service = \"{f}\";\n", .{ id(g.names.members.get(s).?), quoted(full) });
        var taken: Names.Taken = .empty;
        var names: Names = .{ .arena = g.l.arena };
        const own = try g.l.arena.alloc([]const u8, s.method.len);
        for (s.method, own) |m, *name| {
            name.* = try names.unique(&taken, m.name.?);
            const how = if (m.client_streaming == true) (if (m.server_streaming == true) "bidi" else "client_stream") else if (m.server_streaming == true) "server_stream" else "unary";
            try w.print("    pub const {f} = _rt.Method({s}, {s}, \"/{f}/{f}\", .{s});\n", .{
                id(name.*), try g.typeRef(m.input_type.?), try g.typeRef(m.output_type.?), quoted(full), quoted(m.name.?), how,
            });
        }
        try w.writeAll("\n    pub const _methods = [_]type{");
        for (own, 0..) |name, i| try w.print("{s}{f}", .{ if (i > 0) ", " else if (own.len > 1) " " else "", id(name) });
        try w.writeAll(if (own.len > 1) " };\n};\n" else "};\n};\n");
    }
};

/// The last name of a path that may have quoted parts, as a declaration has it.
fn lastPart(arena: Allocator, path: []const u8) Error![]const u8 {
    if (path[path.len - 1] == '"') return path[std.mem.lastIndexOf(u8, path, "@\"").?..];
    return std.fmt.allocPrint(arena, "{f}", .{id(path[if (std.mem.lastIndexOfScalar(u8, path, '.')) |d| d + 1 else 0..])});
}
