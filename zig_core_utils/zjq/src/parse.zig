//! Reads a jq program into a tree. Names are resolved here: a variable becomes the
//! number of steps to it along the environment, which gets one step for each bound
//! variable, label and call of a function with parameters.

const std = @import("std");
const core = @import("core");
const val = @import("value.zig");
const json = @import("json.zig");
const lib = @import("lib.zig");
const Value = val.Value;

pub const Op = enum { add, sub, mul, div, mod, eq, ne, lt, le, gt, ge, alt };

pub const Func = struct {
    name: []const u8,
    arity: u32,
    body: *const Node = undefined,
    /// Length of the environment where it was defined.
    depth: u32,
};

pub const Pair = [2]*const Node;

pub const Node = union(enum) {
    identity,
    constant: Value,
    /// `quiet`: an error of this very step, not of what is before it, gives nothing.
    field: struct { of: *const Node, key: Value, quiet: bool = false },
    index: struct { of: *const Node, key: *const Node, quiet: bool = false },
    /// {start, end} for a slice.
    span: struct { from: ?*const Node, to: ?*const Node },
    iterate: struct { of: *const Node, quiet: bool = false },
    pipe: Pair,
    comma: Pair,
    negate: *const Node,
    binary: struct { op: Op, l: *const Node, r: *const Node },
    both: Pair,
    either: Pair,
    alternative: Pair,
    condition: struct { if_: *const Node, then: *const Node, else_: *const Node },
    attempt: struct { body: *const Node, handler: ?*const Node },
    /// E as [$a] ?// $a: the second once the first has failed.
    otherwise: Pair,
    bind: struct { source: *const Node, body: *const Node },
    reduce: struct { source: *const Node, init: *const Node, body: *const Node },
    /// The body binds what the source gives and ends in a `step`.
    foreach: struct { source: *const Node, init: *const Node, body: *const Node },
    step: struct { update: *const Node, extract: *const Node },
    variable: u32,
    label: *const Node,
    leave: u32,
    collect: ?*const Node,
    object: []const Pair,
    /// Strings and expressions in turn, the latter written by `format`.
    text: struct { format: lib.Format, parts: []const Part },
    format: lib.Format,
    /// `up` is null for functions that need nothing from around them.
    call: struct { f: *const Func, up: ?u32, args: []const *const Node },
    parameter: struct { up: u32, n: u32 },
    native: struct { f: lib.Native, args: []const *const Node },
    path: *const Node,
    get_path: *const Node,
    assign: Pair,
    update: Pair,
    /// path op= value
    adjust: struct { op: Op, path: *const Node, value: *const Node },
    range: [3]*const Node,
    empty,
    fail: *const Node,
    input,
    inputs,
};

pub const Part = union(enum) { text: []const u8, node: *const Node };

const Token = struct {
    kind: enum { end, number, quote, word, field, variable, format, sign },
    text: []const u8,
    at: usize,
};

const Name = struct {
    text: []const u8,
    kind: union(enum) {
        variable,
        label,
        function: *const Func,
        parameter: u32,
    },
    /// Position in the environment, from its start.
    depth: u32,
};

pub const Error = error{Syntax};

/// Values of the variables that are set on the command line.
pub var globals: std.StringArrayHashMapUnmanaged(Value) = .empty;
/// Where modules are looked for.
pub var libraries: std.ArrayListUnmanaged([]const u8) = .empty;
var prelude: std.StringHashMapUnmanaged(*Func) = .empty;

const a = &core.arena;

/// The metadata of a module, what it imports and which functions it has.
pub fn describe(path: []const u8) ?Value {
    for (libraries.items) |d| for ([_][]const u8{
        std.fmt.allocPrint(a.*, "{s}/{s}.jq", .{ d, path }) catch core.oom(),
        std.fmt.allocPrint(a.*, "{s}/{s}/{s}.jq", .{ d, path, core.copy.baseName(path) }) catch core.oom(),
    }) |file| {
        const text = core.input.readFile(file) catch continue;
        var p: Parser = .{ .s = text, .where = file, .folder = core.fs.dirName(file) };
        p.library() catch return null;
        const o = if (p.meta) |m| m.dup().obj.own() else val.Obj.make();
        o.set("deps", .{ .arr = p.deps });
        const defs = val.Arr.make();
        for (p.names.items[p.own..]) |n| if (n.kind == .function)
            defs.push(.text(std.fmt.allocPrint(a.*, "{s}/{d}", .{ n.text, n.kind.function.arity }) catch core.oom()));
        o.set("defs", .{ .arr = defs });
        return .{ .obj = o };
    };
    return null;
}

pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    tok: Token = undefined,
    names: std.ArrayListUnmanaged(Name) = .empty,
    depth: u32 = 0,
    nesting: u32 = 0,
    where: []const u8 = "<top-level>",
    /// Folder that relative module names start from.
    folder: []const u8 = ".",
    /// What a module says about itself, and what it needs.
    meta: ?Value = null,
    deps: *val.Arr = undefined,
    /// How many of the names came from other modules.
    own: usize = 0,

    pub fn program(p: *Parser) Error!*const Node {
        try p.advance();
        try p.modules();
        while (p.word("def")) try p.define();
        if (p.tok.kind == .end and p.names.items.len == 0) {
            core.warn("error: Top-level program not given (try \".\")\n{s}: 1 compile error", .{core.name});
            return error.Syntax;
        }
        const n = if (p.tok.kind == .end) try p.node(.identity) else try p.pipe();
        if (p.tok.kind != .end) return p.unexpected();
        return n;
    }

    /// The definitions of a module.
    fn library(p: *Parser) Error!void {
        try p.advance();
        try p.modules();
        p.own = p.names.items.len;
        while (p.word("def")) try p.define();
        if (p.tok.kind != .end) return p.unexpected();
    }

    fn node(_: *Parser, n: Node) Error!*const Node {
        const x = a.create(Node) catch core.oom();
        x.* = n;
        return x;
    }

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        const line = 1 + std.mem.count(u8, p.s[0..@min(p.tok.at, p.s.len)], "\n");
        core.warn("error: " ++ fmt ++ " at {s}, line {d}:\n{s}\n{s}: 1 compile error", args ++ .{ p.where, line, p.s, core.name });
        return error.Syntax;
    }

    fn unexpected(p: *Parser) Error {
        if (p.tok.kind == .end) return p.fail("syntax error, unexpected end of file", .{});
        return p.fail("syntax error, unexpected {s}", .{if (p.tok.kind == .quote) "QQSTRING_START" else p.tok.text});
    }

    // ── Tokens ──────────────────────────────────────────────────────────────

    fn advance(p: *Parser) Error!void {
        const s = p.s;
        while (p.i < s.len) switch (s[p.i]) {
            ' ', '\t', '\n', '\r' => p.i += 1,
            // An odd number of backslashes at its end continues a comment.
            '#' => while (p.i < s.len and s[p.i] != '\n') {
                if (s[p.i] == '\\' and p.i + 1 < s.len) p.i += 1;
                if (s[p.i] == '\r' and p.i + 1 < s.len and s[p.i + 1] == '\n' and s[p.i - 1] == '\\') p.i += 1;
                p.i += 1;
            },
            else => break,
        };
        const from = p.i;
        p.tok = .{ .kind = .end, .text = "", .at = from };
        if (from >= s.len) return;
        const c = s[from];
        const next = if (from + 1 < s.len) s[from + 1] else 0;
        if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(next))) {
            while (p.i < s.len and (std.ascii.isDigit(s[p.i]) or s[p.i] == '.')) p.i += 1;
            if (p.i < s.len and (s[p.i] == 'e' or s[p.i] == 'E')) {
                var k = p.i + 1;
                if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
                if (k < s.len and std.ascii.isDigit(s[k])) {
                    while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
                    p.i = k;
                }
            }
            p.tok.kind = .number;
        } else if (c == '"') {
            p.i += 1;
            p.tok.kind = .quote;
        } else if (c == '.' and isStart(next)) {
            p.i += 1;
            p.name(false);
            p.tok = .{ .kind = .field, .text = s[from + 1 .. p.i], .at = from };
            return;
        } else if (c == '$' and isStart(next)) {
            p.i += 1;
            p.name(true);
            p.tok = .{ .kind = .variable, .text = s[from + 1 .. p.i], .at = from };
            return;
        } else if (c == '@' and std.ascii.isAlphanumeric(next)) {
            p.i += 1;
            p.name(false);
            p.tok.kind = .format;
        } else if (isStart(c)) {
            p.name(true);
            p.tok.kind = .word;
        } else {
            const signs = [_][]const u8{ "?//=", "?//", "//=", "|=", "+=", "-=", "*=", "/=", "%=", "==", "!=", "<=", ">=", "//", ".." };
            for (signs) |x| if (!std.mem.eql(u8, x, "?//=") and std.mem.startsWith(u8, s[from..], x)) {
                p.i += x.len;
                break;
            } else {} else {
                if (std.mem.indexOfScalar(u8, ".[]{}()|,:;=<>+-*/%?$", c) == null) {
                    p.i += core.text.charLen(s[from..]);
                    p.tok.text = s[from..p.i];
                    return p.fail("syntax error, unexpected INVALID_CHARACTER", .{});
                }
                p.i += 1;
            }
            p.tok.kind = .sign;
        }
        p.tok.text = s[from..p.i];
    }

    fn isStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }

    fn name(p: *Parser, modules_too: bool) void {
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                p.i += 1;
            } else if (modules_too and std.mem.startsWith(u8, p.s[p.i..], "::") and p.i + 2 < p.s.len and isStart(p.s[p.i + 2])) {
                p.i += 2;
            } else break;
        }
    }

    fn sign(p: *Parser, t: []const u8) bool {
        return p.tok.kind == .sign and std.mem.eql(u8, p.tok.text, t);
    }

    fn word(p: *Parser, t: []const u8) bool {
        return p.tok.kind == .word and std.mem.eql(u8, p.tok.text, t);
    }

    fn take(p: *Parser, t: []const u8) Error!bool {
        if ((p.tok.kind != .sign and p.tok.kind != .word) or !std.mem.eql(u8, p.tok.text, t)) return false;
        try p.advance();
        return true;
    }

    fn need(p: *Parser, t: []const u8) Error!void {
        if (!try p.take(t)) return p.unexpected();
    }

    // ── Names ───────────────────────────────────────────────────────────────

    fn push(p: *Parser, text: []const u8, kind: @FieldType(Name, "kind")) void {
        p.names.append(a.*, .{ .text = text, .kind = kind, .depth = p.depth }) catch core.oom();
        if (kind == .variable or kind == .label) p.depth += 1;
    }

    const Mark = struct { names: usize, depth: u32 };

    fn mark(p: *Parser) Mark {
        return .{ .names = p.names.items.len, .depth = p.depth };
    }

    fn release(p: *Parser, m: Mark) void {
        p.names.items.len = m.names;
        p.depth = m.depth;
    }

    fn variable(p: *Parser, text: []const u8) Error!*const Node {
        if (std.mem.eql(u8, text, "__loc__")) {
            const o = val.Obj.make();
            o.set("file", .text(p.where));
            o.set("line", .int(1 + std.mem.count(u8, p.s[0..p.tok.at], "\n")));
            return p.node(.{ .constant = .{ .obj = o } });
        }
        var i = p.names.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.names.items[i];
            if (n.kind == .variable and std.mem.eql(u8, n.text, text)) return p.node(.{ .variable = p.depth - n.depth - 1 });
        }
        if (globals.get(text)) |v| return p.node(.{ .constant = v });
        if (std.mem.eql(u8, text, "ENV")) return p.node(.{ .constant = lib.environment() });
        return p.fail("${s} is not defined", .{text});
    }

    fn define(p: *Parser) Error!void {
        _ = try p.definition();
    }

    /// def name(params): body;
    fn definition(p: *Parser) Error!*Func {
        try p.need("def");
        if (p.tok.kind != .word) return p.unexpected();
        const f = a.create(Func) catch core.oom();
        f.* = .{ .name = p.tok.text, .arity = 0, .depth = p.depth };
        try p.advance();
        var params: std.ArrayListUnmanaged(Token) = .empty;
        if (try p.take("(")) {
            while (true) {
                if (p.tok.kind != .word and p.tok.kind != .variable) return p.unexpected();
                params.append(a.*, p.tok) catch core.oom();
                try p.advance();
                if (try p.take(")")) break;
                try p.need(";");
            }
        }
        try p.need(":");
        f.arity = @intCast(params.items.len);
        p.push(f.name, .{ .function = f });
        const m = p.mark();
        if (f.arity > 0) {
            for (params.items, 0..) |t, i| p.push(t.text, .{ .parameter = @intCast(i) });
            p.depth += 1;
        }
        // A parameter $x is also a variable that is bound to each of its values.
        var binds: usize = 0;
        for (params.items) |t| if (t.kind == .variable) {
            p.push(t.text, .variable);
            binds += 1;
        };
        var body = try p.pipe();
        var i = params.items.len;
        while (i > 0) {
            i -= 1;
            if (params.items[i].kind != .variable) continue;
            binds -= 1;
            const source = try p.node(.{ .parameter = .{ .up = @intCast(binds), .n = @intCast(i) } });
            body = try p.node(.{ .bind = .{ .source = source, .body = body } });
        }
        f.body = body;
        p.release(m);
        try p.need(";");
        return f;
    }

    fn call(p: *Parser, text: []const u8, args: []const *const Node, at: Token) Error!*const Node {
        var i = p.names.items.len;
        while (i > 0) {
            i -= 1;
            const n = p.names.items[i];
            if (!std.mem.eql(u8, n.text, text)) continue;
            switch (n.kind) {
                .function => |f| if (f.arity == args.len)
                    return p.node(.{ .call = .{ .f = f, .up = if (f.depth == 0) null else p.depth - f.depth, .args = args } }),
                .parameter => |k| if (args.len == 0) return p.node(.{ .parameter = .{ .up = p.depth - n.depth - 1, .n = k } }),
                else => {},
            }
        }
        if (try p.builtin(text, args)) |n| return n;
        p.tok = at;
        return p.fail("{s}/{d} is not defined", .{ text, args.len });
    }

    fn builtin(p: *Parser, text: []const u8, args: []const *const Node) Error!?*const Node {
        const is = struct {
            fn is(x: []const u8, n: usize, y: []const u8, m: usize) bool {
                return n == m and std.mem.eql(u8, x, y);
            }
        }.is;
        const n = args.len;
        if (is(text, n, "empty", 0)) return try p.node(.empty);
        if (is(text, n, "error", 0)) return try p.node(.{ .fail = try p.node(.identity) });
        if (is(text, n, "error", 1)) return try p.node(.{ .fail = args[0] });
        if (is(text, n, "path", 1)) return try p.node(.{ .path = args[0] });
        if (is(text, n, "getpath", 1)) return try p.node(.{ .get_path = args[0] });
        if (is(text, n, "input", 0)) return try p.node(.input);
        if (is(text, n, "inputs", 0)) return try p.node(.inputs);
        const zero = try p.node(.{ .constant = .{ .num = 0 } });
        const one = try p.node(.{ .constant = .{ .num = 1 } });
        if (is(text, n, "range", 1)) return try p.node(.{ .range = .{ zero, args[0], one } });
        if (is(text, n, "range", 2)) return try p.node(.{ .range = .{ args[0], args[1], one } });
        if (is(text, n, "range", 3)) return try p.node(.{ .range = .{ args[0], args[1], args[2] } });
        const key = std.fmt.allocPrint(a.*, "{s}/{d}", .{ text, n }) catch core.oom();
        if (lib.natives.get(key)) |f| return try p.node(.{ .native = .{ .f = f, .args = args } });
        const f = prelude.get(key) orelse blk: {
            const source = lib.definitions.get(key) orelse return null;
            var q: Parser = .{ .s = source, .where = "<builtin>" };
            try q.advance();
            try q.need("def");
            // Known by name before its body is read, which may call it.
            const f = a.create(Func) catch core.oom();
            prelude.put(a.*, key, f) catch core.oom();
            q.i = 0;
            try q.advance();
            f.* = .{ .name = text, .arity = @intCast(n), .depth = 0 };
            const g = try q.definition();
            f.body = g.body;
            break :blk f;
        };
        return try p.node(.{ .call = .{ .f = f, .up = null, .args = args } });
    }

    // ── Modules ─────────────────────────────────────────────────────────────

    fn modules(p: *Parser) Error!void {
        p.deps = val.Arr.make();
        if (p.word("module")) {
            try p.advance();
            const n = try p.postfix();
            p.meta = p.constant(n) orelse return p.fail("Module metadata must be constant", .{});
            if (p.meta.? != .obj) return p.fail("Module metadata must be an object", .{});
            try p.need(";");
        }
        while (p.word("import") or p.word("include")) {
            const import = p.word("import");
            try p.advance();
            if (p.tok.kind != .quote) return p.unexpected();
            const path = try p.plainString();
            var as: ?Token = null;
            if (import) {
                try p.need("as");
                as = p.tok;
                if (p.tok.kind != .word and p.tok.kind != .variable) return p.unexpected();
                try p.advance();
            }
            var search: ?[]const u8 = null;
            const dep = val.Obj.make();
            if (!p.sign(";")) {
                const meta = try p.postfix();
                const o = p.constant(meta) orelse return p.fail("Module metadata must be constant", .{});
                if (o != .obj) return p.fail("Module metadata must be an object", .{});
                for (o.obj.entries.items) |e| if (e.key) |k| dep.set(k.s(), e.value.dup());
                if (o.obj.get("search")) |s| if (s == .str) {
                    search = s.str.s();
                };
            }
            try p.need(";");
            if (as) |t| dep.set("as", .text(t.text));
            dep.set("is_data", .from(as != null and as.?.kind == .variable));
            dep.set("relpath", .text(path));
            p.deps.push(.{ .obj = dep });
            try p.load(path, as, search);
        }
    }

    fn constant(p: *Parser, n: *const Node) ?Value {
        switch (n.*) {
            .constant => |v| return v,
            .collect => |x| {
                const list = val.Arr.make();
                var rest = x orelse return .{ .arr = list };
                while (rest.* == .comma) : (rest = rest.comma[0]) list.push((p.constant(rest.comma[1]) orelse return null).dup());
                list.push((p.constant(rest) orelse return null).dup());
                std.mem.reverse(Value, list.items.items);
                return .{ .arr = list };
            },
            .object => |pairs| {
                const o = val.Obj.make();
                for (pairs) |x| {
                    const k = p.constant(x[0]) orelse return null;
                    const v = p.constant(x[1]) orelse return null;
                    if (k != .str) return null;
                    o.put(k.dup().str, v.dup());
                }
                return .{ .obj = o };
            },
            else => return null,
        }
    }

    fn load(p: *Parser, path: []const u8, as: ?Token, search: ?[]const u8) Error!void {
        const data = as != null and as.?.kind == .variable;
        const ext = if (data) ".json" else ".jq";
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |x| if (x.len == 0 or std.mem.eql(u8, x, "..") or std.mem.eql(u8, x, "."))
            return p.fail("Invalid module path {s}", .{path});
        var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
        if (search) |s| dirs.append(a.*, if (s.len > 0 and s[0] == '/') s else core.join(p.folder, s)) catch core.oom();
        dirs.appendSlice(a.*, libraries.items) catch core.oom();
        for (dirs.items) |d| {
            const last = core.copy.baseName(path);
            for ([_][]const u8{
                std.fmt.allocPrint(a.*, "{s}/{s}{s}", .{ d, path, ext }) catch core.oom(),
                std.fmt.allocPrint(a.*, "{s}/{s}/{s}{s}", .{ d, path, last, ext }) catch core.oom(),
            }) |file| {
                const st = core.sys.stat(file) catch continue;
                if (!st.isReg()) continue;
                const text = core.input.readFile(file) catch |e| core.dieErr(2, e, "{f}", .{core.qf(file)});
                if (data) {
                    var r: json.Reader = .{ .buf = text };
                    const list = val.Arr.make();
                    while (r.next() catch core.die(2, "{s}: {s}", .{ file, r.message(a.*) })) |v| list.push(v);
                    const full = std.fmt.allocPrint(a.*, "{s}::{s}", .{ as.?.text, as.?.text }) catch core.oom();
                    globals.put(a.*, as.?.text, .{ .arr = list }) catch core.oom();
                    globals.put(a.*, full, .{ .arr = list }) catch core.oom();
                    return;
                }
                if (p.nesting > 50) return p.fail("modules include each other: {s}", .{path});
                var q: Parser = .{ .s = text, .where = file, .folder = core.fs.dirName(file), .nesting = p.nesting + 1 };
                try q.library();
                for (q.names.items) |n| if (n.kind == .function and std.mem.indexOf(u8, n.text, "::") == null) {
                    const text_ = if (as) |x| std.fmt.allocPrint(a.*, "{s}::{s}", .{ x.text, n.text }) catch core.oom() else n.text;
                    p.push(text_, n.kind);
                };
                return;
            }
        }
        return p.fail("module not found: {s}", .{path});
    }

    // ── Expressions ─────────────────────────────────────────────────────────

    fn pipe(p: *Parser) Error!*const Node {
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 2000) return p.fail("program is nested too deeply", .{});
        if (p.word("def")) {
            const m = p.mark();
            try p.define();
            const n = try p.pipe();
            p.release(m);
            return n;
        }
        const l = try p.binary(1);
        if (!try p.take("|")) return l;
        return p.node(.{ .pipe = .{ l, try p.pipe() } });
    }

    const Kind = union(enum) { op: Op, comma, alternative, both, either, assign, update, adjust: Op };
    const Infix = struct { text: []const u8, level: u8, kind: Kind };
    const infixes = [_]Infix{
        .{ .text = ",", .level = 1, .kind = .comma },
        .{ .text = "//", .level = 2, .kind = .alternative },
        .{ .text = "=", .level = 3, .kind = .assign },
        .{ .text = "|=", .level = 3, .kind = .update },
        .{ .text = "+=", .level = 3, .kind = .{ .adjust = .add } },
        .{ .text = "-=", .level = 3, .kind = .{ .adjust = .sub } },
        .{ .text = "*=", .level = 3, .kind = .{ .adjust = .mul } },
        .{ .text = "/=", .level = 3, .kind = .{ .adjust = .div } },
        .{ .text = "%=", .level = 3, .kind = .{ .adjust = .mod } },
        .{ .text = "//=", .level = 3, .kind = .{ .adjust = .alt } },
        .{ .text = "or", .level = 4, .kind = .either },
        .{ .text = "and", .level = 5, .kind = .both },
        .{ .text = "==", .level = 6, .kind = .{ .op = .eq } },
        .{ .text = "!=", .level = 6, .kind = .{ .op = .ne } },
        .{ .text = "<", .level = 6, .kind = .{ .op = .lt } },
        .{ .text = "<=", .level = 6, .kind = .{ .op = .le } },
        .{ .text = ">", .level = 6, .kind = .{ .op = .gt } },
        .{ .text = ">=", .level = 6, .kind = .{ .op = .ge } },
        .{ .text = "+", .level = 7, .kind = .{ .op = .add } },
        .{ .text = "-", .level = 7, .kind = .{ .op = .sub } },
        .{ .text = "*", .level = 8, .kind = .{ .op = .mul } },
        .{ .text = "/", .level = 8, .kind = .{ .op = .div } },
        .{ .text = "%", .level = 8, .kind = .{ .op = .mod } },
    };

    fn binary(p: *Parser, least: u8) Error!*const Node {
        var l = try p.unary();
        while (true) {
            if (p.tok.kind != .sign and p.tok.kind != .word) return l;
            const x = for (infixes) |x| {
                if (std.mem.eql(u8, x.text, p.tok.text)) break x;
            } else return l;
            if (x.level < least) return l;
            try p.advance();
            // Only // groups to the right; assignments and comparisons do not group.
            const r = try p.binary(if (x.level == 2) 2 else x.level + 1);
            l = try p.node(switch (x.kind) {
                .comma => .{ .comma = .{ l, r } },
                .alternative => .{ .alternative = .{ l, r } },
                .both => .{ .both = .{ l, r } },
                .either => .{ .either = .{ l, r } },
                .assign => .{ .assign = .{ l, r } },
                .update => .{ .update = .{ l, r } },
                .adjust => |op| .{ .adjust = .{ .op = op, .path = l, .value = r } },
                .op => |op| .{ .binary = .{ .op = op, .l = l, .r = r } },
            });
            if ((x.level == 3 or x.level == 6) and p.tok.kind == .sign) for (infixes) |y| {
                if (y.level == x.level and std.mem.eql(u8, y.text, p.tok.text)) return p.unexpected();
            };
        }
    }

    fn unary(p: *Parser) Error!*const Node {
        if (!try p.take("-")) return p.postfix();
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 2000) return p.fail("program is nested too deeply", .{});
        const x = try p.unary();
        if (x.* == .constant and x.constant == .num) return p.node(.{ .constant = .{ .num = -x.constant.num } });
        return p.node(.{ .negate = x });
    }

    fn postfix(p: *Parser) Error!*const Node {
        var t = try p.term();
        while (true) {
            if (p.tok.kind == .field) {
                t = try p.node(.{ .field = .{ .of = t, .key = .text(p.tok.text) } });
                try p.advance();
            } else if (p.sign(".")) {
                try p.advance();
                if (p.tok.kind == .quote) {
                    t = try p.node(.{ .index = .{ .of = t, .key = try p.string(.text) } });
                } else if (!p.sign("[")) return p.unexpected();
            } else if (p.sign("[")) {
                try p.advance();
                t = try p.bracket(t);
            } else if (p.sign("?")) {
                try p.advance();
                t = try p.quiet(t);
            } else if (p.word("as")) {
                try p.advance();
                return p.patterns(.pipe, t);
            } else return t;
        }
    }

    /// t?
    fn quiet(p: *Parser, t: *const Node) Error!*const Node {
        var n = t.*;
        switch (n) {
            .field => |*x| if (!x.quiet) {
                x.quiet = true;
                return p.node(n);
            },
            .index => |*x| if (!x.quiet) {
                x.quiet = true;
                return p.node(n);
            },
            .iterate => |*x| if (!x.quiet) {
                x.quiet = true;
                return p.node(n);
            },
            else => {},
        }
        return p.node(.{ .attempt = .{ .body = t, .handler = null } });
    }

    /// What follows "[" after a term.
    fn bracket(p: *Parser, t: *const Node) Error!*const Node {
        if (try p.take("]")) return p.node(.{ .iterate = .{ .of = t } });
        if (try p.take(":")) {
            const to = try p.pipe();
            try p.need("]");
            return p.node(.{ .index = .{ .of = t, .key = try p.node(.{ .span = .{ .from = null, .to = to } }) } });
        }
        const e = try p.pipe();
        if (try p.take(":")) {
            const to = if (p.sign("]")) null else try p.pipe();
            try p.need("]");
            return p.node(.{ .index = .{ .of = t, .key = try p.node(.{ .span = .{ .from = e, .to = to } }) } });
        }
        try p.need("]");
        if (e.* == .constant) return p.node(.{ .field = .{ .of = t, .key = e.constant } });
        return p.node(.{ .index = .{ .of = t, .key = e } });
    }

    fn term(p: *Parser) Error!*const Node {
        const t = p.tok;
        switch (t.kind) {
            .end => return p.unexpected(),
            .number => {
                const v = val.parseNumber(t.text) orelse return p.fail("syntax error, unexpected INVALID_CHARACTER", .{});
                try p.advance();
                return p.node(.{ .constant = v });
            },
            .quote => return p.string(.text),
            .format => {
                try p.advance();
                const f = lib.format(t.text[1..]) orelse {
                    // Known only when it is used, as in the reference.
                    const message = std.fmt.allocPrint(a.*, "{s} is not a valid format", .{t.text[1..]}) catch core.oom();
                    if (p.tok.kind == .quote) _ = try p.string(.text);
                    return p.node(.{ .fail = try p.node(.{ .constant = .text(message) }) });
                };
                if (p.tok.kind == .quote) return p.string(f);
                return p.node(.{ .format = f });
            },
            .field => {
                try p.advance();
                return p.node(.{ .field = .{ .of = try p.node(.identity), .key = .text(t.text) } });
            },
            .variable => {
                const v = try p.variable(t.text);
                try p.advance();
                return v;
            },
            .sign => {
                if (try p.take(".")) {
                    const here = try p.node(.identity);
                    if (p.tok.kind == .quote) return p.node(.{ .index = .{ .of = here, .key = try p.string(.text) } });
                    if (try p.take("[")) return p.bracket(here);
                    return here;
                }
                if (try p.take("..")) return p.call("recurse", &.{}, t);
                if (try p.take("(")) {
                    const e = try p.pipe();
                    try p.need(")");
                    return e;
                }
                if (try p.take("[")) {
                    if (try p.take("]")) return p.node(.{ .collect = null });
                    const e = try p.pipe();
                    try p.need("]");
                    return p.node(.{ .collect = e });
                }
                if (try p.take("{")) return p.object();
                if (p.sign("-")) return p.unary();
                return p.unexpected();
            },
            .word => {
                if (try p.take("if")) return p.condition();
                if (try p.take("try")) {
                    const body = try p.closed();
                    const handler = if (try p.take("catch")) try p.closed() else null;
                    return p.node(.{ .attempt = .{ .body = body, .handler = handler } });
                }
                if (try p.take("reduce")) return p.loop(.reduce);
                if (try p.take("foreach")) return p.loop(.foreach);
                if (try p.take("label")) {
                    if (p.tok.kind != .variable) return p.unexpected();
                    const m = p.mark();
                    p.push(p.tok.text, .label);
                    try p.advance();
                    try p.need("|");
                    const body = try p.pipe();
                    p.release(m);
                    return p.node(.{ .label = body });
                }
                if (p.word("def")) {
                    const m = p.mark();
                    try p.define();
                    const n = try p.pipe();
                    p.release(m);
                    return n;
                }
                if (isKeyword(t.text)) return p.unexpected();
                try p.advance();
                if (std.mem.eql(u8, t.text, "break") and p.tok.kind == .variable) {
                    var i = p.names.items.len;
                    while (i > 0) {
                        i -= 1;
                        const n = p.names.items[i];
                        if (n.kind != .label or !std.mem.eql(u8, n.text, p.tok.text)) continue;
                        try p.advance();
                        return p.node(.{ .leave = p.depth - n.depth - 1 });
                    }
                    return p.fail("$*label-{s} is not defined", .{p.tok.text});
                }
                if (std.mem.eql(u8, t.text, "null")) return p.node(.{ .constant = .null });
                if (std.mem.eql(u8, t.text, "true")) return p.node(.{ .constant = .true });
                if (std.mem.eql(u8, t.text, "false")) return p.node(.{ .constant = .false });
                var args: std.ArrayListUnmanaged(*const Node) = .empty;
                if (try p.take("(")) while (true) {
                    args.append(a.*, try p.pipe()) catch core.oom();
                    if (try p.take(")")) break;
                    try p.need(";");
                };
                return p.call(t.text, args.items, t);
            },
        }
    }

    /// A term with what is attached to it, but not a binding, for try and reduce.
    fn closed(p: *Parser) Error!*const Node {
        if (p.sign("-")) return p.unary();
        var t = try p.term();
        while (true) {
            if (p.tok.kind == .field) {
                t = try p.node(.{ .field = .{ .of = t, .key = .text(p.tok.text) } });
                try p.advance();
            } else if (p.sign("[")) {
                try p.advance();
                t = try p.bracket(t);
            } else if (p.sign(".")) {
                try p.advance();
                if (p.tok.kind == .quote) {
                    t = try p.node(.{ .index = .{ .of = t, .key = try p.string(.text) } });
                } else if (!p.sign("[")) return p.unexpected();
            } else if (p.sign("?")) {
                try p.advance();
                t = try p.quiet(t);
            } else return t;
        }
    }

    pub fn isKeyword(t: []const u8) bool {
        for ([_][]const u8{ "def", "if", "then", "elif", "else", "end", "as", "reduce", "foreach", "try", "catch", "label", "import", "include", "and", "or", "module" }) |k| {
            if (std.mem.eql(u8, k, t)) return true;
        }
        return false;
    }

    fn condition(p: *Parser) Error!*const Node {
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 2000) return p.fail("program is nested too deeply", .{});
        const if_ = try p.pipe();
        try p.need("then");
        const then = try p.pipe();
        var else_: *const Node = undefined;
        if (try p.take("elif")) {
            else_ = try p.condition();
        } else if (try p.take("else")) {
            else_ = try p.pipe();
            try p.need("end");
        } else {
            else_ = try p.node(.identity);
            try p.need("end");
        }
        return p.node(.{ .condition = .{ .if_ = if_, .then = then, .else_ = else_ } });
    }

    fn object(p: *Parser) Error!*const Node {
        var pairs: std.ArrayListUnmanaged(Pair) = .empty;
        const here = try p.node(.identity);
        while (!try p.take("}")) {
            if (pairs.items.len > 0) {
                try p.need(",");
                if (try p.take("}")) break;
            }
            const t = p.tok;
            var key: *const Node = undefined;
            // What the key alone stands for, if anything.
            var short: ?*const Node = null;
            switch (t.kind) {
                .variable => {
                    key = try p.node(.{ .constant = .text(t.text) });
                    short = try p.variable(t.text);
                    try p.advance();
                    // $x alone is named after the variable, but $x: after its value.
                    if (p.sign(":")) key = short.?;
                },
                .word => {
                    key = try p.node(.{ .constant = .text(t.text) });
                    short = try p.node(.{ .field = .{ .of = here, .key = key.constant } });
                    try p.advance();
                },
                .number => {
                    key = try p.node(.{ .constant = .text(t.text) });
                    try p.advance();
                },
                .quote => {
                    key = try p.string(.text);
                    short = try p.node(.{ .index = .{ .of = here, .key = key } });
                },
                .format => {
                    try p.advance();
                    const f = lib.format(t.text[1..]) orelse return p.fail("{s} is not a valid format", .{t.text[1..]});
                    if (p.tok.kind != .quote) return p.unexpected();
                    key = try p.string(f);
                    short = try p.node(.{ .index = .{ .of = here, .key = key } });
                },
                .sign => {
                    try p.need("(");
                    key = try p.pipe();
                    try p.need(")");
                    if (!p.sign(":")) return p.unexpected();
                    if (key.* == .constant and key.constant != .str)
                        return p.fail("Cannot use {s} ({s}) as object key", .{ key.constant.typeName(), json.brief(key.constant, 15) });
                },
                else => return p.unexpected(),
            }
            var value: *const Node = undefined;
            if (try p.take(":")) {
                value = try p.binary(2);
                while (try p.take("|")) value = try p.node(.{ .pipe = .{ value, try p.binary(2) } });
            } else value = short orelse return p.unexpected();
            pairs.append(a.*, .{ key, value }) catch core.oom();
        }
        return p.node(.{ .object = pairs.items });
    }

    // ── Strings ─────────────────────────────────────────────────────────────

    /// A string without expressions in it.
    fn plainString(p: *Parser) Error![]const u8 {
        const n = try p.string(.text);
        if (n.* != .constant) return p.fail("Import path must be constant", .{});
        return n.constant.str.s();
    }

    /// The rest of a string whose quote is the current token.
    fn string(p: *Parser, f: lib.Format) Error!*const Node {
        var parts: std.ArrayListUnmanaged(Part) = .empty;
        var b: std.ArrayListUnmanaged(u8) = .empty;
        const g = val.gpa;
        const s = p.s;
        while (true) {
            if (p.i >= s.len) return p.fail("syntax error, unexpected end of file", .{});
            const c = s[p.i];
            p.i += 1;
            if (c == '"') break;
            if (c != '\\') {
                b.append(g, c) catch core.oom();
                continue;
            }
            const e = if (p.i < s.len) s[p.i] else 0;
            p.i += 1;
            switch (e) {
                '(' => {
                    if (b.items.len > 0) parts.append(a.*, .{ .text = core.dupe(b.items) }) catch core.oom();
                    b.clearRetainingCapacity();
                    try p.advance();
                    const x = try p.pipe();
                    if (!p.sign(")")) return p.unexpected();
                    parts.append(a.*, .{ .node = x }) catch core.oom();
                },
                'u' => {
                    var cp = p.hex() orelse return p.fail("syntax error, invalid \\u escape", .{});
                    if (cp >= 0xd800 and cp < 0xe000) {
                        const back = p.i;
                        const low: u21 = if (std.mem.startsWith(u8, s[@min(p.i, s.len)..], "\\u")) blk: {
                            p.i += 2;
                            break :blk p.hex() orelse 0;
                        } else 0;
                        if (cp < 0xdc00 and low >= 0xdc00 and low < 0xe000) {
                            cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
                        } else {
                            p.i = back;
                            cp = 0xfffd;
                        }
                    }
                    json.addChar(&b, cp);
                },
                '"', '\\', '/' => b.append(g, e) catch core.oom(),
                'b' => b.append(g, 8) catch core.oom(),
                'f' => b.append(g, 12) catch core.oom(),
                'n' => b.append(g, '\n') catch core.oom(),
                'r' => b.append(g, '\r') catch core.oom(),
                't' => b.append(g, '\t') catch core.oom(),
                else => return p.fail("syntax error, invalid escape in a string", .{}),
            }
        }
        json.repair(&b);
        try p.advance();
        if (parts.items.len == 0) return p.node(.{ .constant = .{ .str = val.Str.own(b) } });
        if (b.items.len > 0) parts.append(a.*, .{ .text = core.dupe(b.items) }) catch core.oom();
        return p.node(.{ .text = .{ .format = f, .parts = parts.items } });
    }

    fn hex(p: *Parser) ?u21 {
        if (p.i + 4 > p.s.len) return null;
        defer p.i += 4;
        return std.fmt.parseInt(u21, p.s[p.i..][0..4], 16) catch null;
    }

    // ── Bindings ────────────────────────────────────────────────────────────

    const After = enum { pipe, reduce, foreach };

    fn loop(p: *Parser, after: After) Error!*const Node {
        const source = try p.closed();
        try p.need("as");
        return p.patterns(after, source);
    }

    /// What follows "as": patterns, and what they are for.
    fn patterns(p: *Parser, after: After, source: *const Node) Error!*const Node {
        const start = p.*;
        const m = p.mark();
        // The value to take apart is a variable without a name.
        p.push("", .variable);
        // First see which names there are in how many patterns.
        var all: std.ArrayListUnmanaged([]const u8) = .empty;
        var count: usize = 0;
        while (true) {
            const from = p.names.items.len;
            var steps: std.ArrayListUnmanaged(*const Node) = .empty;
            try p.pattern(&steps, p.depth - 1);
            for (p.names.items[from..]) |n| if (n.text.len > 0) all.append(a.*, n.text) catch core.oom();
            count += 1;
            if (!try p.take("?//")) break;
        }
        const Rest = struct { init: *const Node = undefined, body: *const Node = undefined };
        var bodies: std.ArrayListUnmanaged(Rest) = .empty;
        for (0..count) |k| {
            p.i = start.i;
            p.tok = start.tok;
            p.release(m);
            p.push("", .variable);
            const value = p.depth - 1;
            var steps: std.ArrayListUnmanaged(*const Node) = .empty;
            if (count > 1) for (all.items) |n| {
                steps.append(a.*, try p.node(.{ .constant = .null })) catch core.oom();
                p.push(n, .variable);
            };
            for (0..count) |j| {
                if (j > 0) try p.need("?//");
                if (j == k) try p.pattern(&steps, value) else {
                    // Another one's names are not for this one.
                    const depth = p.depth;
                    const before = core.arena.dupe(Name, p.names.items) catch core.oom();
                    var other: std.ArrayListUnmanaged(*const Node) = .empty;
                    try p.pattern(&other, value);
                    p.depth = depth;
                    p.names.items.len = 0;
                    p.names.appendSlice(a.*, before) catch core.oom();
                }
            }
            var r: Rest = .{};
            switch (after) {
                .pipe => {
                    try p.need("|");
                    r.body = try p.pipe();
                },
                .reduce, .foreach => {
                    try p.need("(");
                    const inner = core.arena.dupe(Name, p.names.items) catch core.oom();
                    const depth = p.depth;
                    p.release(m);
                    r.init = try p.pipe();
                    p.names.items.len = 0;
                    p.names.appendSlice(a.*, inner) catch core.oom();
                    p.depth = depth;
                    try p.need(";");
                    r.body = try p.pipe();
                    if (after == .foreach) {
                        const extract = if (try p.take(";")) try p.pipe() else try p.node(.identity);
                        r.body = try p.node(.{ .step = .{ .update = r.body, .extract = extract } });
                    }
                    try p.need(")");
                },
            }
            var i = steps.items.len;
            while (i > 0) {
                i -= 1;
                r.body = try p.node(.{ .bind = .{ .source = steps.items[i], .body = r.body } });
            }
            bodies.append(a.*, r) catch core.oom();
        }
        p.release(m);
        var body = bodies.items[count - 1].body;
        var i = count - 1;
        while (i > 0) {
            i -= 1;
            body = try p.node(.{ .otherwise = .{ bodies.items[i].body, body } });
        }
        const init = bodies.items[0].init;
        const n = try p.node(switch (after) {
            .pipe => .{ .bind = .{ .source = source, .body = body } },
            .reduce => .{ .reduce = .{ .source = source, .init = init, .body = body } },
            .foreach => .{ .foreach = .{ .source = source, .init = init, .body = body } },
        });
        return n;
    }

    /// One pattern for the variable at `value`. Each step binds one more variable.
    fn pattern(p: *Parser, steps: *std.ArrayListUnmanaged(*const Node), value: u32) Error!void {
        p.nesting += 1;
        defer p.nesting -= 1;
        if (p.nesting > 2000) return p.fail("program is nested too deeply", .{});
        const bound = struct {
            fn f(q: *Parser, list: *std.ArrayListUnmanaged(*const Node), source: *const Node, text: []const u8) u32 {
                list.append(a.*, source) catch core.oom();
                q.push(text, .variable);
                return q.depth - 1;
            }
        }.f;
        if (p.tok.kind == .variable) {
            _ = bound(p, steps, try p.node(.{ .variable = p.depth - value - 1 }), p.tok.text);
            return p.advance();
        }
        if (try p.take("[")) {
            var i: u32 = 0;
            while (true) : (i += 1) {
                const from = try p.node(.{ .variable = p.depth - value - 1 });
                const at = bound(p, steps, try p.node(.{ .field = .{ .of = from, .key = .int(i) } }), "");
                try p.pattern(steps, at);
                if (try p.take("]")) return;
                try p.need(",");
            }
        }
        try p.need("{");
        while (true) {
            const t = p.tok;
            var key: *const Node = undefined;
            var text: []const u8 = "";
            var inner = true;
            switch (t.kind) {
                .variable => {
                    text = t.text;
                    key = try p.node(.{ .constant = .text(t.text) });
                    try p.advance();
                    inner = p.sign(":");
                },
                .word => {
                    key = try p.node(.{ .constant = .text(t.text) });
                    try p.advance();
                },
                .quote => key = try p.string(.text),
                .sign => {
                    try p.need("(");
                    key = try p.pipe();
                    try p.need(")");
                },
                else => return p.unexpected(),
            }
            const from = try p.node(.{ .variable = p.depth - value - 1 });
            // The key may be anything, but only a string finds something in an object.
            const at = bound(p, steps, try p.node(.{ .index = .{ .of = from, .key = key } }), text);
            if (inner) {
                try p.need(":");
                try p.pattern(steps, at);
            }
            if (try p.take("}")) return;
            try p.need(",");
        }
    }
};
