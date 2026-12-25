//! The compiler against protoc's own output, and with files that must be refused.

const std = @import("std");
const compiler = @import("compiler/root.zig");
const float = @import("compiler/float.zig");
const root = @import("root.zig");
const inputs = @import("test-inputs");
const testing = std.testing;

const Files = struct {
    names: []const []const u8,
    texts: []const []const u8,

    fn read(context: *anyopaque, _: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
        const f: *const Files = @ptrCast(@alignCast(context));
        for (f.names, f.texts) |n, t| if (std.mem.eql(u8, n, path)) return t;
        return compiler.bundledSource(path);
    }
};

const seeds: Files = .{
    .names = &.{ "shared.proto", "two.proto", "three.proto", "edition.proto", "names.proto" },
    .texts = &.{ inputs.shared, inputs.two, inputs.three, inputs.edition, inputs.names },
};

test "descriptors equal protoc's, octet for octet" {
    const goldens = [_][]const u8{ inputs.golden_shared, inputs.golden_two, inputs.golden_three, inputs.golden_edition, inputs.golden_names };
    for (seeds.names, goldens) |name, golden| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var files = seeds;
        var l: compiler.Linker = .init(arena, .{ .context = &files, .readFn = Files.read });
        const f = l.add(name) catch |err| {
            std.debug.print("{s}: {s}\n", .{ l.problem.file, l.problem.message });
            return err;
        };
        const set: root.google.descriptor.FileDescriptorSet = .{ .file = &.{try compiler.strip.file(&l, f.proto)} };
        try testing.expectEqualSlices(u8, golden, try root.encodeAlloc(arena, set));
    }
}

test "the generated files in src/google are what the generator writes" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var files = seeds;
    inline for (compiler.generate.bundled) |b| {
        var l: compiler.Linker = .init(arena, .{ .context = &files, .readFn = Files.read });
        const f = try l.add("google/protobuf/" ++ b ++ ".proto");
        var names: compiler.generate.Names = .{ .arena = arena };
        for (l.files.items) |x| try names.add(x);
        var out: std.Io.Writer.Allocating = .init(arena);
        try compiler.generate.file(&l, &names, f, &out.writer, .{ .inside_library = true });
        try testing.expectEqualStrings(@embedFile("google/protobuf/" ++ b ++ ".pb.zig"), out.written());
    }
}

fn refuse(text: []const u8, message: []const u8) !void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var files: Files = .{ .names = &.{ "t.proto", "loop.proto" }, .texts = &.{ text, "import \"t.proto\";" } };
    var l: compiler.Linker = .init(state.allocator(), .{ .context = &files, .readFn = Files.read });
    if (l.add("t.proto")) |_| {
        std.debug.print("accepted: {s}\n", .{text});
        return error.Accepted;
    } else |err| try testing.expectEqual(error.Invalid, err);
    if (std.mem.indexOf(u8, l.problem.message, message) == null) {
        std.debug.print("{s}\n  said: {s}\n", .{ text, l.problem.message });
        return error.OtherMessage;
    }
}

test "files that protoc 37.1 refuses too" {
    // Each was given to protoc; tools/differential.py makes thousands more.
    const cases = [_][2][]const u8{
        .{ "message A { int32 a = 1; }", "expected \"required\"" },
        .{ "syntax = \"proto3\"; message A { required int32 a = 1; }", "not allowed in proto3" },
        .{ "syntax = \"proto3\"; message A { int32 a = 1; int32 b = 1; }", "used by both" },
        .{ "syntax = \"proto3\"; message A { int32 a = 0; }", "start at 1" },
        .{ "syntax = \"proto3\"; message A { int32 a = 536870912; }", "go to 536870911" },
        .{ "syntax = \"proto3\"; message A { int32 a = 19000; }", "belong to the implementation" },
        .{ "syntax = \"proto3\"; message A { B a = 1; }", "\"B\" is not defined" },
        .{ "syntax = \"proto3\"; message A { int32 a = 1; string a = 2; }", "already defined" },
        .{ "syntax = \"proto3\"; message A { int32 foo_bar = 1; int32 fooBar = 2; }", "same JSON name" },
        .{ "syntax = \"proto3\"; enum E { X = 1; }", "first value of an open enum" },
        .{ "syntax = \"proto3\"; enum E { X = 0; Y = 0; }", "same number" },
        .{ "syntax = \"proto3\"; message A { map<float, int32> m = 1; }", "a map key" },
        .{ "syntax = \"proto3\"; message A { reserved 5; int32 a = 5; }", "a reserved range" },
        .{ "syntax = \"proto3\"; message A { reserved \"a\"; int32 a = 1; }", "the name \"a\" is reserved" },
        .{ "syntax = \"proto3\"; message A { reserved 5 to 9, 8; }", "overlaps" },
        .{ "syntax = \"proto3\"; import \"loop.proto\";", "import cycle" },
        .{ "syntax = \"proto3\"; import \"../t.proto\";", "not a path" },
        .{ "syntax = \"proto3\"; import \"missing.proto\";", "not found" },
        .{ "syntax = \"proto3\"; option no_such = 1;", "is not known" },
        .{ "syntax = \"proto3\"; option java_package = 1;", "needs a string" },
        .{ "message A { optional int32 a = 1 [default = 2147483648]; }", "out of range" },
        .{ "message A { extensions 5; } extend A { optional int32 x = 6; }", "no extension number 6" },
        .{ "message A { optional group g = 1 {} }", "capital letter" },
        .{ "service S { rpc M (N) returns (N); }", "\"N\" is not defined" },
        .{ "message A { /* ", "block comment" },
        .{ "message A { optional string s = 1 [default = \"", "end of file inside a string" },
        .{ "edition = \"2023\"; message A { optional int32 a = 1; }", "not used in editions" },
    };
    for (cases) |c| try refuse(c[0], c[1]);
}

test "names are bounded" {
    try refuse("message " ++ repeat("a", 65536) ++ " {}", "name too long");
    try refuse("message A { optional int32 " ++ repeat("a", 65535) ++ " = 1; }", "name too long");
    try refuse("package " ++ repeat("a", 512) ++ ";", "package is too long");
}

test "nesting is bounded" {
    try refuse(repeat("message A { ", 1000), "nested too deeply");
    try refuse("import \"google/protobuf/descriptor.proto\"; option (x) = " ++ repeat("{ a ", 1000), "nested too deeply");
}

test "defaults of floating-point fields, as C's %g has them" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // From printf of glibc: "%.15g", or "%.17g" where that reads back as another number; "%.6g" and "%.9g".
    const doubles = .{ .{ 0.1, "0.1" }, .{ 1e300, "1e+300" }, .{ 1.0 / 3.0, "0.33333333333333331" }, .{ 5e-324, "4.94065645841247e-324" }, .{ 123456789.0, "123456789" }, .{ 1e15, "1e+15" }, .{ 1e14, "100000000000000" }, .{ 0.0001, "0.0001" }, .{ 0.00001, "1e-05" }, .{ -2.5, "-2.5" } };
    inline for (doubles) |d| try testing.expectEqualStrings(d[1], try float.shortDouble(arena, d[0]));
    const floats = .{ .{ 0.1, "0.1" }, .{ 3.4028235e38, "3.40282347e+38" }, .{ 16777216.0, "16777216" }, .{ 1e6, "1e+06" }, .{ 1e5, "100000" }, .{ 1.1754944e-38, "1.17549435e-38" } };
    inline for (floats) |d| try testing.expectEqualStrings(d[1], try float.shortFloat(arena, d[0]));
}

test "damaged files: refused or compiled, nothing else" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..1500) |i| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        const which = 1 + i % 4;
        const text = try arena.dupe(u8, seeds.texts[which]);
        for (0..1 + i % 3) |_| text[random.uintLessThan(usize, text.len)] = if (i % 2 == 0) random.int(u8) else text[random.uintLessThan(usize, text.len)];
        const texts = try arena.dupe([]const u8, seeds.texts);
        texts[which] = text[0 .. text.len - if (i % 5 == 0) random.uintLessThan(usize, text.len) else 0];
        var files: Files = .{ .names = seeds.names, .texts = texts };
        var l: compiler.Linker = .init(arena, .{ .context = &files, .readFn = Files.read });
        const f = l.add(seeds.names[which]) catch continue;
        _ = try compiler.strip.file(&l, f.proto);
        var names: compiler.generate.Names = .{ .arena = arena };
        for (l.files.items) |x| try names.add(x);
        var out: std.Io.Writer.Allocating = .init(arena);
        try compiler.generate.file(&l, &names, f, &out.writer, .{});
        // What comes out is Zig, whatever the names and strings were.
        const tree = try std.zig.Ast.parse(arena, try arena.dupeSentinel(u8, out.written(), 0), .{ .mode = .zig });
        try testing.expectEqual(0, tree.errors.len);
    }
}

inline fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime {
        var all: []const u8 = s;
        while (all.len < s.len * n) all = all ++ all;
        const out = all[0 .. s.len * n].*;
        return &out;
    }
}
