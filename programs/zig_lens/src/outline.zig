//! The declarations of one source file in the order they are written, each
//! with its first and last line and its head as it stands in the source.
//! Works on bytes in memory: no files, no libc.

const std = @import("std");
const Ast = std.zig.Ast;
const models = @import("models.zig");
const parser = @import("parser.zig");
const scanner = @import("scanner.zig");

pub const Kind = enum { function, container, constant, @"test" };

pub const Item = struct {
    name: []const u8,
    kind: Kind,
    line: u32,
    /// Equal to `line` where the reader of the language does not know the end.
    end_line: u32,
    /// 0 for the file's own declarations, 1 for those inside one, and so on.
    depth: u16,
    /// The name of the declaration this one is inside; empty for none.
    parent: []const u8,
    is_pub: bool,
    /// The declaration up to its body, on one line.
    head: []const u8,
};

pub const Error = error{
    OutOfMemory,
    /// No reader for a file of this name.
    UnknownLanguage,
    /// Brackets nested deeper than `parser.max_nesting_depth`.
    NestingTooDeep,
};

pub fn language(basename: []const u8) ?models.Language {
    return scanner.detectLanguage(basename);
}

const head_bound = 300;

/// Everything returned is from `arena`. A file with syntax errors gives the
/// declarations that could be read.
pub fn outline(arena: std.mem.Allocator, basename: []const u8, source: []const u8) Error![]const Item {
    const lang = language(basename) orelse return error.UnknownLanguage;
    if (lang == .zig) return zig(arena, source);
    return byReport(arena, lang, source);
}

// ---------------------------------------------------------------- Zig

const Walk = struct {
    arena: std.mem.Allocator,
    ast: *const Ast,
    source: []const u8,
    starts: []const u32,
    items: std.ArrayList(Item) = .empty,

    fn lineOf(w: *const Walk, offset: usize) u32 {
        var lo: usize = 0;
        var hi: usize = w.starts.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (w.starts[mid] <= offset) lo = mid else hi = mid;
        }
        return @intCast(lo + 1);
    }

    fn add(w: *Walk, node: Ast.Node.Index, kind: Kind, name: []const u8, head_end: usize, depth: u16, parent: []const u8) !void {
        const first = w.ast.firstToken(node);
        const from = w.ast.tokenStart(first);
        try w.items.append(w.arena, .{
            .name = name,
            .kind = kind,
            .line = w.lineOf(from),
            .end_line = w.lineOf(w.ast.tokenStart(w.ast.lastToken(node))),
            .depth = depth,
            .parent = parent,
            .is_pub = w.ast.tokenTag(first) == .keyword_pub,
            .head = try oneLine(w.arena, w.source[from..@max(from, head_end)]),
        });
    }

    fn members(w: *Walk, nodes: []const Ast.Node.Index, depth: u16, parent: []const u8) error{OutOfMemory}!void {
        if (depth >= parser.max_ast_depth) return;
        for (nodes) |n| try w.decl(n, depth, parent);
    }

    fn container(w: *Walk, node: Ast.Node.Index, depth: u16, parent: []const u8) !void {
        var buf: [2]Ast.Node.Index = undefined;
        const c = w.ast.fullContainerDecl(&buf, node) orelse return;
        try w.members(c.ast.members, depth, parent);
    }

    fn decl(w: *Walk, node: Ast.Node.Index, depth: u16, parent: []const u8) !void {
        const ast = w.ast;
        switch (ast.nodeTag(node)) {
            .fn_decl => {
                const body = ast.nodeData(node).node_and_node[1];
                const name = parser.getDeclName(ast, node) orelse return;
                try w.add(node, .function, name, ast.tokenStart(ast.firstToken(body)), depth, parent);
                // A function that returns a type: what the type declares.
                var buf: [2]Ast.Node.Index = undefined;
                for (ast.blockStatements(&buf, body) orelse return) |s| {
                    if (ast.nodeTag(s) != .@"return") continue;
                    if (ast.nodeData(s).opt_node.unwrap()) |v| try w.container(v, depth + 1, name);
                }
            },
            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                const name = parser.getDeclName(ast, node) orelse return;
                try w.add(node, .function, name, w.endOf(node), depth, parent);
            },
            .simple_var_decl, .global_var_decl, .aligned_var_decl => {
                const v = ast.fullVarDecl(node).?;
                const name = ast.tokenSlice(v.ast.mut_token + 1);
                const init = v.ast.init_node.unwrap() orelse return w.add(node, .constant, name, w.endOf(node), depth, parent);
                var buf: [2]Ast.Node.Index = undefined;
                const c = ast.fullContainerDecl(&buf, init) orelse {
                    if (isImport(ast, init)) return;
                    return w.add(node, .constant, name, w.endOf(node), depth, parent);
                };
                // The head goes up to the bracket that opens the members.
                var t = c.ast.main_token;
                const last = ast.lastToken(init);
                var round: u32 = 0;
                while (t < last) : (t += 1) switch (ast.tokenTag(t)) {
                    .l_paren => round += 1,
                    .r_paren => round -|= 1,
                    .l_brace => if (round == 0) break,
                    else => {},
                };
                // One on a single line is short enough to show whole.
                const whole = ast.tokensOnSameLine(ast.firstToken(node), last);
                try w.add(node, .container, name, if (whole) w.endOf(node) else ast.tokenStart(t), depth, parent);
                try w.members(c.ast.members, depth + 1, name);
            },
            .test_decl => {
                const t = ast.nodeMainToken(node) + 1;
                const raw = ast.tokenSlice(t);
                const name = switch (ast.tokenTag(t)) {
                    .string_literal => if (raw.len >= 2) raw[1 .. raw.len - 1] else raw,
                    .identifier => raw,
                    else => "",
                };
                const body = ast.nodeData(node).opt_token_and_node[1];
                try w.add(node, .@"test", name, ast.tokenStart(ast.firstToken(body)), depth, parent);
            },
            else => {},
        }
    }

    fn endOf(w: *const Walk, node: Ast.Node.Index) usize {
        const t = w.ast.lastToken(node);
        return w.ast.tokenStart(t) + w.ast.tokenSlice(t).len;
    }
};

fn isImport(ast: *const Ast, node: Ast.Node.Index) bool {
    return std.mem.eql(u8, ast.tokenSlice(ast.firstToken(node)), "@import");
}

fn zig(arena: std.mem.Allocator, source: []const u8) Error![]const Item {
    if (parser.maxBracketDepth(source) > parser.max_nesting_depth) return error.NestingTooDeep;
    const z = try arena.dupeSentinel(u8, source, 0);
    const ast = try Ast.parse(arena, z, if (@hasDecl(Ast, "ParseOptions")) .{ .mode = .zig } else .zig);
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(arena, 0);
    for (source, 0..) |c, i| if (c == '\n') try starts.append(arena, @intCast(i + 1));
    var w: Walk = .{ .arena = arena, .ast = &ast, .source = z, .starts = starts.items };
    try w.members(ast.rootDecls(), 0, "");
    return w.items.items;
}

// ------------------------------------------------- the other languages

fn byReport(arena: std.mem.Allocator, lang: models.Language, source: []const u8) Error![]const Item {
    var r = models.FileReport.init();
    try switch (lang) {
        .zig => unreachable,
        .rust => @import("analyzers/rust.zig").analyze(arena, source, &r),
        .c => @import("analyzers/c_lang.zig").analyze(arena, source, &r),
        .python => @import("analyzers/python.zig").analyze(arena, source, &r),
        .javascript => @import("analyzers/javascript.zig").analyze(arena, source, &r),
        .go => @import("analyzers/go.zig").analyze(arena, source, &r),
    };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |l| try lines.append(arena, l);

    var out: std.ArrayList(Item) = .empty;
    const put = struct {
        fn f(a: std.mem.Allocator, o: *std.ArrayList(Item), ls: []const []const u8, kind: Kind, d: anytype) !void {
            if (d.line == 0 or d.line > ls.len) return;
            var end: u32 = if (@hasField(@TypeOf(d), "end_line")) @min(d.end_line, @as(u32, @intCast(ls.len))) else 0;
            while (end > d.line and std.mem.trim(u8, ls[end - 1], " \t\r").len == 0) end -= 1;
            try o.append(a, .{
                .name = d.name,
                .kind = kind,
                .line = d.line,
                .end_line = @max(d.line, end),
                .depth = 0,
                .parent = "",
                .is_pub = if (@hasField(@TypeOf(d), "is_pub")) d.is_pub else false,
                .head = try headAt(a, ls, d.line - 1),
            });
        }
    }.f;
    for (r.functions.items) |d| try put(arena, &out, lines.items, .function, d);
    for (r.structs.items) |d| try put(arena, &out, lines.items, .container, d);
    for (r.enums.items) |d| try put(arena, &out, lines.items, .container, d);
    for (r.unions.items) |d| try put(arena, &out, lines.items, .container, d);
    for (r.constants.items) |d| try put(arena, &out, lines.items, .constant, d);
    for (r.tests.items) |d| try put(arena, &out, lines.items, .@"test", d);
    std.mem.sort(Item, out.items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return a.line < b.line;
        }
    }.lt);

    // One item for a line, and the nesting from how far each is indented.
    var n: usize = 0;
    var open: std.ArrayList(struct { indent: usize, name: []const u8 }) = .empty;
    for (out.items) |item| {
        if (n > 0 and out.items[n - 1].line == item.line) continue;
        const ind = indent(lines.items[item.line - 1]);
        while (open.items.len > 0 and open.items[open.items.len - 1].indent >= ind) _ = open.pop();
        var i = item;
        i.depth = @intCast(@min(open.items.len, parser.max_ast_depth));
        if (open.items.len > 0) i.parent = open.items[open.items.len - 1].name;
        out.items[n] = i;
        n += 1;
        try open.append(arena, .{ .indent = ind, .name = item.name });
    }
    return out.items[0..n];
}

fn indent(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " \t").len;
}

/// From line `at` to the one that opens the body or ends the declaration.
fn headAt(arena: std.mem.Allocator, lines: []const []const u8, at: usize) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var round: i32 = 0;
    for (lines[at..@min(lines.len, at + 12)]) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        for (line) |c| switch (c) {
            '(', '[' => round += 1,
            ')', ']' => round -= 1,
            else => {},
        };
        if (o.items.len > 0) try o.append(arena, ' ');
        try o.appendSlice(arena, line);
        if (round <= 0) break;
    }
    return oneLine(arena, std.mem.trimEnd(u8, o.items, " {"));
}

/// Runs of white space become one space, comment lines go, and a long text is cut.
fn oneLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        if (o.items.len > 0 and o.items[o.items.len - 1] != '(' and line[0] != ')') try o.append(arena, ' ');
        try o.appendSlice(arena, line);
        if (o.items.len > head_bound) break;
    }
    if (o.items.len <= head_bound) return o.items;
    var end: usize = head_bound;
    while (end > 0 and o.items[end] & 0xc0 == 0x80) end -= 1;
    return std.fmt.allocPrint(arena, "{s}…", .{o.items[0..end]});
}

// ---------------------------------------------------------------- tests

fn expectOutline(name: []const u8, source: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: std.ArrayList(u8) = .empty;
    for (try outline(a, name, source)) |i| {
        for (0..i.depth) |_| try o.append(a, '.');
        try o.print(a, "{d}-{d} {s}{s}: {s} <{s}>\n", .{ i.line, i.end_line, if (i.is_pub) "+" else "", i.name, i.head, i.parent });
    }
    try std.testing.expectEqualStrings(want, o.items);
}

test "Zig: nesting, heads over several lines, types that functions return" {
    try expectOutline("a.zig",
        \\const std = @import("std");
        \\/// A box.
        \\pub const Box = struct {
        \\    n: u32,
        \\    pub fn get(
        \\        self: Box,
        \\        // why
        \\        at: usize,
        \\    ) u32 {
        \\        return self.n + at;
        \\    }
        \\    const Kind = enum(u8) { a, b };
        \\};
        \\fn List(comptime T: type) type {
        \\    return struct {
        \\        fn push(_: T) void {}
        \\    };
        \\}
        \\extern "c" fn getpid() c_int;
        \\const limit: usize = 4;
        \\test "it works" {}
        \\
    ,
        \\3-13 +Box: pub const Box = struct <>
        \\.5-11 +get: pub fn get(self: Box, at: usize,) u32 <Box>
        \\.12-12 Kind: const Kind = enum(u8) { a, b } <Box>
        \\14-18 List: fn List(comptime T: type) type <>
        \\.16-16 push: fn push(_: T) void <List>
        \\19-19 getpid: extern "c" fn getpid() c_int <>
        \\20-20 limit: const limit: usize = 4 <>
        \\21-21 it works: test "it works" <>
        \\
    );
}

test "Zig: a file with a syntax error gives what can be read" {
    try expectOutline("a.zig", "fn a() void {}\nconst b = ;\nfn c() void {}\n",
        \\1-1 a: fn a() void <>
        \\3-3 c: fn c() void <>
        \\
    );
}

test "Python: methods are inside their class" {
    try expectOutline("a.py", "class Dog(Animal):\n    def bark(self,\n             loud=False):\n        return 1\n\ndef main():\n    pass\n",
        \\1-1 +Dog: class Dog(Animal): <>
        \\.2-4 +bark: def bark(self, loud=False): <Dog>
        \\6-7 +main: def main(): <>
        \\
    );
}

test "refusals: no reader for the language, brackets without end" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnknownLanguage, outline(a, "a.txt", "x"));
    const deep: [5000]u8 = @splat('(');
    try std.testing.expectError(error.NestingTooDeep, outline(a, "a.zig", &deep));
}
