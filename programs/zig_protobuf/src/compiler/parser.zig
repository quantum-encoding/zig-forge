//! One .proto file to a FileDescriptorProto. Names stay as written and options uninterpreted;
//! `link.zig` does the rest.

const std = @import("std");
const lexer = @import("lexer.zig");
const pb = @import("../google/protobuf/descriptor.pb.zig");
const float = @import("float.zig");

const Allocator = std.mem.Allocator;
const Token = lexer.Token;
const List = std.ArrayList;

pub const Error = error{ OutOfMemory, Syntax };

pub const Diagnostic = struct { line: u32 = 0, column: u32 = 0, message: []const u8 = "" };

/// As deep as protoc goes.
const max_nesting = 32;
const max_aggregate = 100;
pub const max_field = (1 << 29) - 1;
/// `extensions N to max` of a MessageSet, known only once the options are.
pub const max_marker = -1;

const Syntax = enum { proto2, proto3, editions };

pub fn parse(arena: Allocator, name: []const u8, src: []const u8, diagnostic: *Diagnostic) Error!pb.FileDescriptorProto {
    var p: Parser = .{ .arena = arena, .lex = .init(src), .out = diagnostic };
    try p.advance();
    return p.file(name);
}

const Parser = struct {
    arena: Allocator,
    lex: lexer.Lexer,
    out: *Diagnostic,
    tok: Token = undefined,
    syntax: Syntax = .proto2,
    /// The FileDescriptorProto's package, for nothing but group and map type names.
    depth: usize = 0,

    fn failAt(p: *Parser, t: Token, comptime fmt: []const u8, args: anytype) Error {
        p.out.* = .{ .line = t.line, .column = t.column, .message = try std.fmt.allocPrint(p.arena, fmt, args) };
        return error.Syntax;
    }

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return p.failAt(p.tok, fmt, args);
    }

    fn advance(p: *Parser) Error!void {
        p.tok = p.lex.next() catch {
            p.out.* = .{ .line = p.lex.line, .column = @truncate(p.lex.error_pos - p.lex.line_start + 1), .message = p.lex.message };
            return error.Syntax;
        };
    }

    fn accept(p: *Parser, text: []const u8) Error!bool {
        if (!p.tok.is(text)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, text: []const u8) Error!void {
        if (!try p.accept(text)) return p.fail("expected \"{s}\"", .{text});
    }

    fn identifier(p: *Parser, what: []const u8) Error![]const u8 {
        if (p.tok.kind != .identifier) return p.fail("expected {s}", .{what});
        const s = p.tok.text;
        try p.advance();
        return s;
    }

    /// `a.b.c`, with a leading dot when `absolute` allows one.
    fn dotted(p: *Parser, what: []const u8, absolute: bool) Error![]const u8 {
        var out: List(u8) = .empty;
        if (absolute and p.tok.is(".")) {
            try out.append(p.arena, '.');
            try p.advance();
        }
        while (true) {
            try out.appendSlice(p.arena, try p.identifier(what));
            if (!try p.accept(".")) return out.items;
            try out.append(p.arena, '.');
        }
    }

    fn string(p: *Parser) Error![]const u8 {
        if (p.tok.kind != .string) return p.fail("expected a string", .{});
        var out: List(u8) = .empty;
        while (p.tok.kind == .string) {
            lexer.unquote(p.arena, &out, p.tok.text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadEscape => return p.fail("bad escape in a string", .{}),
            };
            try p.advance();
        }
        return out.items;
    }

    fn unsigned(p: *Parser, max: u64, what: []const u8) Error!u64 {
        if (p.tok.kind != .integer) return p.fail("expected {s}", .{what});
        const v = lexer.integer(p.tok.text) orelse return p.fail("integer out of range", .{});
        if (v > max) return p.fail("integer out of range", .{});
        try p.advance();
        return v;
    }

    fn signed32(p: *Parser, what: []const u8) Error!i32 {
        if (try p.accept("-")) return @intCast(-@as(i64, @intCast(try p.unsigned(1 << 31, what))));
        return @intCast(try p.unsigned(std.math.maxInt(i32), what));
    }

    // ---- file ----

    fn file(p: *Parser, name: []const u8) Error!pb.FileDescriptorProto {
        var f: pb.FileDescriptorProto = .{ .name = name };
        if (p.tok.is("syntax") or p.tok.is("edition")) {
            const is_edition = p.tok.is("edition");
            try p.advance();
            try p.expect("=");
            const at = p.tok;
            const v = try p.string();
            try p.expect(";");
            if (is_edition) {
                p.syntax = .editions;
                f.syntax = "editions";
                f.edition = if (std.mem.eql(u8, v, "2023"))
                    .EDITION_2023
                else
                    return p.failAt(at, "edition \"{s}\" is not supported (only 2023 is)", .{v});
            } else if (std.mem.eql(u8, v, "proto3")) {
                p.syntax = .proto3;
                f.syntax = "proto3";
            } else if (!std.mem.eql(u8, v, "proto2")) return p.failAt(at, "unknown syntax \"{s}\"", .{v});
        }
        var deps: List([]const u8) = .empty;
        var public: List(i32) = .empty;
        var weak: List(i32) = .empty;
        var messages: List(pb.DescriptorProto) = .empty;
        var enums: List(pb.EnumDescriptorProto) = .empty;
        var services: List(pb.ServiceDescriptorProto) = .empty;
        var extensions: List(pb.FieldDescriptorProto) = .empty;
        var options: List(pb.UninterpretedOption) = .empty;
        while (p.tok.kind != .end) {
            if (try p.accept(";")) continue;
            if (try p.accept("import")) {
                if (try p.accept("public")) {
                    try public.append(p.arena, @intCast(deps.items.len));
                } else if (try p.accept("weak")) try weak.append(p.arena, @intCast(deps.items.len));
                const at = p.tok;
                const path = try p.string();
                for (deps.items) |d| if (std.mem.eql(u8, d, path)) return p.failAt(at, "\"{s}\" is imported twice", .{path});
                try deps.append(p.arena, path);
                try p.expect(";");
            } else if (p.tok.is("package")) {
                if (f.package != null) return p.fail("a second package", .{});
                try p.advance();
                f.package = try p.dotted("a package name", false);
                try p.expect(";");
            } else if (try p.accept("option")) {
                try options.append(p.arena, try p.option());
                try p.expect(";");
            } else if (try p.accept("message")) {
                try messages.append(p.arena, try p.message(try p.identifier("a message name")));
            } else if (try p.accept("enum")) {
                try enums.append(p.arena, try p.enumeration());
            } else if (try p.accept("service")) {
                try services.append(p.arena, try p.service());
            } else if (try p.accept("extend")) {
                try p.extend(&extensions, &messages);
            } else return p.fail("expected a top-level statement such as \"message\"", .{});
        }
        f.dependency = deps.items;
        f.public_dependency = public.items;
        f.weak_dependency = weak.items;
        f.message_type = messages.items;
        f.enum_type = enums.items;
        f.service = services.items;
        f.extension = extensions.items;
        if (options.items.len > 0) f.options = try p.box(pb.FileOptions, options.items);
        return f;
    }

    fn box(p: *Parser, comptime O: type, options: []const pb.UninterpretedOption) Error!*const O {
        const o = try p.arena.create(O);
        o.* = .{ .uninterpreted_option = options };
        return o;
    }

    // ---- options ----

    /// `name = value`.
    fn option(p: *Parser) Error!pb.UninterpretedOption {
        var parts: List(pb.UninterpretedOption.NamePart) = .empty;
        while (true) {
            if (try p.accept("(")) {
                try parts.append(p.arena, .{ .name_part = try p.dotted("an extension name", true), .is_extension = true });
                try p.expect(")");
            } else try parts.append(p.arena, .{ .name_part = try p.identifier("an option name"), .is_extension = false });
            if (!try p.accept(".")) break;
        }
        var o: pb.UninterpretedOption = .{ .name = parts.items };
        try p.expect("=");
        const negative = try p.accept("-");
        switch (p.tok.kind) {
            .identifier => {
                if (negative) {
                    if (p.tok.is("inf")) {
                        o.double_value = -std.math.inf(f64);
                    } else if (p.tok.is("nan")) {
                        o.double_value = std.math.nan(f64);
                    } else return p.fail("only a number, inf or nan can follow \"-\"", .{});
                } else o.identifier_value = p.tok.text;
                try p.advance();
            },
            .integer => {
                if (lexer.integer(p.tok.text)) |v| {
                    if (!negative) {
                        o.positive_int_value = v;
                    } else if (v <= 1 << 63) {
                        o.negative_int_value = @bitCast(0 -% v);
                    } else o.double_value = -@as(f64, @floatFromInt(v));
                } else {
                    const v = decimal(p.tok.text) orelse return p.fail("integer out of range", .{});
                    o.double_value = if (negative) -v else v;
                }
                try p.advance();
            },
            .float => {
                const v = decimal(p.tok.text) orelse return p.fail("bad number", .{});
                o.double_value = if (negative) -v else v;
                try p.advance();
            },
            .string => {
                if (negative) return p.fail("only a number can follow \"-\"", .{});
                o.string_value = try p.string();
            },
            .symbol => {
                if (negative or !p.tok.is("{")) return p.fail("expected an option value", .{});
                o.aggregate_value = try p.aggregate();
            },
            .end => return p.fail("expected an option value", .{}),
        }
        return o;
    }

    /// The tokens between the braces, with one space after each.
    fn aggregate(p: *Parser) Error![]const u8 {
        var out: List(u8) = .empty;
        var depth: usize = 0;
        try p.expect("{");
        while (true) {
            if (p.tok.kind == .end) return p.fail("end of file inside an option value", .{});
            if (p.tok.is("{")) {
                depth += 1;
                if (depth > max_aggregate) return p.fail("option values nested too deeply", .{});
            } else if (p.tok.is("}")) {
                if (depth == 0) break;
                depth -= 1;
            }
            try out.appendSlice(p.arena, p.tok.text);
            try out.append(p.arena, ' ');
            try p.advance();
        }
        try p.advance();
        return out.items;
    }

    /// `[ ... ]`, when there is one. `of` also takes `default` and `json_name`.
    fn bracketed(p: *Parser, of: ?*pb.FieldDescriptorProto) Error![]const pb.UninterpretedOption {
        var out: List(pb.UninterpretedOption) = .empty;
        if (!try p.accept("[")) return out.items;
        while (true) {
            if (of != null and p.tok.is("default")) {
                if (of.?.default_value != null) return p.fail("a second default", .{});
                try p.advance();
                try p.expect("=");
                of.?.default_value = try p.default(of.?);
            } else if (of != null and p.tok.is("json_name")) {
                if (of.?.json_name != null) return p.fail("a second json_name", .{});
                try p.advance();
                try p.expect("=");
                const at = p.tok;
                const s = try p.string();
                if (std.mem.indexOfScalar(u8, s, 0) != null) return p.failAt(at, "json_name cannot have an embedded null", .{});
                of.?.json_name = s;
            } else try out.append(p.arena, try p.option());
            if (!try p.accept(",")) break;
        }
        try p.expect("]");
        return out.items;
    }

    fn default(p: *Parser, f: *const pb.FieldDescriptorProto) Error![]const u8 {
        const t = f.type orelse {
            // A name: only an enum can have a default, which the linker checks.
            return p.identifier("the name of an enum value");
        };
        switch (t) {
            .TYPE_INT32, .TYPE_SINT32, .TYPE_SFIXED32, .TYPE_INT64, .TYPE_SINT64, .TYPE_SFIXED64 => {
                const bits: u64 = switch (t) {
                    .TYPE_INT32, .TYPE_SINT32, .TYPE_SFIXED32 => 1 << 31,
                    else => 1 << 63,
                };
                const negative = try p.accept("-");
                const v = try p.unsigned(if (negative) bits else bits - 1, "an integer");
                return std.fmt.allocPrint(p.arena, "{s}{d}", .{ if (negative and v != 0) "-" else "", v });
            },
            .TYPE_UINT32, .TYPE_FIXED32 => return std.fmt.allocPrint(p.arena, "{d}", .{try p.unsigned(std.math.maxInt(u32), "an integer")}),
            .TYPE_UINT64, .TYPE_FIXED64 => return std.fmt.allocPrint(p.arena, "{d}", .{try p.unsigned(std.math.maxInt(u64), "an integer")}),
            .TYPE_FLOAT, .TYPE_DOUBLE => {
                const negative = try p.accept("-");
                var v: f64 = undefined;
                if (p.tok.is("inf")) {
                    v = std.math.inf(f64);
                } else if (p.tok.is("nan")) {
                    v = std.math.nan(f64);
                } else if (p.tok.kind == .integer or p.tok.kind == .float) {
                    v = if (p.tok.kind == .integer and lexer.integer(p.tok.text) != null)
                        @floatFromInt(lexer.integer(p.tok.text).?)
                    else
                        decimal(p.tok.text) orelse return p.fail("bad number", .{});
                } else return p.fail("expected a number", .{});
                try p.advance();
                if (negative) v = -v;
                return if (t == .TYPE_FLOAT) float.shortFloat(p.arena, floatFromDouble(v)) else float.shortDouble(p.arena, v);
            },
            .TYPE_BOOL => {
                if (try p.accept("true")) return "true";
                if (try p.accept("false")) return "false";
                return p.fail("expected \"true\" or \"false\"", .{});
            },
            .TYPE_STRING => return p.string(),
            .TYPE_BYTES => return escape(p.arena, try p.string()),
            else => return p.fail("a message cannot have a default", .{}),
        }
    }

    // ---- messages ----

    const Body = struct {
        fields: List(pb.FieldDescriptorProto) = .empty,
        extensions: List(pb.FieldDescriptorProto) = .empty,
        nested: List(pb.DescriptorProto) = .empty,
        enums: List(pb.EnumDescriptorProto) = .empty,
        ranges: List(pb.DescriptorProto.ExtensionRange) = .empty,
        oneofs: List(pb.OneofDescriptorProto) = .empty,
        reserved: List(pb.DescriptorProto.ReservedRange) = .empty,
        reserved_names: List([]const u8) = .empty,
        options: List(pb.UninterpretedOption) = .empty,
    };

    fn message(p: *Parser, name: []const u8) Error!pb.DescriptorProto {
        if (p.depth >= max_nesting) return p.fail("messages nested too deeply", .{});
        p.depth += 1;
        defer p.depth -= 1;
        try p.expect("{");
        var b: Body = .{};
        while (!try p.accept("}")) {
            if (p.tok.kind == .end) return p.fail("end of file inside a message", .{});
            try p.messageStatement(&b);
        }
        // `optional` in proto3 is a oneof of one, after the written ones.
        for (b.fields.items) |*f| if (f.proto3_optional == true) {
            f.oneof_index = @intCast(b.oneofs.items.len);
            var synthetic = try std.fmt.allocPrint(p.arena, "{s}{s}", .{ if (std.mem.startsWith(u8, f.name.?, "_")) "" else "_", f.name.? });
            while (taken(&b, synthetic)) synthetic = try std.fmt.allocPrint(p.arena, "X{s}", .{synthetic});
            try b.oneofs.append(p.arena, .{ .name = synthetic });
        };
        return .{
            .name = name,
            .field = b.fields.items,
            .extension = b.extensions.items,
            .nested_type = b.nested.items,
            .enum_type = b.enums.items,
            .extension_range = b.ranges.items,
            .oneof_decl = b.oneofs.items,
            .reserved_range = b.reserved.items,
            .reserved_name = b.reserved_names.items,
            .options = if (b.options.items.len > 0) try p.box(pb.MessageOptions, b.options.items) else null,
        };
    }

    fn taken(b: *const Body, name: []const u8) bool {
        for (b.fields.items) |f| if (std.mem.eql(u8, f.name.?, name)) return true;
        for (b.oneofs.items) |o| if (std.mem.eql(u8, o.name.?, name)) return true;
        for (b.nested.items) |m| if (std.mem.eql(u8, m.name.?, name)) return true;
        for (b.enums.items) |e| if (std.mem.eql(u8, e.name.?, name)) return true;
        return false;
    }

    /// Keywords are not reserved: `message message = 1;` is a field of type `message`.
    fn messageStatement(p: *Parser, b: *Body) Error!void {
        if (try p.accept(";")) return;
        if (p.tok.is("message")) {
            try p.advance();
            try b.nested.append(p.arena, try p.message(try p.identifier("a message name")));
        } else if (p.tok.is("enum")) {
            try p.advance();
            try b.enums.append(p.arena, try p.enumeration());
        } else if (p.tok.is("extensions")) {
            try p.advance();
            try p.extensionRanges(b);
        } else if (p.tok.is("reserved")) {
            try p.advance();
            try p.reserved(pb.DescriptorProto.ReservedRange, &b.reserved, &b.reserved_names);
        } else if (p.tok.is("extend")) {
            try p.advance();
            try p.extend(&b.extensions, &b.nested);
        } else if (p.tok.is("option")) {
            try p.advance();
            try b.options.append(p.arena, try p.option());
            try p.expect(";");
        } else if (p.tok.is("oneof")) {
            try p.advance();
            try p.oneof(b);
        } else try p.field(&b.fields, &b.nested, .message);
    }

    fn oneof(p: *Parser, b: *Body) Error!void {
        const index: i32 = @intCast(b.oneofs.items.len);
        const name = try p.identifier("a oneof name");
        try p.expect("{");
        var options: List(pb.UninterpretedOption) = .empty;
        const first = b.fields.items.len;
        while (!try p.accept("}")) {
            if (try p.accept("option")) {
                try options.append(p.arena, try p.option());
                try p.expect(";");
                continue;
            }
            for ([_][]const u8{ "required", "optional", "repeated" }) |w| if (p.tok.is(w))
                return p.fail("fields in a oneof have no label", .{});
            try p.field(&b.fields, &b.nested, .oneof);
            b.fields.items[b.fields.items.len - 1].oneof_index = index;
        }
        if (b.fields.items.len == first) return p.fail("oneof {s} has no fields", .{name});
        try b.oneofs.append(p.arena, .{ .name = name, .options = if (options.items.len > 0) try p.box(pb.OneofOptions, options.items) else null });
    }

    const scalars = std.StaticStringMap(pb.FieldDescriptorProto.Type).initComptime(.{
        .{ "double", .TYPE_DOUBLE },     .{ "float", .TYPE_FLOAT },     .{ "int64", .TYPE_INT64 },     .{ "uint64", .TYPE_UINT64 },
        .{ "int32", .TYPE_INT32 },       .{ "fixed64", .TYPE_FIXED64 }, .{ "fixed32", .TYPE_FIXED32 }, .{ "bool", .TYPE_BOOL },
        .{ "string", .TYPE_STRING },     .{ "bytes", .TYPE_BYTES },     .{ "uint32", .TYPE_UINT32 },   .{ "sfixed32", .TYPE_SFIXED32 },
        .{ "sfixed64", .TYPE_SFIXED64 }, .{ "sint32", .TYPE_SINT32 },   .{ "sint64", .TYPE_SINT64 },
    });

    /// Sets `type` or `type_name`.
    fn typeName(p: *Parser, f: *pb.FieldDescriptorProto) Error!void {
        if (p.tok.kind == .identifier) if (scalars.get(p.tok.text)) |t| {
            f.type = t;
            return p.advance();
        };
        f.type_name = try p.dotted("a type name", true);
    }

    fn field(p: *Parser, out: *List(pb.FieldDescriptorProto), nested: *List(pb.DescriptorProto), where: enum { message, oneof, extend }) Error!void {
        var f: pb.FieldDescriptorProto = .{ .label = .LABEL_OPTIONAL };
        const at = p.tok;
        var labelled = true;
        if (p.tok.is("optional")) {
            if (p.syntax == .editions) return p.fail("\"optional\" is not used in editions: fields have presence by default", .{});
            if (p.syntax == .proto3) f.proto3_optional = true;
        } else if (p.tok.is("required")) {
            if (p.syntax == .editions) return p.fail("\"required\" is not used in editions: use features.field_presence", .{});
            if (p.syntax == .proto3) return p.fail("required fields are not allowed in proto3", .{});
            f.label = .LABEL_REQUIRED;
        } else if (p.tok.is("repeated")) {
            f.label = .LABEL_REPEATED;
        } else labelled = false;
        if (labelled) try p.advance();

        if (p.tok.is("map")) {
            const map_at = p.tok;
            try p.advance();
            if (try p.accept("<")) {
                if (labelled) return p.failAt(at, "a map field has no label", .{});
                if (where == .oneof) return p.failAt(map_at, "a map cannot be in a oneof", .{});
                if (where == .extend) return p.failAt(map_at, "a map cannot be an extension", .{});
                return p.mapField(out, nested);
            }
            // A message type whose name starts with "map".
            var name: List(u8) = .empty;
            try name.appendSlice(p.arena, "map");
            while (try p.accept(".")) {
                try name.append(p.arena, '.');
                try name.appendSlice(p.arena, try p.identifier("a type name"));
            }
            f.type_name = name.items;
        } else if (p.tok.is("group")) {
            if (p.syntax == .proto3) return p.fail("groups are not allowed in proto3", .{});
            if (p.syntax == .editions) return p.fail("groups are not used in editions: use features.message_encoding = DELIMITED", .{});
            if (!labelled and where != .oneof) return p.failAt(at, "expected \"required\", \"optional\" or \"repeated\"", .{});
            try p.advance();
            f.type = .TYPE_GROUP;
        } else try p.typeName(&f);
        if (!labelled and p.syntax == .proto2 and where != .oneof) return p.failAt(at, "expected \"required\", \"optional\" or \"repeated\"", .{});

        const name_at = p.tok;
        const name = try p.identifier("a field name");
        f.name = name;
        try p.expect("=");
        f.number = @intCast(try p.unsigned(std.math.maxInt(i32), "a field number"));
        const options = try p.bracketed(&f);
        if (options.len > 0) f.options = try p.box(pb.FieldOptions, options);
        if (f.type == .TYPE_GROUP) {
            if (!std.ascii.isUpper(name[0])) return p.failAt(name_at, "a group name starts with a capital letter", .{});
            f.name = try std.ascii.allocLowerString(p.arena, name);
            f.type_name = name;
            try nested.append(p.arena, try p.message(name));
        } else try p.expect(";");
        try out.append(p.arena, f);
    }

    fn mapField(p: *Parser, out: *List(pb.FieldDescriptorProto), nested: *List(pb.DescriptorProto)) Error!void {
        const sub = try p.arena.alloc(pb.FieldDescriptorProto, 2);
        sub[0] = .{ .name = "key", .number = 1, .label = .LABEL_OPTIONAL };
        sub[1] = .{ .name = "value", .number = 2, .label = .LABEL_OPTIONAL };
        try p.typeName(&sub[0]);
        try p.expect(",");
        try p.typeName(&sub[1]);
        try p.expect(">");
        const name = try p.identifier("a field name");
        var f: pb.FieldDescriptorProto = .{ .label = .LABEL_REPEATED, .name = name, .type = .TYPE_MESSAGE };
        f.type_name = try entryName(p.arena, name);
        try p.expect("=");
        f.number = @intCast(try p.unsigned(std.math.maxInt(i32), "a field number"));
        const options = try p.bracketed(&f);
        if (options.len > 0) f.options = try p.box(pb.FieldOptions, options);
        try p.expect(";");
        // Features of a map are those of its keys and values.
        var features: List(pb.UninterpretedOption) = .empty;
        for (options) |u| if (!u.name[0].is_extension.? and std.mem.eql(u8, u.name[0].name_part.?, "features")) try features.append(p.arena, u);
        if (features.items.len > 0) for (sub) |*x| {
            x.options = try p.box(pb.FieldOptions, features.items);
        };
        const o = try p.arena.create(pb.MessageOptions);
        o.* = .{ .map_entry = true };
        try nested.append(p.arena, .{ .name = f.type_name, .field = sub, .options = o });
        try out.append(p.arena, f);
    }

    fn extend(p: *Parser, out: *List(pb.FieldDescriptorProto), nested: *List(pb.DescriptorProto)) Error!void {
        const extendee = try p.dotted("a message name", true);
        try p.expect("{");
        const first = out.items.len;
        while (!try p.accept("}")) {
            if (p.tok.kind == .end) return p.fail("end of file inside \"extend\"", .{});
            try p.field(out, nested, .extend);
            const f = &out.items[out.items.len - 1];
            f.extendee = extendee;
        }
        if (out.items.len == first) return p.fail("\"extend\" has no fields", .{});
    }

    fn extensionRanges(p: *Parser, b: *Body) Error!void {
        const first = b.ranges.items.len;
        while (true) {
            const start: i32 = @intCast(try p.unsigned(max_field, "a field number"));
            var end = start;
            if (try p.accept("to")) {
                end = if (try p.accept("max")) max_marker else @intCast(try p.unsigned(std.math.maxInt(i32) - 1, "a field number"));
            }
            try b.ranges.append(p.arena, .{ .start = start, .end = if (end == max_marker) end else end + 1 });
            if (!try p.accept(",")) break;
        }
        const options = try p.bracketed(null);
        if (options.len > 0) for (b.ranges.items[first..]) |*r| {
            r.options = try p.box(pb.ExtensionRangeOptions, options);
        };
        try p.expect(";");
    }

    /// Message ranges end after the last number, enum ranges at it.
    fn reserved(p: *Parser, comptime R: type, ranges: *List(R), names: *List([]const u8)) Error!void {
        const of_enum = R == pb.EnumDescriptorProto.EnumReservedRange;
        if (p.tok.kind == .string) {
            if (p.syntax == .editions) return p.fail("reserved names are written without quotes in editions", .{});
            while (true) {
                try names.append(p.arena, try p.string());
                if (!try p.accept(",")) break;
            }
        } else if (p.tok.kind == .identifier) {
            if (p.syntax != .editions) return p.fail("reserved names are written in quotes, except in editions", .{});
            while (true) {
                try names.append(p.arena, try p.identifier("a name"));
                if (!try p.accept(",")) break;
            }
        } else while (true) {
            const start = if (of_enum) try p.signed32("a number") else @as(i32, @intCast(try p.unsigned(std.math.maxInt(i32) - 1, "a field number")));
            var end = start;
            if (try p.accept("to")) {
                end = if (try p.accept("max"))
                    (if (of_enum) std.math.maxInt(i32) else max_field)
                else if (of_enum) try p.signed32("a number") else @intCast(try p.unsigned(std.math.maxInt(i32) - 1, "a field number"));
            }
            try ranges.append(p.arena, .{ .start = start, .end = if (of_enum) end else end + 1 });
            if (!try p.accept(",")) break;
        }
        try p.expect(";");
    }

    // ---- enums and services ----

    fn enumeration(p: *Parser) Error!pb.EnumDescriptorProto {
        var e: pb.EnumDescriptorProto = .{ .name = try p.identifier("an enum name") };
        var values: List(pb.EnumValueDescriptorProto) = .empty;
        var ranges: List(pb.EnumDescriptorProto.EnumReservedRange) = .empty;
        var names: List([]const u8) = .empty;
        var options: List(pb.UninterpretedOption) = .empty;
        try p.expect("{");
        while (!try p.accept("}")) {
            if (try p.accept(";")) continue;
            if (p.tok.is("option")) {
                try p.advance();
                try options.append(p.arena, try p.option());
                try p.expect(";");
            } else if (p.tok.is("reserved")) {
                try p.advance();
                try p.reserved(pb.EnumDescriptorProto.EnumReservedRange, &ranges, &names);
            } else {
                var v: pb.EnumValueDescriptorProto = .{ .name = try p.identifier("the name of an enum value") };
                try p.expect("=");
                v.number = try p.signed32("a number");
                const o = try p.bracketed(null);
                if (o.len > 0) v.options = try p.box(pb.EnumValueOptions, o);
                try p.expect(";");
                try values.append(p.arena, v);
            }
        }
        if (values.items.len == 0) return p.fail("enum {s} has no values", .{e.name.?});
        e.value = values.items;
        e.reserved_range = ranges.items;
        e.reserved_name = names.items;
        if (options.items.len > 0) e.options = try p.box(pb.EnumOptions, options.items);
        return e;
    }

    fn service(p: *Parser) Error!pb.ServiceDescriptorProto {
        var s: pb.ServiceDescriptorProto = .{ .name = try p.identifier("a service name") };
        var methods: List(pb.MethodDescriptorProto) = .empty;
        var options: List(pb.UninterpretedOption) = .empty;
        try p.expect("{");
        while (!try p.accept("}")) {
            if (try p.accept(";")) continue;
            if (try p.accept("option")) {
                try options.append(p.arena, try p.option());
                try p.expect(";");
                continue;
            }
            try p.expect("rpc");
            var m: pb.MethodDescriptorProto = .{ .name = try p.identifier("a method name") };
            try p.expect("(");
            if (try p.accept("stream")) m.client_streaming = true;
            m.input_type = try p.dotted("a message name", true);
            try p.expect(")");
            try p.expect("returns");
            try p.expect("(");
            if (try p.accept("stream")) m.server_streaming = true;
            m.output_type = try p.dotted("a message name", true);
            try p.expect(")");
            var mo: List(pb.UninterpretedOption) = .empty;
            if (try p.accept("{")) {
                while (!try p.accept("}")) {
                    if (try p.accept(";")) continue;
                    try p.expect("option");
                    try mo.append(p.arena, try p.option());
                    try p.expect(";");
                }
                m.options = try p.box(pb.MethodOptions, mo.items);
            } else try p.expect(";");
            try methods.append(p.arena, m);
        }
        s.method = methods.items;
        if (options.items.len > 0) s.options = try p.box(pb.ServiceOptions, options.items);
        return s;
    }
};

fn decimal(text: []const u8) ?f64 {
    if (text.len > 1 and text[0] == '0' and (lexer.isDigit(text[1]) or text[1] | 0x20 == 'x')) return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

/// A double that is too large becomes infinite, as in C++.
pub fn floatFromDouble(v: f64) f32 {
    return @floatCast(v);
}

fn entryName(arena: Allocator, name: []const u8) Error![]const u8 {
    var out: List(u8) = .empty;
    var up = true;
    for (name) |c| {
        if (c == '_') {
            up = true;
        } else {
            try out.append(arena, if (up) std.ascii.toUpper(c) else c);
            up = false;
        }
    }
    try out.appendSlice(arena, "Entry");
    return out.items;
}

/// As absl::CEscape: what a bytes default is stored as.
pub fn escape(arena: Allocator, s: []const u8) Error![]const u8 {
    var out: List(u8) = .empty;
    for (s) |c| switch (c) {
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        '"', '\'', '\\' => try out.appendSlice(arena, &.{ '\\', c }),
        else => if (c < 0x20 or c >= 0x7f)
            try out.appendSlice(arena, &.{ '\\', '0' + (c >> 6), '0' + (c >> 3 & 7), '0' + (c & 7) })
        else
            try out.append(arena, c),
    };
    return out.items;
}
