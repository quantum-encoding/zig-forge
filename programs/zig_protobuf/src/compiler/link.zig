//! Loads files and what they import, gives every name its meaning, interprets options and
//! checks the rules of the language. What comes out equals protoc's FileDescriptorSet.

const std = @import("std");
const parser = @import("parser.zig");
const pb = @import("../google/protobuf/descriptor.pb.zig");
const Options = @import("options.zig").Options;
const check = @import("check.zig");

const Allocator = std.mem.Allocator;
const List = std.ArrayList;

pub const Error = error{
    OutOfMemory,
    /// `Linker.problem` says what is wrong.
    Invalid,
};

pub const Problem = struct {
    file: []const u8 = "",
    /// 0: the whole file, or an element that `message` names.
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8 = "",
};

/// Where files come from. Null: there is no such file.
pub const Source = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) error{OutOfMemory}!?[]const u8,
};

pub const descriptor_path = "google/protobuf/descriptor.proto";

const max_import_depth = 100;

pub const Symbol = struct {
    file: u32,
    /// Without a leading dot.
    name: []const u8,
    what: union(enum) {
        package,
        message: *pb.DescriptorProto,
        enumeration: *pb.EnumDescriptorProto,
        value: *pb.EnumValueDescriptorProto,
        field: *pb.FieldDescriptorProto,
        extension: *pb.FieldDescriptorProto,
        oneof,
        service,
        method,
    },

    fn isAggregate(s: Symbol) bool {
        return switch (s.what) {
            .package, .message, .enumeration, .service => true,
            else => false,
        };
    }

    fn isType(s: Symbol) bool {
        return switch (s.what) {
            .message, .enumeration => true,
            else => false,
        };
    }
};

pub const Features = struct {
    implicit: bool = false,
    required: bool = false,
    closed: bool = true,
    is_packed: bool = false,
    utf8: bool = false,
    delimited: bool = false,
    json_strict: bool = false,

    fn of(syntax: ?[]const u8) Features {
        const s = syntax orelse return .{};
        if (std.mem.eql(u8, s, "proto3")) return .{ .implicit = true, .closed = false, .is_packed = true, .utf8 = true, .json_strict = true };
        if (std.mem.eql(u8, s, "editions")) return .{ .closed = false, .is_packed = true, .utf8 = true, .json_strict = true };
        return .{};
    }

    /// With what `set` changes.
    pub fn with(f: Features, set: ?*const pb.FeatureSet) Features {
        const s = set orelse return f;
        var out = f;
        if (s.field_presence) |v| {
            out.implicit = v == .IMPLICIT;
            out.required = v == .LEGACY_REQUIRED;
        }
        if (s.enum_type) |v| out.closed = v == .CLOSED;
        if (s.repeated_field_encoding) |v| out.is_packed = v == .PACKED;
        if (s.utf8_validation) |v| out.utf8 = v == .VERIFY;
        if (s.message_encoding) |v| out.delimited = v == .DELIMITED;
        if (s.json_format) |v| out.json_strict = v == .ALLOW;
        return out;
    }
};

pub const File = struct {
    index: u32,
    proto: *pb.FileDescriptorProto,
    features: Features = .{},
    /// Files whose names this one may use: itself, its imports, and what those import publicly.
    visible: List(u32) = .empty,

    pub fn syntax(f: *const File) enum { proto2, proto3, editions } {
        const s = f.proto.syntax orelse return .proto2;
        return if (std.mem.eql(u8, s, "proto3")) .proto3 else .editions;
    }
};

pub const Linker = struct {
    arena: Allocator,
    source: Source,
    problem: Problem = .{},
    /// Every file after those it imports.
    files: List(*File) = .empty,
    by_name: std.StringHashMapUnmanaged(*File) = .empty,
    symbols: std.StringHashMapUnmanaged(Symbol) = .empty,
    /// By extendee and number.
    extensions: std.StringHashMapUnmanaged(*pb.FieldDescriptorProto) = .empty,
    /// Of fields and enums whose options are interpreted.
    features: std.AutoHashMapUnmanaged(*const anyopaque, Features) = .empty,
    loading: List([]const u8) = .empty,
    current: []const u8 = "",

    pub fn init(arena: Allocator, source: Source) Linker {
        return .{ .arena = arena, .source = source };
    }

    pub fn fail(l: *Linker, comptime fmt: []const u8, args: anytype) Error {
        l.problem = .{ .file = l.current, .message = try std.fmt.allocPrint(l.arena, fmt, args) };
        return error.Invalid;
    }

    /// Loads, links and checks `path` and everything it imports.
    pub fn add(l: *Linker, path: []const u8) Error!*File {
        // Options are messages of descriptor.proto, whether or not a file imports it.
        if (l.files.items.len == 0 and !std.mem.eql(u8, path, descriptor_path)) _ = try l.load(descriptor_path);
        return l.load(path);
    }

    fn load(l: *Linker, path: []const u8) Error!*File {
        if (l.by_name.get(path)) |f| return f;
        for (l.loading.items) |p| if (std.mem.eql(u8, p, path)) return l.fail("import cycle through \"{s}\"", .{path});
        if (l.loading.items.len >= max_import_depth) return l.fail("imports nested too deeply", .{});
        if (!goodPath(path)) return l.fail("\"{s}\" is not a path that can be imported", .{path});
        const src = try l.source.readFn(l.source.context, l.arena, path) orelse return l.fail("\"{s}\" was not found", .{path});
        const outer = l.current;
        l.current = path;
        defer l.current = outer;
        try l.loading.append(l.arena, path);

        var d: parser.Diagnostic = .{};
        const proto = try l.arena.create(pb.FileDescriptorProto);
        proto.* = parser.parse(l.arena, path, src, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {
                l.problem = .{ .file = path, .line = d.line, .column = d.column, .message = d.message };
                return error.Invalid;
            },
        };

        const f = try l.arena.create(File);
        f.* = .{ .index = 0, .proto = proto };
        for (proto.dependency) |dep| {
            const g = try l.load(dep);
            try l.see(f, g.index);
            for (g.proto.public_dependency) |i| {
                try l.seePublic(f, l.by_name.get(g.proto.dependency[@intCast(i)]).?);
            }
        }
        f.index = @intCast(l.files.items.len);
        try f.visible.append(l.arena, f.index);
        try l.files.append(l.arena, f);
        try l.by_name.put(l.arena, path, f);
        _ = l.loading.pop();

        try l.link(f);
        return f;
    }

    fn see(l: *Linker, f: *File, index: u32) Error!void {
        if (std.mem.indexOfScalar(u32, f.visible.items, index) == null) try f.visible.append(l.arena, index);
    }

    fn seePublic(l: *Linker, f: *File, g: *File) Error!void {
        if (std.mem.indexOfScalar(u32, f.visible.items, g.index) != null) return;
        try l.see(f, g.index);
        for (g.proto.public_dependency) |i| try l.seePublic(f, l.by_name.get(g.proto.dependency[@intCast(i)]).?);
    }

    fn link(l: *Linker, f: *File) Error!void {
        const package = f.proto.package orelse "";
        if (package.len > 0) try l.definePackage(f, package);
        for (mut(f.proto.message_type)) |*m| try l.defineMessage(f, package, m);
        for (mut(f.proto.enum_type)) |*e| try l.defineEnum(f, package, e);
        for (mut(f.proto.extension)) |*x| _ = try l.define(f, package, x.name.?, .{ .extension = x });
        for (mut(f.proto.service)) |*s| {
            const name = try l.define(f, package, s.name.?, .service);
            for (s.method) |m| _ = try l.define(f, name, m.name.?, .method);
        }

        for (mut(f.proto.message_type)) |*m| try l.resolveMessage(f, try l.join(package, m.name.?), m);
        for (mut(f.proto.extension)) |*x| try l.resolveField(f, package, x);
        for (mut(f.proto.service)) |*s| for (mut(s.method)) |*m| {
            const scope = try l.join(package, s.name.?);
            m.input_type = try l.methodType(f, scope, m.input_type.?);
            m.output_type = try l.methodType(f, scope, m.output_type.?);
        };

        var o: Options = .{ .l = l, .file = f };
        try o.interpretFile();
        try l.setFeatures(f);
        o.round = .custom;
        try o.interpretFile();
        try l.setFeatures(f);
        try o.checkTargets();
        try check.file(l, f);
    }

    // ---- names ----

    pub fn join(l: *Linker, scope: []const u8, name: []const u8) Error![]const u8 {
        return if (scope.len == 0) name else std.fmt.allocPrint(l.arena, "{s}.{s}", .{ scope, name });
    }

    fn definePackage(l: *Linker, f: *File, package: []const u8) Error!void {
        if (package.len > 511) return l.fail("the name of the package is too long", .{});
        var end: usize = 0;
        while (end < package.len) {
            end = std.mem.indexOfScalarPos(u8, package, end + 1, '.') orelse package.len;
            const name = package[0..end];
            const slot = try l.symbols.getOrPut(l.arena, name);
            if (!slot.found_existing) {
                slot.value_ptr.* = .{ .file = f.index, .name = name, .what = .package };
            } else if (slot.value_ptr.what != .package) return l.fail("\"{s}\" is already defined, as something other than a package", .{name});
        }
    }

    fn define(l: *Linker, f: *File, scope: []const u8, name: []const u8, what: @FieldType(Symbol, "what")) Error![]const u8 {
        const full = try l.join(scope, name);
        if (full.len > std.math.maxInt(u16)) return l.fail("name too long: \"{s}...\"", .{full[0..40]});
        const slot = try l.symbols.getOrPut(l.arena, full);
        if (slot.found_existing) return l.fail("\"{s}\" is already defined in \"{s}\"", .{ full, l.files.items[slot.value_ptr.file].proto.name.? });
        slot.value_ptr.* = .{ .file = f.index, .name = full, .what = what };
        return full;
    }

    fn defineMessage(l: *Linker, f: *File, scope: []const u8, m: *pb.DescriptorProto) Error!void {
        const name = try l.define(f, scope, m.name.?, .{ .message = m });
        for (mut(m.oneof_decl)) |o| _ = try l.define(f, name, o.name.?, .oneof);
        for (mut(m.field)) |*x| _ = try l.define(f, name, x.name.?, .{ .field = x });
        for (mut(m.nested_type)) |*n| try l.defineMessage(f, name, n);
        for (mut(m.enum_type)) |*e| try l.defineEnum(f, name, e);
        for (mut(m.extension)) |*x| _ = try l.define(f, name, x.name.?, .{ .extension = x });
    }

    /// The values of an enum are its siblings, not its children.
    fn defineEnum(l: *Linker, f: *File, scope: []const u8, e: *pb.EnumDescriptorProto) Error!void {
        _ = try l.define(f, scope, e.name.?, .{ .enumeration = e });
        for (mut(e.value)) |*v| _ = try l.define(f, scope, v.name.?, .{ .value = v });
    }

    /// `name` as `f` may see it.
    fn find(l: *const Linker, f: *const File, name: []const u8) ?Symbol {
        const s = l.symbols.get(name) orelse return null;
        if (s.what != .package) return if (std.mem.indexOfScalar(u32, f.visible.items, s.file) != null) s else null;
        for (f.visible.items) |i| {
            const p = l.files.items[i].proto.package orelse continue;
            if (std.mem.startsWith(u8, p, name) and (p.len == name.len or p[name.len] == '.')) return s;
        }
        return null;
    }

    /// From the innermost scope outwards, as in C++: the first part of the name decides where.
    pub fn lookup(l: *Linker, f: *const File, scope: []const u8, name: []const u8, only_types: bool) Error!?Symbol {
        if (name[0] == '.') return l.find(f, name[1..]);
        const dot = std.mem.indexOfScalar(u8, name, '.');
        const first = name[0 .. dot orelse name.len];
        var s = scope;
        while (true) {
            const at = try l.join(s, first);
            if (l.find(f, at)) |found| {
                if (dot) |d| {
                    if (found.isAggregate()) return l.find(f, try std.mem.concat(l.arena, u8, &.{ at, name[d..] }));
                } else if (!only_types or found.isType()) return found;
            }
            if (s.len == 0) return null;
            s = s[0 .. std.mem.lastIndexOfScalar(u8, s, '.') orelse 0];
        }
    }

    /// By a resolved name, ".a.b".
    pub fn message(l: *const Linker, name: []const u8) *pb.DescriptorProto {
        return l.symbols.get(name[1..]).?.what.message;
    }

    pub fn enumeration(l: *const Linker, name: []const u8) *pb.EnumDescriptorProto {
        return l.symbols.get(name[1..]).?.what.enumeration;
    }

    fn resolveMessage(l: *Linker, f: *File, name: []const u8, m: *pb.DescriptorProto) Error!void {
        for (mut(m.field)) |*x| try l.resolveField(f, name, x);
        for (mut(m.extension)) |*x| try l.resolveField(f, name, x);
        for (mut(m.nested_type)) |*n| try l.resolveMessage(f, try l.join(name, n.name.?), n);
    }

    fn resolveField(l: *Linker, f: *File, scope: []const u8, x: *pb.FieldDescriptorProto) Error!void {
        if (x.json_name == null) x.json_name = try jsonName(l.arena, x.name.?);
        if (x.type_name) |written| {
            const s = try l.lookup(f, scope, written, true) orelse
                return l.fail("{s}.{s}: \"{s}\" is not defined", .{ scope, x.name.?, written });
            switch (s.what) {
                .message => if (x.type == null) {
                    x.type = .TYPE_MESSAGE;
                },
                .enumeration => x.type = .TYPE_ENUM,
                else => return l.fail("{s}.{s}: \"{s}\" is not a type", .{ scope, x.name.?, written }),
            }
            x.type_name = try std.fmt.allocPrint(l.arena, ".{s}", .{s.name});
        }
        if (x.extendee) |written| {
            const s = try l.lookup(f, scope, written, false) orelse
                return l.fail("{s}.{s}: \"{s}\" is not defined", .{ scope, x.name.?, written });
            if (s.what != .message) return l.fail("{s}.{s}: \"{s}\" is not a message", .{ scope, x.name.?, written });
            x.extendee = try std.fmt.allocPrint(l.arena, ".{s}", .{s.name});
        }
    }

    fn methodType(l: *Linker, f: *File, scope: []const u8, written: []const u8) Error![]const u8 {
        const s = try l.lookup(f, scope, written, false) orelse return l.fail("{s}: \"{s}\" is not defined", .{ scope, written });
        if (s.what != .message) return l.fail("{s}: \"{s}\" is not a message", .{ scope, written });
        return std.fmt.allocPrint(l.arena, ".{s}", .{s.name});
    }

    // ---- features ----

    fn setFeatures(l: *Linker, f: *File) Error!void {
        f.features = Features.of(f.proto.syntax).with(if (f.proto.options) |o| o.features else null);
        for (f.proto.message_type) |*m| try l.messageFeatures(m, f.features);
        for (f.proto.enum_type) |*e| try l.enumFeatures(e, f.features);
        for (f.proto.extension) |*x| try l.fieldFeatures(x, f.features);
    }

    fn enumFeatures(l: *Linker, e: *const pb.EnumDescriptorProto, outer: Features) Error!void {
        try l.features.put(l.arena, e, outer.with(if (e.options) |o| o.features else null));
    }

    fn messageFeatures(l: *Linker, m: *const pb.DescriptorProto, outer: Features) Error!void {
        const own = outer.with(if (m.options) |o| o.features else null);
        try l.features.put(l.arena, m, own);
        for (m.field) |*x| {
            var from = own;
            if (isMapEntry(m)) from.delimited = false;
            if (x.oneof_index) |i| from = from.with(if (m.oneof_decl[@intCast(i)].options) |o| o.features else null);
            try l.fieldFeatures(x, from);
        }
        for (m.extension) |*x| try l.fieldFeatures(x, own);
        for (m.enum_type) |*e| try l.enumFeatures(e, own);
        for (m.nested_type) |*n| try l.messageFeatures(n, own);
    }

    fn fieldFeatures(l: *Linker, x: *const pb.FieldDescriptorProto, outer: Features) Error!void {
        var own = outer.with(if (x.options) |o| o.features else null);
        if (x.label == .LABEL_REQUIRED) own.required = true;
        if (x.options) |o| if (o.@"packed") |p| {
            own.is_packed = p;
        };
        if (x.type == .TYPE_GROUP) own.delimited = true;
        if (x.type == .TYPE_MESSAGE and isMapEntry(l.message(x.type_name.?))) own.delimited = false;
        if (x.oneof_index != null or x.proto3_optional == true or x.extendee != null) own.implicit = false;
        try l.features.put(l.arena, x, own);
    }

    /// Of a field or an enum of a linked file.
    pub fn featuresOf(l: *const Linker, element: *const anyopaque) Features {
        return l.features.get(element) orelse .{};
    }

    /// Whether the field is framed as a group.
    pub fn isDelimited(l: *const Linker, x: *const pb.FieldDescriptorProto) bool {
        return x.type == .TYPE_GROUP or (x.type == .TYPE_MESSAGE and l.featuresOf(x).delimited);
    }
};

pub fn isMapEntry(m: *const pb.DescriptorProto) bool {
    return if (m.options) |o| o.map_entry == true else false;
}

/// The descriptors are made here, in the arena, and only this package changes them.
pub fn mut(slice: anytype) []@typeInfo(@TypeOf(slice)).pointer.child {
    return @constCast(slice);
}

/// No way out of the include directories, and one spelling for each file.
fn goodPath(path: []const u8) bool {
    if (path.len == 0) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return std.mem.indexOfAny(u8, path, "\\\x00\r\n") == null;
}

pub fn jsonName(arena: Allocator, name: []const u8) Error![]const u8 {
    var out: List(u8) = .empty;
    var up = false;
    for (name) |c| {
        if (c == '_') {
            up = true;
        } else {
            try out.append(arena, if (up) std.ascii.toUpper(c) else c);
            up = false;
        }
    }
    return out.items;
}
