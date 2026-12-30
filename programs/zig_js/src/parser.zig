//! Recursive-descent parser for ECMAScript 2023 scripts, modules and eval code, reporting
//! every early error it knows as a SyntaxError. Ambiguous parentheses are parsed once as
//! expressions and reinterpreted as patterns, so parsing is linear.
const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const bytecode = @import("bytecode.zig");
const bigint = @import("bigint.zig");
const regexp = @import("regexp.zig");
const string = @import("string.zig");
const String = string.String;
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("value.zig").Error;
const T = lexer.T;
const Kw = lexer.Kw;
const Token = lexer.Token;
const Node = ast.Node;
const Scope = ast.Scope;
const Function = ast.Function;
const Op = bytecode.Op;

const none = std.math.maxInt(u32);

pub const Mode = enum { script, module, eval, function_params };

pub const Options = struct {
    mode: Mode = .script,
    strict: bool = false,
    eval: bytecode.EvalContext = .{},
};

/// Positions of constructs that are errors in an expression but fine in a pattern, or the
/// other way round, while it is not yet known which one is being read.
const Cover = struct {
    shorthand: u32 = none,
    trailing_comma: u32 = none,
    double_proto: u32 = none,
};

const Label = struct { name: ?*String, kind: enum { loop, @"switch", plain } };

const Ctx = struct {
    is_async: bool = false,
    is_gen: bool = false,
    in_function: bool = false,
    super_prop: bool = false,
    super_call: bool = false,
    new_target: bool = false,
    in_field: bool = false,
    in_static_block: bool = false,
    yield_pos: u32 = none,
    await_pos: u32 = none,
    await_ident_pos: u32 = none,
    labels: usize = 0,
};

const Binding = enum { @"var", let, @"const", class, func_top, func_block, param, catch_simple, catch_pattern, import };

pub const Parser = struct {
    rt: *Runtime,
    arena: std.mem.Allocator,
    lx: lexer.Lexer,
    tok: Token = .{},
    last_end: u32 = 0,
    last_start: u32 = 0,
    ctx: Ctx = .{},
    scope: *Scope = undefined,
    labels: std.ArrayList(Label) = .empty,
    potential_arrow: u32 = none,
    program: *ast.Program = undefined,
    mode: Mode,
    eval_private: bool = false,
    /// Programs of the literals read so far; the caller releases them.
    regexps: *std.ArrayList(*regexp.Program),
    temp_count: u32 = 0,
    /// Start of an expression in a `for` head: `() => a in b` there ends before `in`.
    no_in_at: u32 = none,

    pub fn init(rt: *Runtime, arena: std.mem.Allocator, source: string.View, opts: Options, regexps: *std.ArrayList(*regexp.Program)) Parser {
        return .{
            .rt = rt,
            .arena = arena,
            .lx = .{ .rt = rt, .src = source, .strict = opts.strict or opts.mode == .module, .module = opts.mode == .module },
            .mode = opts.mode,
            .regexps = regexps,
        };
    }

    // Helpers -----------------------------------------------------------------------------

    fn fail(p: *Parser, pos: usize, comptime fmt: []const u8, args: anytype) Error {
        return p.lx.fail(pos, fmt, args);
    }

    fn unexpected(p: *Parser) Error {
        return p.unexpectedTok(p.tok);
    }

    fn unexpectedTok(p: *Parser, t: Token) Error {
        return switch (t.t) {
            .eof => p.fail(t.start, "Unexpected end of input", .{}),
            .name => if (t.kw.reserved() or (p.lx.strict and t.kw.strictReserved()))
                p.fail(t.start, "Unexpected token '{f}'", .{p.rt.fmtStr(t.str.?)})
            else
                p.fail(t.start, "Unexpected identifier '{f}'", .{p.rt.fmtStr(t.str.?)}),
            .number, .bigint => p.fail(t.start, "Unexpected number", .{}),
            .string => p.fail(t.start, "Unexpected string", .{}),
            .template => p.fail(t.start, "Unexpected template string", .{}),
            else => p.fail(t.start, "Unexpected token '{f}'", .{p.rt.fmtView(p.lx.src.slice(t.start, t.end))}),
        };
    }

    fn advance(p: *Parser) Error!void {
        p.last_end = p.tok.end;
        p.last_start = p.tok.start;
        p.tok = try p.lx.next();
        if (p.tok.octal and p.lx.strict) return p.octalError(p.tok);
    }

    fn octalError(p: *Parser, t: Token) Error {
        return if (t.t == .string)
            p.fail(t.start, "Octal escape sequences are not allowed in strict mode.", .{})
        else
            p.fail(t.start, "Octal literals and decimals with leading zeros are not allowed in strict mode.", .{});
    }

    /// The token after the current one. A lexical error there is not reported yet.
    fn peek(p: *Parser) Error!Token {
        const save = p.lx.pos;
        defer p.lx.pos = save;
        return p.lx.next() catch |e| switch (e) {
            error.Throw => {
                p.rt.exception = .undefined;
                return .{};
            },
            else => return e,
        };
    }

    fn eat(p: *Parser, t: T) Error!bool {
        if (p.tok.t != t) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, t: T) Error!void {
        if (p.tok.t != t) return p.unexpected();
        try p.advance();
    }

    fn isKw(p: *const Parser, k: Kw) bool {
        return p.tok.t == .name and p.tok.kw == k and !p.tok.escaped;
    }

    fn eatKw(p: *Parser, k: Kw) Error!bool {
        if (!p.isKw(k)) return false;
        try p.advance();
        return true;
    }

    fn expectKw(p: *Parser, k: Kw) Error!void {
        if (!try p.eatKw(k)) return p.unexpected();
    }

    fn canInsertSemi(p: *const Parser) bool {
        return p.tok.t == .eof or p.tok.t == .rbrace or p.tok.nl_before;
    }

    fn semicolon(p: *Parser) Error!void {
        if (!try p.eat(.semi) and !p.canInsertSemi()) return p.unexpected();
    }

    fn node(p: *Parser, pos: u32, data: ast.Data) Error!*Node {
        const n = try p.arena.create(Node);
        n.* = .{ .pos = pos, .end = p.last_end, .data = data };
        return n;
    }

    fn atom(p: *Parser, comptime name: []const u8) Error!*String {
        return p.rt.intern(.{ .latin1 = name });
    }

    fn ref(p: *Parser, name: *String, pos: u32) Error!void {
        try p.scope.refs.append(p.arena, .{ .name = name, .pos = pos });
    }

    fn pushScope(p: *Parser, kind: Scope.Kind) Error!*Scope {
        const s = try p.arena.create(Scope);
        s.* = .{ .kind = kind, .parent = p.scope, .func = p.scope.func };
        try p.scope.children.append(p.arena, s);
        p.scope = s;
        return s;
    }

    fn popScope(p: *Parser) void {
        p.scope = p.scope.parent.?;
    }

    // Declarations ------------------------------------------------------------------------

    fn redeclared(p: *Parser, name: *String, pos: u32) Error {
        return p.fail(pos, "Identifier '{f}' has already been declared", .{p.rt.fmtStr(name)});
    }

    fn declare(p: *Parser, name: *String, how: Binding, pos: u32) Error!void {
        const a = p.arena;
        const s = p.scope;
        switch (how) {
            .param => {
                try s.vars.put(a, name, .{ .kind = .variable, .is_param = true });
            },
            .@"var", .func_top => {
                var c = s;
                while (!c.isVarScope()) : (c = c.parent.?) {
                    try p.rt.tick(8);
                    if (c.vars.get(name)) |x| if (x.lexical and x.kind != .catch_param) return p.redeclared(name, pos);
                    try c.hoisted.put(a, name, {});
                }
                if (c.vars.getPtr(name)) |x| {
                    if (x.lexical) return p.redeclared(name, pos);
                    if (how == .func_top) x.is_function = true;
                } else try c.vars.put(a, name, .{ .kind = .variable, .is_function = how == .func_top });
            },
            else => {
                if (s.vars.get(name)) |x| {
                    const both_functions = how == .func_block and x.lexical and x.is_function and !p.lx.strict;
                    if (!both_functions) return p.redeclared(name, pos);
                }
                if (s.hoisted.contains(name)) return p.redeclared(name, pos);
                if (s.catch_body and s.parent.?.vars.contains(name)) return p.redeclared(name, pos);
                if (s.kind == .body) if (s.parent.?.vars.get(name)) |x| {
                    if (x.is_param) return p.redeclared(name, pos);
                };
                try s.vars.put(a, name, .{
                    .kind = switch (how) {
                        .@"const" => .constant,
                        .let, .class => .let,
                        .import => .import,
                        .catch_simple => .catch_param,
                        else => .variable,
                    },
                    .lexical = true,
                    .is_function = how == .func_block,
                    // Until the declaration completes, every ref may see it uninitialized.
                    .init_pos = switch (how) {
                        .let, .@"const", .class => none,
                        else => 0,
                    },
                });
            },
        }
    }

    /// Record that the bindings of `target` are initialized from here on.
    fn initialized(p: *Parser, target: *Node) Error!void {
        try p.rt.checkStack();
        switch (target.data) {
            .ident => |name| if (p.scope.vars.getPtr(name)) |x| {
                x.init_pos = p.last_end;
            },
            .array_pattern => |els| for (els) |e| if (e) |n| try p.initialized(n),
            .object_pattern => |o| {
                for (o.props) |x| try p.initialized(x.value);
                if (o.rest) |r| try p.initialized(r);
            },
            .default => |d| try p.initialized(d.target),
            .rest => |r| try p.initialized(r),
            else => {},
        }
    }

    // Identifiers -------------------------------------------------------------------------

    fn checkReserved(p: *Parser, t: Token) Error!void {
        if (t.kw == .none) return;
        if (t.kw.reserved() or (p.lx.strict and t.kw.strictReserved())) return p.unexpectedTok(t);
        if (t.kw == .yield and p.ctx.is_gen) return p.fail(t.start, "Unexpected identifier 'yield'", .{});
        if (t.kw == .await and (p.ctx.is_async or p.lx.module or p.ctx.in_static_block))
            return p.fail(t.start, "Unexpected reserved word", .{});
    }

    fn isArguments(p: *Parser, name: *String) bool {
        return name == p.rt.atom(.arguments);
    }

    fn isEvalOrArguments(p: *Parser, name: *String) bool {
        return name == p.rt.atom(.eval) or name == p.rt.atom(.arguments);
    }

    /// An identifier used as an expression.
    fn identRef(p: *Parser) Error!*Node {
        const t = p.tok;
        if (t.t != .name) return p.unexpected();
        try p.checkReserved(t);
        if (p.ctx.in_field and p.isArguments(t.str.?))
            return p.fail(t.start, "'arguments' is not allowed in class field initializer or static initialization block", .{});
        if (t.kw == .await and p.ctx.await_ident_pos == none) p.ctx.await_ident_pos = t.start;
        try p.advance();
        try p.ref(t.str.?, t.start);
        return p.node(t.start, .{ .ident = t.str.? });
    }

    fn bindingIdent(p: *Parser) Error!*Node {
        const t = p.tok;
        if (t.t != .name) return p.unexpected();
        try p.checkReserved(t);
        if (t.kw == .await and p.ctx.await_ident_pos == none) p.ctx.await_ident_pos = t.start;
        if (p.ctx.in_field and p.isArguments(t.str.?)) return p.unexpected();
        try p.advance();
        return p.node(t.start, .{ .ident = t.str.? });
    }

    fn checkBindingName(p: *Parser, name: *String, pos: u32, how: Binding) Error!void {
        if (p.lx.strict) {
            if (p.isEvalOrArguments(name)) return p.fail(pos, "Unexpected eval or arguments in strict mode", .{});
            // A name read before a "use strict" directive took effect.
            if (name.flat() == .latin1) if (std.meta.stringToEnum(Kw, name.flat().latin1)) |k| {
                if (k.strictReserved()) return p.fail(pos, "Unexpected strict mode reserved word", .{});
            };
        }
        switch (how) {
            .let, .@"const", .class => if (name.flat().eqlAscii("let"))
                return p.fail(pos, "let is disallowed as a lexically bound name", .{}),
            else => {},
        }
    }

    /// Check and declare every name in a binding pattern.
    fn declarePattern(p: *Parser, n: *Node, how: Binding, dups: ?*std.AutoHashMapUnmanaged(*String, void)) Error!void {
        try p.rt.checkStack();
        switch (n.data) {
            .ident => |name| {
                try p.checkBindingName(name, n.pos, how);
                if (dups) |d| if ((try d.getOrPut(p.arena, name)).found_existing)
                    return p.fail(n.pos, "Duplicate parameter name not allowed in this context", .{});
                try p.declare(name, how, n.pos);
            },
            .array_pattern => |els| for (els) |e| if (e) |x| try p.declarePattern(x, how, dups),
            .object_pattern => |o| {
                for (o.props) |x| try p.declarePattern(x.value, how, dups);
                if (o.rest) |r| try p.declarePattern(r, how, dups);
            },
            .default => |d| try p.declarePattern(d.target, how, dups),
            .rest => |r| try p.declarePattern(r, how, dups),
            else => return p.fail(n.pos, "Invalid destructuring target", .{}),
        }
    }

    // Patterns ----------------------------------------------------------------------------

    fn bindingTarget(p: *Parser) Error!*Node {
        try p.rt.checkStack();
        const pos = p.tok.start;
        switch (p.tok.t) {
            .lbracket => {
                try p.advance();
                var els: std.ArrayList(?*Node) = .empty;
                while (p.tok.t != .rbracket) {
                    if (try p.eat(.comma)) {
                        try els.append(p.arena, null);
                        continue;
                    }
                    if (p.tok.t == .ellipsis) {
                        const at = p.tok.start;
                        try p.advance();
                        const t = try p.bindingTarget();
                        try els.append(p.arena, try p.node(at, .{ .rest = t }));
                        break;
                    }
                    try els.append(p.arena, try p.bindingElement());
                    if (p.tok.t != .rbracket) try p.expect(.comma);
                }
                try p.expect(.rbracket);
                return p.node(pos, .{ .array_pattern = els.items });
            },
            .lbrace => {
                try p.advance();
                var props: std.ArrayList(ast.Property) = .empty;
                var rest: ?*Node = null;
                while (p.tok.t != .rbrace) {
                    if (try p.eat(.ellipsis)) {
                        rest = try p.bindingIdent();
                        break;
                    }
                    const t = p.tok;
                    var prop: ast.Property = .{ .kind = .init, .key = undefined, .value = undefined };
                    prop.key = try p.propertyName(&prop.computed);
                    if (try p.eat(.colon)) {
                        prop.value = try p.bindingElement();
                    } else {
                        if (t.t != .name) return p.unexpected();
                        try p.checkReserved(t);
                        const id = try p.node(t.start, .{ .ident = t.str.? });
                        prop.value = if (try p.eat(.assign))
                            try p.node(t.start, .{ .default = .{ .target = id, .value = try p.assignExpr(false, null) } })
                        else
                            id;
                    }
                    try props.append(p.arena, prop);
                    if (p.tok.t != .rbrace) try p.expect(.comma);
                }
                try p.expect(.rbrace);
                return p.node(pos, .{ .object_pattern = .{ .props = props.items, .rest = rest } });
            },
            else => return p.bindingIdent(),
        }
    }

    fn bindingElement(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        const t = try p.bindingTarget();
        if (!try p.eat(.assign)) return t;
        const value = try p.assignExpr(false, null);
        return p.node(pos, .{ .default = .{ .target = t, .value = value } });
    }

    /// Reinterpret an expression as an assignment target (or, with `binding`, a parameter).
    fn toPattern(p: *Parser, n: *Node, binding: bool) Error!void {
        try p.rt.checkStack();
        if (n.paren) switch (n.data) {
            .ident, .member, .index, .private_member => if (binding) return p.badTarget(n),
            else => return p.badTarget(n),
        };
        switch (n.data) {
            .ident => |name| {
                if (!binding and p.lx.strict and p.isEvalOrArguments(name))
                    return p.fail(n.pos, "Unexpected eval or arguments in strict mode", .{});
            },
            .member => |m| if (binding or m.object.data == .chain) return p.badTarget(n),
            .index, .private_member => if (binding) return p.badTarget(n),
            .array => |els| {
                for (els, 0..) |*e, i| if (e.*) |x| {
                    if (x.data == .spread) {
                        if (i + 1 != els.len) return p.fail(x.pos, "Rest element must be last element", .{});
                        const arg = x.data.spread;
                        if (arg.data == .assign and !arg.paren) return p.badTarget(arg);
                        try p.toPattern(arg, binding);
                        x.data = .{ .rest = arg };
                    } else try p.toPattern(x, binding);
                };
                n.data = .{ .array_pattern = els };
            },
            .object => |props| {
                var rest: ?*Node = null;
                var count = props.len;
                for (props, 0..) |*x, i| switch (x.kind) {
                    .init, .shorthand, .proto => try p.toPattern(x.value, binding),
                    .spread => {
                        if (i + 1 != props.len) return p.fail(x.value.pos, "Rest element must be last element", .{});
                        switch (x.value.data) {
                            .ident => {},
                            .member, .index, .private_member => if (binding) return p.badTarget(x.value),
                            else => return p.fail(x.value.pos, "`...` must be followed by an assignable reference in assignment contexts", .{}),
                        }
                        try p.toPattern(x.value, binding);
                        rest = x.value;
                        count = i;
                    },
                    else => return p.badTarget(x.value),
                };
                n.data = .{ .object_pattern = .{ .props = props[0..count], .rest = rest } };
            },
            .assign => |a| {
                if (a.kind != .assign) return p.badTarget(n);
                // The target became a pattern when the assignment itself was parsed, but only
                // parameters exclude member expressions.
                if (binding) try p.checkBindingShape(a.target);
                const target = a.target;
                const value = a.value;
                n.data = .{ .default = .{ .target = target, .value = value } };
            },
            .default => |d| try p.toPattern(d.target, binding),
            .array_pattern, .object_pattern => if (binding) try p.checkBindingShape(n),
            else => return p.badTarget(n),
        }
    }

    /// Patterns nested in an already converted assignment pattern must be plain bindings to
    /// serve as parameters.
    fn checkBindingShape(p: *Parser, n: *Node) Error!void {
        try p.rt.checkStack();
        if (n.paren) return p.badTarget(n);
        switch (n.data) {
            .ident => {},
            .array_pattern => |els| for (els) |e| if (e) |x| try p.checkBindingShape(x),
            .object_pattern => |o| {
                for (o.props) |x| try p.checkBindingShape(x.value);
                if (o.rest) |r| try p.checkBindingShape(r);
            },
            .default => |d| try p.checkBindingShape(d.target),
            .rest => |r| try p.checkBindingShape(r),
            else => return p.badTarget(n),
        }
    }

    fn badTarget(p: *Parser, n: *Node) Error {
        return p.fail(n.pos, "Invalid destructuring assignment target", .{});
    }

    fn checkSimpleTarget(p: *Parser, n: *Node, comptime what: []const u8) Error!void {
        switch (n.data) {
            .ident => |name| if (p.lx.strict and p.isEvalOrArguments(name))
                return p.fail(n.pos, "Unexpected eval or arguments in strict mode", .{}),
            .member, .index, .private_member => {},
            // Web compatibility: a call is accepted in sloppy code and throws when reached.
            .call => if (p.lx.strict) return p.fail(n.pos, "Invalid left-hand side " ++ what, .{}),
            else => return p.fail(n.pos, "Invalid left-hand side " ++ what, .{}),
        }
    }

    // Expressions -------------------------------------------------------------------------

    fn checkCover(p: *Parser, c: *const Cover) Error!void {
        if (c.shorthand != none) return p.fail(c.shorthand, "Invalid shorthand property initializer", .{});
        if (c.double_proto != none) return p.fail(c.double_proto, "Duplicate __proto__ fields are not allowed in object literals", .{});
    }

    pub fn expression(p: *Parser, no_in: bool, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        const first = try p.assignExpr(no_in, cover);
        if (p.tok.t != .comma) return first;
        var list: std.ArrayList(*Node) = .empty;
        try list.append(p.arena, first);
        while (try p.eat(.comma)) try list.append(p.arena, try p.assignExpr(no_in, cover));
        return p.node(pos, .{ .seq = list.items });
    }

    fn assignExpr(p: *Parser, no_in: bool, outer: ?*Cover) Error!*Node {
        try p.rt.checkStack();
        if (p.isYield()) return p.yieldExpr(no_in);
        var own: Cover = .{};
        const cover = outer orelse &own;
        const saved = cover.*;
        if (outer != null) {
            cover.trailing_comma = none;
            cover.double_proto = none;
        }
        const pos = p.tok.start;
        if (p.tok.t == .lparen or p.tok.t == .name) p.potential_arrow = pos;
        const saved_no_in = p.no_in_at;
        defer p.no_in_at = saved_no_in;
        if (no_in) p.no_in_at = pos;
        const left = try p.conditional(no_in, cover);
        const kind: ast.AssignOp, const op: Op = switch (p.tok.t) {
            .assign => .{ .assign, .nop },
            .plus_assign => .{ .op, .add },
            .minus_assign => .{ .op, .sub },
            .star_assign => .{ .op, .mul },
            .slash_assign => .{ .op, .div },
            .percent_assign => .{ .op, .mod },
            .star_star_assign => .{ .op, .exp },
            .shl_assign => .{ .op, .shl },
            .sar_assign => .{ .op, .sar },
            .shr_assign => .{ .op, .shr },
            .amp_assign => .{ .op, .bit_and },
            .pipe_assign => .{ .op, .bit_or },
            .caret_assign => .{ .op, .bit_xor },
            .and_assign => .{ .@"and", .nop },
            .or_assign => .{ .@"or", .nop },
            .nullish_assign => .{ .nullish, .nop },
            else => {
                if (outer == null) try p.checkCover(cover) else {
                    if (saved.trailing_comma != none) cover.trailing_comma = saved.trailing_comma;
                    if (saved.double_proto != none) cover.double_proto = saved.double_proto;
                }
                return left;
            },
        };
        if (left.data == .function and left.data.function.kind.arrow and !left.paren) return p.unexpected();
        if (kind == .assign) {
            switch (left.data) {
                .array, .object => {
                    if (cover.trailing_comma != none) return p.fail(cover.trailing_comma, "Rest element must be last element", .{});
                    if (left.paren) return p.fail(left.pos, "Invalid left-hand side in assignment", .{});
                    try p.toPattern(left, false);
                },
                else => try p.checkSimpleTarget(left, "in assignment"),
            }
        } else {
            if (kind != .op and left.data == .call) return p.fail(left.pos, "Invalid left-hand side in assignment", .{});
            try p.checkSimpleTarget(left, "in assignment");
        }
        if (cover.shorthand != none and cover.shorthand >= left.pos) cover.shorthand = none;
        cover.trailing_comma = saved.trailing_comma;
        cover.double_proto = saved.double_proto;
        try p.advance();
        const value = try p.assignExpr(no_in, null);
        if (outer == null) try p.checkCover(cover);
        return p.node(pos, .{ .assign = .{ .kind = kind, .op = op, .target = left, .value = value } });
    }

    fn isYield(p: *Parser) bool {
        return p.tok.t == .name and p.tok.kw == .yield and !p.tok.escaped and p.ctx.is_gen;
    }

    fn yieldExpr(p: *Parser, no_in: bool) Error!*Node {
        const pos = p.tok.start;
        if (p.ctx.yield_pos == none) p.ctx.yield_pos = pos;
        try p.advance();
        var delegate = false;
        var arg: ?*Node = null;
        if (!p.canInsertSemi()) {
            delegate = try p.eat(.star);
            const ends = switch (p.tok.t) {
                .rparen, .rbracket, .rbrace, .comma, .semi, .colon, .eof => true,
                .template => false,
                .name => p.isKw(.in),
                else => false,
            };
            if (delegate or !ends) arg = try p.assignExpr(no_in, null);
        }
        return p.node(pos, .{ .yield = .{ .arg = arg, .delegate = delegate } });
    }

    fn conditional(p: *Parser, no_in: bool, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        const c = try p.binary(no_in, cover);
        if (p.tok.t != .question or isArrow(c)) return c;
        try p.advance();
        const then = try p.assignExpr(false, null);
        try p.expect(.colon);
        const other = try p.assignExpr(no_in, null);
        return p.node(pos, .{ .cond = .{ .cond = c, .then = then, .other = other } });
    }

    fn isArrow(n: *Node) bool {
        return n.data == .function and n.data.function.kind.arrow and !n.paren;
    }

    const Prec = struct { prec: u8, op: Op, logic: ?ast.AssignOp = null };

    fn precedence(p: *Parser, no_in: bool) ?Prec {
        return switch (p.tok.t) {
            .nullish => .{ .prec = 1, .op = .nop, .logic = .nullish },
            .or_or => .{ .prec = 1, .op = .nop, .logic = .@"or" },
            .and_and => .{ .prec = 2, .op = .nop, .logic = .@"and" },
            .pipe => .{ .prec = 3, .op = .bit_or },
            .caret => .{ .prec = 4, .op = .bit_xor },
            .amp => .{ .prec = 5, .op = .bit_and },
            .eq => .{ .prec = 6, .op = .eq },
            .ne => .{ .prec = 6, .op = .ne },
            .seq => .{ .prec = 6, .op = .seq },
            .sne => .{ .prec = 6, .op = .sne },
            .lt => .{ .prec = 7, .op = .lt },
            .gt => .{ .prec = 7, .op = .gt },
            .le => .{ .prec = 7, .op = .le },
            .ge => .{ .prec = 7, .op = .ge },
            .shl => .{ .prec = 8, .op = .shl },
            .sar => .{ .prec = 8, .op = .sar },
            .shr => .{ .prec = 8, .op = .shr },
            .plus => .{ .prec = 9, .op = .add },
            .minus => .{ .prec = 9, .op = .sub },
            .star => .{ .prec = 10, .op = .mul },
            .slash => .{ .prec = 10, .op = .div },
            .percent => .{ .prec = 10, .op = .mod },
            .star_star => .{ .prec = 11, .op = .exp },
            .name => if (p.isKw(.instanceof))
                .{ .prec = 7, .op = .instanceof }
            else if (p.isKw(.in) and !no_in) .{ .prec = 7, .op = .in } else null,
            else => null,
        };
    }

    fn binary(p: *Parser, no_in: bool, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        if (p.tok.t == .private_name) {
            // `#x in obj`, only as the left operand of `in`.
            const t = p.tok;
            try p.advance();
            if (!p.isKw(.in) or no_in) return p.unexpectedTok(t);
            try p.privateRef(t);
            const n = try p.node(pos, .{ .private_name = t.str.? });
            return p.binaryRest(n, pos, 0, no_in);
        }
        const left = try p.unary(cover);
        if (isArrow(left)) return left;
        return p.binaryRest(left, pos, 0, no_in);
    }

    /// Precedence climbing; iterative on the left so `a+b+c+...` does not recurse.
    fn binaryRest(p: *Parser, first: *Node, pos: u32, min: u8, no_in: bool) Error!*Node {
        var left = first;
        while (p.precedence(no_in)) |op| {
            if (op.prec <= min) break;
            if (left.data == .private_name and op.op != .in) return p.fail(left.pos, "Unexpected private name", .{});
            const op_tok = p.tok;
            try p.advance();
            const rpos = p.tok.start;
            // `**` is right-associative.
            const rmin = if (op.op == .exp) op.prec - 1 else op.prec;
            if (p.tok.t == .private_name) return p.unexpected();
            var right = try p.unary(null);
            if (isArrow(right)) return p.unexpectedTok(p.tok);
            right = try p.binaryRest(right, rpos, rmin, no_in);
            if (left.data == .private_name) {
                left = try p.node(pos, .{ .private_in = .{ .name = left.data.private_name, .right = right } });
            } else if (op.logic) |l| {
                if (mixesNullish(left, l) or mixesNullish(right, l)) return p.unexpectedTok(op_tok);
                left = try p.node(pos, .{ .logical = .{ .op = l, .left = left, .right = right } });
            } else left = try p.node(pos, .{ .binary = .{ .op = op.op, .left = left, .right = right } });
        }
        return left;
    }

    fn mixesNullish(n: *Node, op: ast.AssignOp) bool {
        if (n.paren or n.data != .logical) return false;
        return (n.data.logical.op == .nullish) != (op == .nullish);
    }

    fn unary(p: *Parser, cover: ?*Cover) Error!*Node {
        try p.rt.checkStack();
        const pos = p.tok.start;
        const op: ?ast.UnaryOp = switch (p.tok.t) {
            .plus => .plus,
            .minus => .neg,
            .bang => .not,
            .tilde => .bit_not,
            .name => if (p.isKw(.typeof)) .typeof else if (p.isKw(.void)) .void else if (p.isKw(.delete)) .delete else null,
            .inc, .dec => {
                const inc = p.tok.t == .inc;
                try p.advance();
                const arg = try p.unary(null);
                try p.checkSimpleTarget(arg, "expression in prefix operation");
                return p.node(pos, .{ .update = .{ .inc = inc, .prefix = true, .arg = arg } });
            },
            else => null,
        };
        if (op) |o| {
            try p.advance();
            const arg = try p.unary(null);
            if (isArrow(arg)) return p.unexpected();
            if (o == .delete) {
                if (p.lx.strict and arg.data == .ident)
                    return p.fail(pos, "Delete of an unqualified identifier in strict mode.", .{});
                var inner = arg;
                while (inner.data == .chain) inner = inner.data.chain;
                if (inner.data == .private_member) return p.fail(pos, "Private fields can not be deleted", .{});
            }
            if (p.tok.t == .star_star) return p.powError();
            return p.node(pos, .{ .unary = .{ .op = o, .arg = arg } });
        }
        if (p.isAwait()) {
            if (p.ctx.await_pos == none) p.ctx.await_pos = pos;
            if (!p.ctx.in_function) p.program.has_tla = true;
            try p.advance();
            const arg = try p.unary(null);
            const n = try p.node(pos, .{ .await = arg });
            if (p.tok.t == .star_star) return p.powError();
            return n;
        }
        const e = try p.leftHandSide(cover);
        if ((p.tok.t == .inc or p.tok.t == .dec) and !p.tok.nl_before) {
            if (isArrow(e)) return p.unexpected();
            try p.checkSimpleTarget(e, "expression in postfix operation");
            const inc = p.tok.t == .inc;
            try p.advance();
            return p.node(pos, .{ .update = .{ .inc = inc, .prefix = false, .arg = e } });
        }
        return e;
    }

    fn powError(p: *Parser) Error {
        return p.fail(p.tok.start, "Unary operator used immediately before exponentiation expression. Parenthesis must be used to disambiguate operator precedence", .{});
    }

    fn isAwait(p: *Parser) bool {
        return p.tok.t == .name and p.tok.kw == .await and !p.tok.escaped and p.ctx.is_async;
    }

    fn leftHandSide(p: *Parser, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        const may_arrow = p.potential_arrow == pos;
        const refs = p.scope.refs.items.len;
        const kids = p.scope.children.items.len;
        const base = try p.primary(cover);
        if (isArrow(base)) return base;
        return p.subscripts(base, pos, false, if (may_arrow) .{ refs, kids } else null);
    }

    fn subscripts(p: *Parser, first: *Node, pos: u32, no_calls: bool, arrow_marks: ?[2]usize) Error!*Node {
        const maybe_async = arrow_marks != null and first.data == .ident and !first.paren and
            first.data.ident == p.rt.atom(.async) and first.end - first.pos == 5 and !p.tok.nl_before;
        var e = first;
        var chained = false;
        while (true) {
            var optional = false;
            if (p.tok.t == .question_dot) {
                if (no_calls) return p.fail(p.tok.start, "Invalid optional chain from new expression", .{});
                try p.advance();
                optional = true;
                chained = true;
                if (p.tok.t == .template) return p.fail(p.tok.start, "Invalid tagged template on optional chain", .{});
            }
            switch (p.tok.t) {
                .lbracket => {
                    try p.advance();
                    const i = try p.expression(false, null);
                    try p.expect(.rbracket);
                    e = try p.node(pos, .{ .index = .{ .object = e, .index = i, .optional = optional } });
                },
                .lparen => {
                    if (no_calls) break;
                    const saved = p.ctx;
                    p.ctx.yield_pos = none;
                    p.ctx.await_pos = none;
                    p.ctx.await_ident_pos = none;
                    var cover: Cover = .{};
                    const args = try p.arguments(if (maybe_async and !optional) &cover else null);
                    if (maybe_async and !optional and e == first and p.tok.t == .arrow and !p.tok.nl_before) {
                        try p.checkArrowParams(&cover);
                        if (p.ctx.await_ident_pos != none) return p.fail(p.ctx.await_ident_pos, "Unexpected reserved word", .{});
                        p.ctx = saved;
                        return p.arrow(pos, args, true, arrow_marks.?);
                    }
                    try p.checkCover(&cover);
                    if (saved.yield_pos != none) p.ctx.yield_pos = saved.yield_pos;
                    if (saved.await_pos != none) p.ctx.await_pos = saved.await_pos;
                    if (saved.await_ident_pos != none) p.ctx.await_ident_pos = saved.await_ident_pos;
                    if (e.data == .ident and e.data.ident == p.rt.atom(.eval) and !optional)
                        try p.ref(try p.atom(".eval"), pos);
                    e = try p.node(pos, .{ .call = .{ .callee = e, .args = args, .optional = optional } });
                },
                .template => {
                    if (chained) return p.fail(p.tok.start, "Invalid tagged template on optional chain", .{});
                    const quasi = try p.templateLiteral(true);
                    e = try p.node(pos, .{ .tagged = .{ .tag = e, .quasi = quasi } });
                },
                else => {
                    if (!optional and p.tok.t != .dot) break;
                    if (!optional) try p.advance();
                    const t = p.tok;
                    if (t.t == .private_name) {
                        if (e.data == .super) return p.fail(t.start, "Unexpected private field", .{});
                        try p.advance();
                        try p.privateRef(t);
                        e = try p.node(pos, .{ .private_member = .{ .object = e, .name = t.str.?, .optional = optional } });
                    } else {
                        if (t.t != .name) return p.unexpected();
                        try p.advance();
                        e = try p.node(pos, .{ .member = .{ .object = e, .name = t.str.?, .optional = optional } });
                    }
                },
            }
        }
        return if (chained) p.node(pos, .{ .chain = e }) else e;
    }

    fn privateRef(p: *Parser, t: Token) Error!void {
        var s: ?*Scope = p.scope;
        while (s) |x| : (s = x.parent) if (x.kind == .class) break;
        if (s == null and !p.eval_private)
            return p.fail(t.start, "Private field '{f}' must be declared in an enclosing class", .{p.rt.fmtStr(t.str.?)});
        try p.ref(t.str.?, t.start);
    }

    fn arguments(p: *Parser, cover: ?*Cover) Error![]*Node {
        try p.expect(.lparen);
        var list: std.ArrayList(*Node) = .empty;
        while (p.tok.t != .rparen) {
            const pos = p.tok.start;
            if (try p.eat(.ellipsis)) {
                const e = try p.assignExpr(false, cover);
                try list.append(p.arena, try p.node(pos, .{ .spread = e }));
                if (p.tok.t == .comma) if (cover) |c| {
                    if (c.trailing_comma == none) c.trailing_comma = p.tok.start;
                };
            } else try list.append(p.arena, try p.assignExpr(false, cover));
            if (p.tok.t != .rparen) try p.expect(.comma);
        }
        try p.advance();
        return list.items;
    }

    fn primary(p: *Parser, cover: ?*Cover) Error!*Node {
        const t = p.tok;
        const pos = t.start;
        switch (t.t) {
            .number => {
                try p.advance();
                return p.node(pos, .{ .number = t.num });
            },
            .bigint => {
                try p.advance();
                const v = (try bigint.parse(p.rt, t.str.?.flat(), @intFromFloat(t.num))) orelse return p.unexpectedTok(t);
                return p.node(pos, .{ .bigint = v });
            },
            .string => {
                try p.advance();
                return p.node(pos, .{ .string = t.str.? });
            },
            .template => {
                const lit = try p.templateLiteral(false);
                return p.node(pos, .{ .template = lit });
            },
            .slash, .slash_assign => {
                const r = try p.lx.rescanRegExp(t);
                p.tok = r;
                const flags = regexp.Flags.parse(r.raw.?.flat()) orelse
                    return p.fail(pos, "Invalid regular expression flags", .{});
                const prog = try p.rt.compileRegExp(r.str.?.flat(), flags, .{ .src = p.lx.src, .pos = pos });
                p.regexps.append(p.rt.gpa, prog) catch |e| {
                    prog.release(p.rt.gpa);
                    return e;
                };
                try p.advance();
                return p.node(pos, .{ .regexp = .{ .source = r.str.?, .flags = r.raw.?, .program = prog } });
            },
            .lparen => return p.paren(),
            .lbracket => return p.arrayLiteral(cover),
            .lbrace => return p.objectLiteral(cover),
            .name => {},
            else => return p.unexpected(),
        }
        if (!t.escaped) switch (t.kw) {
            .this => {
                try p.advance();
                try p.ref(try p.atom(".this"), pos);
                return p.node(pos, .this);
            },
            .null => {
                try p.advance();
                return p.node(pos, .null);
            },
            .true => {
                try p.advance();
                return p.node(pos, .true);
            },
            .false => {
                try p.advance();
                return p.node(pos, .false);
            },
            .function => return p.functionExpr(false),
            .class => return p.node(pos, .{ .class = try p.class(false, false) }),
            .new => return p.newExpr(),
            .super => return p.superExpr(),
            .import => return p.importExpr(),
            .async => {
                const n = try p.peek();
                if (n.t == .name and n.kw == .function and !n.escaped and !n.nl_before) {
                    try p.advance();
                    return p.functionExprAt(pos, true);
                }
                if (n.t == .name and !n.nl_before and p.potential_arrow == pos) {
                    // `async x => ...`
                    const save_lx = p.lx.pos;
                    const save_tok = p.tok;
                    try p.advance();
                    const after = try p.peek();
                    if (after.t == .arrow and !after.nl_before) {
                        const marks = [2]usize{ p.scope.refs.items.len, p.scope.children.items.len };
                        if (p.tok.kw == .await) return p.unexpected();
                        const id = try p.bindingIdent();
                        const list = try p.arena.dupe(*Node, &.{id});
                        return p.arrow(pos, list, true, marks);
                    }
                    p.lx.pos = save_lx;
                    p.tok = save_tok;
                }
            },
            else => {},
        };
        const marks = [2]usize{ p.scope.refs.items.len, p.scope.children.items.len };
        const can_arrow = p.potential_arrow == pos;
        const id = try p.identRef();
        if (can_arrow and p.tok.t == .arrow and !p.tok.nl_before) {
            const list = try p.arena.dupe(*Node, &.{id});
            return p.arrow(pos, list, false, marks);
        }
        return id;
    }

    /// A parenthesized expression, or the parameters of an arrow function.
    fn paren(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        const can_arrow = p.potential_arrow == pos;
        const marks = [2]usize{ p.scope.refs.items.len, p.scope.children.items.len };
        const saved = p.ctx;
        p.ctx.yield_pos = none;
        p.ctx.await_pos = none;
        p.ctx.await_ident_pos = none;
        try p.advance();
        var cover: Cover = .{};
        var list: std.ArrayList(*Node) = .empty;
        var only_params: ?Token = null;
        const inner = p.tok.start;
        while (p.tok.t != .rparen) {
            if (p.tok.t == .ellipsis) {
                only_params = p.tok;
                const at = p.tok.start;
                try p.advance();
                const target = try p.bindingTarget();
                if (p.tok.t == .assign) return p.fail(p.tok.start, "Rest parameter may not have a default initializer", .{});
                try list.append(p.arena, try p.node(at, .{ .rest = target }));
                if (p.tok.t == .comma) return p.fail(p.tok.start, "Rest parameter must be last formal parameter", .{});
                break;
            }
            try list.append(p.arena, try p.assignExpr(false, &cover));
            if (p.tok.t != .rparen) {
                try p.expect(.comma);
                if (p.tok.t == .rparen) only_params = p.tok;
            }
        }
        const close = p.tok;
        try p.expect(.rparen);
        if (can_arrow and p.tok.t == .arrow and !p.tok.nl_before) {
            try p.checkArrowParams(&cover);
            const ident_await = p.ctx.await_ident_pos;
            p.ctx = saved;
            if (saved.await_ident_pos == none) p.ctx.await_ident_pos = ident_await;
            return p.arrow(pos, list.items, false, marks);
        }
        if (only_params) |t| return p.unexpectedTok(t);
        if (list.items.len == 0) return p.unexpectedTok(if (p.tok.t == .eof) close else p.tok);
        try p.checkCover(&cover);
        if (saved.yield_pos != none) p.ctx.yield_pos = saved.yield_pos;
        if (saved.await_pos != none) p.ctx.await_pos = saved.await_pos;
        if (saved.await_ident_pos != none) p.ctx.await_ident_pos = saved.await_ident_pos;
        const e = if (list.items.len == 1) list.items[0] else try p.node(inner, .{ .seq = list.items });
        e.paren = true;
        return e;
    }

    fn checkArrowParams(p: *Parser, cover: *const Cover) Error!void {
        if (cover.trailing_comma != none) return p.fail(cover.trailing_comma, "Rest parameter must be last formal parameter", .{});
        if (p.ctx.yield_pos != none) return p.fail(p.ctx.yield_pos, "Yield expression not allowed in formal parameter", .{});
        if (p.ctx.await_pos != none) return p.fail(p.ctx.await_pos, "Illegal await-expression in formal parameters of async function", .{});
    }

    fn arrow(p: *Parser, pos: u32, param_list: []*Node, is_async: bool, marks: [2]usize) Error!*Node {
        // In async arrows an `await` identifier among the parameters is an error.
        for (param_list) |n| {
            if (n.data == .spread) {
                const inner = n.data.spread;
                n.data = .{ .rest = inner };
                if (n.data.rest.data == .assign) return p.badTarget(n);
                try p.toPattern(n.data.rest, true);
            } else if (n.data != .rest) try p.toPattern(n, true);
        }
        const f = try p.newFunction(pos);
        f.kind = .{ .arrow = true, .is_async = is_async };
        const outer = p.scope;
        const s = try p.arena.create(Scope);
        s.* = .{ .kind = .function, .parent = outer, .func = f };
        // References and scopes made while reading the parameters belong to the arrow.
        try s.refs.appendSlice(p.arena, outer.refs.items[marks[0]..]);
        outer.refs.shrinkRetainingCapacity(marks[0]);
        try s.children.appendSlice(p.arena, outer.children.items[marks[1]..]);
        outer.children.shrinkRetainingCapacity(marks[1]);
        for (s.children.items) |c| c.parent = s;
        try outer.children.append(p.arena, s);
        f.scope = s;
        f.params = param_list;
        p.scope = s;
        const saved = p.ctx;
        p.ctx = .{
            .is_async = is_async,
            .in_function = true,
            .super_prop = saved.super_prop,
            .super_call = saved.super_call,
            .new_target = saved.new_target,
            .in_field = saved.in_field,
            // The ban on `await` stops at the arrow's body.
            .in_static_block = false,
            .labels = p.labels.items.len,
        };
        if (p.tok.t != .arrow) return p.unexpected();
        try p.advance();
        try p.functionBody(f, true, false);
        // An `await` identifier inside still matters to an enclosing async arrow's parameters.
        const ident = p.ctx.await_ident_pos;
        p.ctx = saved;
        if (p.ctx.await_ident_pos == none) p.ctx.await_ident_pos = ident;
        p.scope = outer;
        f.end = p.last_end;
        return p.node(pos, .{ .function = f });
    }

    fn arrayLiteral(p: *Parser, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        var own: Cover = .{};
        const c = cover orelse &own;
        var els: std.ArrayList(?*Node) = .empty;
        while (p.tok.t != .rbracket) {
            if (try p.eat(.comma)) {
                try els.append(p.arena, null);
                continue;
            }
            const at = p.tok.start;
            if (try p.eat(.ellipsis)) {
                const e = try p.assignExpr(false, c);
                try els.append(p.arena, try p.node(at, .{ .spread = e }));
                if (p.tok.t == .comma and c.trailing_comma == none) c.trailing_comma = p.tok.start;
            } else try els.append(p.arena, try p.assignExpr(false, c));
            if (p.tok.t != .rbracket) try p.expect(.comma);
        }
        try p.advance();
        if (cover == null) try p.checkCover(c);
        return p.node(pos, .{ .array = els.items });
    }

    /// A property name: identifier name, string, number or computed.
    fn propertyName(p: *Parser, computed: *bool) Error!*Node {
        const t = p.tok;
        switch (t.t) {
            .name => {
                try p.advance();
                return p.node(t.start, .{ .string = t.str.? });
            },
            .string => {
                try p.advance();
                return p.node(t.start, .{ .string = t.str.? });
            },
            .number => {
                try p.advance();
                return p.node(t.start, .{ .number = t.num });
            },
            .bigint => {
                try p.advance();
                const v = (try bigint.parse(p.rt, t.str.?.flat(), @intFromFloat(t.num))) orelse return p.unexpectedTok(t);
                return p.node(t.start, .{ .string = try bigint.toString(p.rt, v, 10) });
            },
            .lbracket => {
                computed.* = true;
                try p.advance();
                const e = try p.assignExpr(false, null);
                try p.expect(.rbracket);
                return e;
            },
            else => return p.unexpected(),
        }
    }

    fn endsName(p: *Parser) bool {
        return switch (p.tok.t) {
            .comma, .colon, .lparen, .rbrace, .assign, .eof, .semi => true,
            else => false,
        };
    }

    fn objectLiteral(p: *Parser, cover: ?*Cover) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        var own: Cover = .{};
        const c = cover orelse &own;
        var props: std.ArrayList(ast.Property) = .empty;
        var has_proto = false;
        while (p.tok.t != .rbrace) {
            const start = p.tok;
            if (try p.eat(.ellipsis)) {
                const e = try p.assignExpr(false, c);
                if (p.tok.t == .comma and c.trailing_comma == none) c.trailing_comma = p.tok.start;
                try props.append(p.arena, .{ .kind = .spread, .key = e, .value = e });
                if (p.tok.t != .rbrace) try p.expect(.comma);
                continue;
            }
            var prop: ast.Property = .{ .kind = .init, .key = undefined, .value = undefined };
            var is_async = false;
            var is_gen = try p.eat(.star);
            var name_tok = p.tok;
            if (!is_gen and name_tok.t == .name and !name_tok.escaped and
                (name_tok.kw == .get or name_tok.kw == .set or name_tok.kw == .async))
            {
                prop.key = try p.propertyName(&prop.computed);
                if (!p.endsName() and !(name_tok.kw == .async and p.tok.nl_before)) {
                    if (name_tok.kw == .async) {
                        is_async = true;
                        is_gen = try p.eat(.star);
                    } else prop.kind = if (name_tok.kw == .get) .get else .set;
                    name_tok = p.tok;
                    prop.key = try p.propertyName(&prop.computed);
                }
            } else prop.key = try p.propertyName(&prop.computed);

            if (prop.kind != .init) {
                const f = try p.method(start.start, .{ .getter = prop.kind == .get, .setter = prop.kind == .set });
                prop.value = try p.node(start.start, .{ .function = f });
            } else if (is_async or is_gen or p.tok.t == .lparen) {
                prop.kind = .method;
                const f = try p.method(start.start, .{ .is_async = is_async, .is_gen = is_gen });
                prop.value = try p.node(start.start, .{ .function = f });
            } else if (try p.eat(.colon)) {
                prop.value = try p.assignExpr(false, c);
                if (!prop.computed and prop.key.data == .string and prop.key.data.string.len == 9 and
                    (try prop.key.data.string.view(p.rt)).eqlAscii("__proto__"))
                {
                    if (has_proto and c.double_proto == none) c.double_proto = start.start;
                    has_proto = true;
                    prop.kind = .proto;
                }
            } else {
                if (name_tok.t != .name) return p.unexpected();
                try p.checkReserved(name_tok);
                if (p.ctx.in_field and p.isArguments(name_tok.str.?)) return p.unexpectedTok(name_tok);
                if (name_tok.kw == .await and p.ctx.await_ident_pos == none) p.ctx.await_ident_pos = name_tok.start;
                prop.kind = .shorthand;
                try p.ref(name_tok.str.?, name_tok.start);
                const id = try p.node(name_tok.start, .{ .ident = name_tok.str.? });
                prop.value = id;
                if (p.tok.t == .assign) {
                    if (c.shorthand == none) c.shorthand = p.tok.start;
                    try p.advance();
                    const d = try p.assignExpr(false, null);
                    prop.value = try p.node(name_tok.start, .{ .default = .{ .target = id, .value = d } });
                }
            }
            try props.append(p.arena, prop);
            if (p.tok.t != .rbrace) try p.expect(.comma);
        }
        try p.advance();
        if (cover == null) try p.checkCover(c);
        return p.node(pos, .{ .object = props.items });
    }

    fn templateLiteral(p: *Parser, tagged: bool) Error!*ast.TemplateLit {
        var cooked: std.ArrayList(?*String) = .empty;
        var raw: std.ArrayList(*String) = .empty;
        var exprs: std.ArrayList(*Node) = .empty;
        while (true) {
            const t = p.tok;
            if (t.str == null and !tagged) return p.fail(t.start, "Invalid escape sequence in template", .{});
            try cooked.append(p.arena, t.str);
            try raw.append(p.arena, t.raw.?);
            try p.advance();
            if (t.tail) break;
            try exprs.append(p.arena, try p.expression(false, null));
            if (p.tok.t != .rbrace) return p.unexpected();
            p.tok = try p.lx.rescanTemplate(p.tok);
        }
        const lit = try p.arena.create(ast.TemplateLit);
        lit.* = .{ .cooked = cooked.items, .raw = raw.items, .exprs = exprs.items };
        return lit;
    }

    fn newExpr(p: *Parser) Error!*Node {
        try p.rt.checkStack();
        const pos = p.tok.start;
        try p.advance();
        if (try p.eat(.dot)) {
            if (!p.isKw(.target)) return p.unexpected();
            if (!p.ctx.new_target) return p.fail(pos, "new.target expression is not allowed here", .{});
            try p.advance();
            try p.ref(try p.atom(".newtarget"), pos);
            return p.node(pos, .new_target);
        }
        const start = p.tok.start;
        if (p.isKw(.import)) {
            const n = try p.peek();
            if (n.t == .lparen) return p.fail(start, "Cannot use new with import", .{});
        }
        const base = if (p.isKw(.new)) try p.newExpr() else try p.primary(null);
        const callee = try p.subscripts(base, start, true, null);
        const args: []*Node = if (p.tok.t == .lparen) try p.arguments(null) else &.{};
        return p.node(pos, .{ .new = .{ .callee = callee, .args = args } });
    }

    fn superExpr(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        switch (p.tok.t) {
            .lparen => {
                if (!p.ctx.super_call) return p.fail(pos, "'super' keyword unexpected here", .{});
                try p.ref(try p.atom(".this"), pos);
                try p.ref(try p.atom(".newtarget"), pos);
                try p.ref(try p.atom(".func"), pos);
            },
            .dot, .lbracket => {
                if (!p.ctx.super_prop) return p.fail(pos, "'super' keyword unexpected here", .{});
                try p.ref(try p.atom(".this"), pos);
                try p.ref(try p.atom(".home"), pos);
            },
            else => return p.fail(pos, "'super' keyword unexpected here", .{}),
        }
        return p.node(pos, .super);
    }

    fn importExpr(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        if (try p.eat(.dot)) {
            if (!p.isKw(.meta) or !p.lx.module) return p.fail(pos, "Cannot use 'import.meta' outside a module", .{});
            try p.advance();
            return p.node(pos, .import_meta);
        }
        try p.expect(.lparen);
        const spec = try p.assignExpr(false, null);
        var options: ?*Node = null;
        if (try p.eat(.comma)) if (p.tok.t != .rparen) {
            options = try p.assignExpr(false, null);
            _ = try p.eat(.comma);
        };
        try p.expect(.rparen);
        return p.node(pos, .{ .import_call = .{ .spec = spec, .options = options } });
    }

    // Functions ---------------------------------------------------------------------------

    fn newFunction(p: *Parser, pos: u32) Error!*Function {
        const f = try p.arena.create(Function);
        f.* = .{ .pos = pos };
        return f;
    }

    fn enterFunction(p: *Parser, f: *Function) Error!void {
        const s = try p.arena.create(Scope);
        s.* = .{ .kind = .function, .parent = p.scope, .func = f };
        try p.scope.children.append(p.arena, s);
        f.scope = s;
        f.body_scope = s;
        p.scope = s;
    }

    fn functionExpr(p: *Parser, is_async: bool) Error!*Node {
        return p.functionExprAt(p.tok.start, is_async);
    }

    /// At the `function` keyword.
    fn functionExprAt(p: *Parser, pos: u32, is_async: bool) Error!*Node {
        try p.advance();
        const is_gen = try p.eat(.star);
        const f = try p.newFunction(pos);
        f.kind = .{ .is_async = is_async, .generator = is_gen };
        const saved = p.ctx;
        // The name of a function expression follows the function's own yield/await rules.
        p.ctx = .{ .is_async = is_async, .is_gen = is_gen, .in_function = true, .new_target = true, .in_static_block = false };
        if (p.tok.t == .name) {
            const id = p.tok;
            try p.checkReserved(id);
            if (id.kw == .await and is_async) return p.unexpected();
            try p.advance();
            f.name = id.str;
            f.self_name = id.str;
        }
        p.ctx = saved;
        try p.functionRest(f, .{}, false);
        return p.node(pos, .{ .function = f });
    }

    const MethodOpts = struct {
        is_async: bool = false,
        is_gen: bool = false,
        getter: bool = false,
        setter: bool = false,
        constructor: bool = false,
        derived: bool = false,
    };

    /// Parameters and body of a method, at `(`.
    fn method(p: *Parser, pos: u32, o: MethodOpts) Error!*Function {
        const f = try p.newFunction(pos);
        f.kind = .{ .is_async = o.is_async, .generator = o.is_gen, .method = !o.constructor, .class_constructor = o.constructor, .derived = o.derived };
        f.getter = o.getter;
        f.setter = o.setter;
        try p.functionRest(f, .{ .super_prop = true, .super_call = o.derived }, true);
        if (o.getter and f.params.len != 0) return p.fail(pos, "Getter must not have any formal parameters.", .{});
        if (o.setter and (f.params.len != 1 or f.params[0].data == .rest))
            return p.fail(pos, "Setter must have exactly one formal parameter.", .{});
        return f;
    }

    fn functionRest(p: *Parser, f: *Function, extra: Ctx, unique: bool) Error!void {
        try p.rt.checkStack();
        const outer = p.scope;
        const saved = p.ctx;
        try p.enterFunction(f);
        p.ctx = extra;
        p.ctx.is_async = f.kind.is_async;
        p.ctx.is_gen = f.kind.generator;
        p.ctx.in_function = true;
        p.ctx.new_target = true;
        p.ctx.labels = p.labels.items.len;
        try p.expect(.lparen);
        f.params = try p.params();
        if (p.ctx.yield_pos != none) return p.fail(p.ctx.yield_pos, "Yield expression not allowed in formal parameter", .{});
        if (p.ctx.await_pos != none) return p.fail(p.ctx.await_pos, "Illegal await-expression in formal parameters of async function", .{});
        try p.functionBody(f, false, unique);
        p.ctx = saved;
        p.scope = outer;
        f.end = p.last_end;
    }

    /// Formal parameters up to and including `)`.
    fn params(p: *Parser) Error![]*Node {
        var list: std.ArrayList(*Node) = .empty;
        while (p.tok.t != .rparen) {
            const pos = p.tok.start;
            if (try p.eat(.ellipsis)) {
                const t = try p.bindingTarget();
                if (p.tok.t == .assign) return p.fail(p.tok.start, "Rest parameter may not have a default initializer", .{});
                try list.append(p.arena, try p.node(pos, .{ .rest = t }));
                if (p.tok.t != .rparen) return p.fail(p.tok.start, "Rest parameter must be last formal parameter", .{});
                break;
            }
            try list.append(p.arena, try p.bindingElement());
            if (p.tok.t != .rparen) try p.expect(.comma);
        }
        try p.advance();
        return list.items;
    }

    fn hasExpr(p: *Parser, n: *Node) Error!bool {
        try p.rt.checkStack();
        switch (n.data) {
            .default => return true,
            .rest => |r| return p.hasExpr(r),
            .array_pattern => |els| for (els) |e| if (e) |x| if (try p.hasExpr(x)) return true,
            .object_pattern => |o| for (o.props) |x| if (x.computed or try p.hasExpr(x.value)) return true,
            else => {},
        }
        return false;
    }

    /// Declare the parameters and read the body. Scope and context are already the
    /// function's own.
    fn functionBody(p: *Parser, f: *Function, is_arrow: bool, unique: bool) Error!void {
        const outer_strict = p.lx.strict;
        const rest = f.params;
        f.kind.simple_params = for (rest) |n| {
            if (n.data != .ident) break false;
        } else true;
        for (rest) |n| {
            if (n.data == .default or n.data == .rest) break;
            f.length +|= 1;
        }
        const expr_body = is_arrow and p.tok.t != .lbrace;
        if (!expr_body) {
            if (p.tok.t != .lbrace) return p.unexpected();
            // Directives decide strictness before the parameters are checked.
            const lx = p.lx;
            const tok = p.tok;
            const use_strict = try p.hasUseStrict();
            p.lx = lx;
            p.tok = tok;
            if (use_strict) |at| {
                if (!f.kind.simple_params)
                    return p.fail(at, "Illegal 'use strict' directive in function with non-simple parameter list", .{});
                p.lx.strict = true;
            }
        }
        f.kind.strict = p.lx.strict;
        if (p.lx.strict) if (f.name) |n| if (!f.kind.method and !f.kind.class_constructor)
            try p.checkBindingName(n, f.pos, .@"var");
        var dups: std.AutoHashMapUnmanaged(*String, void) = .empty;
        const check_dups = p.lx.strict or !f.kind.simple_params or is_arrow or unique;
        for (rest) |n| {
            try p.declarePattern(n, .param, if (check_dups) &dups else null);
            if (!f.has_param_exprs) f.has_param_exprs = try p.hasExpr(n);
        }
        f.body_scope = f.scope;
        if (f.has_param_exprs) f.body_scope = try p.pushScope(.body);
        if (expr_body) {
            f.expr_body = try p.assignExpr(p.no_in_at == f.pos, null);
            try p.finishVarScope(f);
        } else {
            try p.advance();
            var list: std.ArrayList(*Node) = .empty;
            try p.directives(&list);
            while (p.tok.t != .rbrace) try list.append(p.arena, try p.statement(.list));
            f.body = list.items;
            try p.finishVarScope(f);
            p.lx.strict = outer_strict;
            // Leaves p.tok after the brace, lexed with the outer strictness.
            try p.advance();
        }
        p.lx.strict = outer_strict;
        if (f.body_scope != f.scope) {
            // Body variables that share a parameter's name start with its value.
            for (f.body_scope.vars.keys(), f.body_scope.vars.values()) |name, x| {
                if (!x.lexical and (f.scope.vars.contains(name) or p.isArguments(name)))
                    try f.scope.refs.append(p.arena, .{ .name = name, .pos = none - 1 });
            }
            p.scope = f.scope;
        }
    }

    fn isDirectiveEnd(t: Token) bool {
        return switch (t.t) {
            .semi, .rbrace, .eof => true,
            else => t.nl_before and switch (t.t) {
                // These continue the expression on the next line.
                .lparen, .lbracket, .dot, .question_dot, .template, .comma, .question, .plus, .minus, .star, .slash, .percent, .star_star, .lt, .gt, .le, .ge, .eq, .ne, .seq, .sne, .shl, .sar, .shr, .amp, .pipe, .caret, .and_and, .or_or, .nullish, .assign => false,
                .name => t.kw != .in and t.kw != .instanceof,
                else => true,
            },
        };
    }

    /// Scan the directive prologue after `{` for "use strict"; the caller rewinds.
    fn hasUseStrict(p: *Parser) Error!?u32 {
        try p.advance();
        while (p.tok.t == .string) {
            const t = p.tok;
            const n = try p.peek();
            if (!isDirectiveEnd(n)) return null;
            if (p.isUseStrict(t)) return t.start;
            try p.advance();
            if (p.tok.t == .semi) try p.advance();
        }
        return null;
    }

    fn isUseStrict(p: *Parser, t: Token) bool {
        const raw = p.lx.src.slice(t.start, t.end);
        return raw.eqlAscii("'use strict'") or raw.eqlAscii("\"use strict\"");
    }

    /// Read the directive prologue, turning strict mode on when asked to.
    fn directives(p: *Parser, list: *std.ArrayList(*Node)) Error!void {
        var octal: ?Token = null;
        while (p.tok.t == .string) {
            const t = p.tok;
            const n = try p.peek();
            if (!isDirectiveEnd(n)) return;
            if (t.octal) octal = t;
            if (p.isUseStrict(t)) {
                p.lx.strict = true;
                if (octal) |o| return p.octalError(o);
            }
            try p.advance();
            const s = try p.node(t.start, .{ .string = t.str.? });
            try p.semicolon();
            try list.append(p.arena, try p.node(t.start, .{ .expr = s }));
        }
    }

    /// Annex B.3.3: decide which block functions also become variables of this function.
    fn finishVarScope(p: *Parser, f: *Function) Error!void {
        for (f.annexb.items) |n| {
            const d = &n.data.function_decl;
            const name = d.func.name.?;
            // `scope` of the declaration is the parent of the function's own scope.
            var s = d.func.scope.parent.?.parent.?;
            const ok = while (true) : (s = s.parent.?) {
                if (s.isVarScope()) break !conflicts(s, name);
                if (s.vars.get(name)) |x| if (x.lexical and x.kind != .catch_param) break false;
            };
            if (!ok) continue;
            d.annexb = true;
            if (!s.vars.contains(name)) try s.vars.put(p.arena, name, .{ .kind = .variable });
        }
    }

    fn conflicts(s: *Scope, name: *String) bool {
        if (s.vars.get(name)) |x| {
            if (x.lexical or x.is_param) return true;
        }
        if (s.kind == .body) if (s.parent.?.vars.get(name)) |x| if (x.is_param) return true;
        return false;
    }

    // Classes -----------------------------------------------------------------------------

    fn class(p: *Parser, need_name: bool, declaration: bool) Error!*ast.Class {
        try p.rt.checkStack();
        const pos = p.tok.start;
        const outer_strict = p.lx.strict;
        p.lx.strict = true;
        try p.advance();
        const c = try p.arena.create(ast.Class);
        var name: ?*String = null;
        if (p.tok.t == .name and !p.isKw(.extends)) {
            const id = try p.bindingIdent();
            name = id.data.ident;
            try p.checkBindingName(name.?, id.pos, .class);
            if (declaration) try p.declare(name.?, .class, id.pos);
        } else if (need_name) return p.unexpected();
        const outer = try p.pushScope(.block);
        if (name) |n| try outer.vars.put(p.arena, n, .{ .kind = .constant, .lexical = true, .init_pos = none });
        c.* = .{ .name = name, .heritage = null, .constructor = null, .elements = &.{}, .scope = undefined, .name_scope = outer, .pos = pos, .end = 0 };
        if (try p.eatKw(.extends)) {
            const at = p.tok.start;
            const e = try p.primary(null);
            c.heritage = try p.subscripts(e, at, false, null);
            if (isArrow(c.heritage.?)) return p.unexpected();
        }
        const s = try p.pushScope(.class);
        c.scope = s;
        try p.expect(.lbrace);
        var els: std.ArrayList(ast.ClassElement) = .empty;
        // Private names may be declared twice only as a getter/setter pair.
        var private: std.AutoHashMapUnmanaged(*String, struct { get: bool, set: bool, static: bool }) = .empty;
        while (p.tok.t != .rbrace) {
            if (try p.eat(.semi)) continue;
            const e = (try p.classElement(c)) orelse continue;
            if (e.key) |k| if (!e.computed and k.data == .private_name) {
                const g = try private.getOrPut(p.arena, k.data.private_name);
                if (g.found_existing) {
                    const x = g.value_ptr;
                    const pair = x.static == e.is_static and ((e.kind == .get and !x.get and x.set) or (e.kind == .set and !x.set and x.get));
                    if (!pair) return p.redeclared(k.data.private_name, k.pos);
                    x.get = true;
                    x.set = true;
                } else {
                    g.value_ptr.* = .{ .get = e.kind == .get, .set = e.kind == .set, .static = e.is_static };
                    try s.vars.put(p.arena, k.data.private_name, .{ .kind = .internal });
                }
            };
            try els.append(p.arena, e);
        }
        p.lx.strict = outer_strict;
        try p.advance();
        c.elements = els.items;
        c.end = p.last_end;
        if (name) |n| outer.vars.getPtr(n).?.init_pos = p.last_end;
        p.popScope();
        p.popScope();
        if (declaration) if (name) |n| {
            if (p.scope.vars.getPtr(n)) |x| x.init_pos = p.last_end;
        };
        return c;
    }

    /// The function that will run field initializers, created on first use.
    fn elementFunction(p: *Parser, c: *ast.Class, is_static: bool) Error!*Function {
        const slot = if (is_static) &c.statics else &c.fields;
        if (slot.*) |f| return f;
        const f = try p.newFunction(c.pos);
        f.kind = .{ .method = true, .strict = true, .class_fields = true };
        const cur = p.scope;
        p.scope = c.scope;
        try p.enterFunction(f);
        try p.ref(try p.atom(".this"), c.pos);
        try p.ref(try p.atom(".home"), c.pos);
        p.scope = cur;
        f.end = f.pos;
        slot.* = f;
        return f;
    }

    fn classElement(p: *Parser, c: *ast.Class) Error!?ast.ClassElement {
        var start = p.tok.start;
        var e: ast.ClassElement = .{ .kind = .method, .is_static = false };
        var is_async = false;
        var is_gen = false;
        var name_tok = p.tok;
        // Modifiers are names too when something that ends a name follows.
        if (p.isKw(.static)) {
            const n = try p.peek();
            if (n.t == .lbrace) {
                try p.advance();
                return try p.staticBlock(c, start);
            }
            if (!endsElementName(n)) {
                e.is_static = true;
                try p.advance();
                // `static` is not part of the method's source text.
                start = p.tok.start;
                name_tok = p.tok;
            }
        }
        if (p.isKw(.async)) {
            const n = try p.peek();
            if (!endsElementName(n) and !n.nl_before) {
                is_async = true;
                try p.advance();
            }
        }
        if (try p.eat(.star)) is_gen = true;
        if (!is_async and !is_gen and (p.isKw(.get) or p.isKw(.set))) {
            const n = try p.peek();
            // `get *m(){}` is a field named get, then a generator, when a newline intervenes.
            if (!endsElementName(n) and n.t != .star) {
                e.kind = if (p.isKw(.get)) .get else .set;
                try p.advance();
            }
        }
        name_tok = p.tok;
        const key: *Node = if (name_tok.t == .private_name) blk: {
            if (name_tok.str.?.flat().eqlAscii("#constructor"))
                return p.fail(name_tok.start, "Classes may not have a private field named '#constructor'", .{});
            try p.advance();
            try p.ref(name_tok.str.?, name_tok.start);
            break :blk try p.node(name_tok.start, .{ .private_name = name_tok.str.? });
        } else try p.propertyName(&e.computed);
        e.key = key;
        const plain: ?string.View = if (!e.computed and key.data == .string) try key.data.string.view(p.rt) else null;
        const is_ctor_name = plain != null and plain.?.eqlAscii("constructor");

        if (p.tok.t == .lparen or is_async or is_gen or e.kind != .method) {
            const is_ctor = is_ctor_name and !e.is_static;
            if (is_ctor) {
                if (e.kind != .method or is_gen or is_async)
                    return p.fail(key.pos, "Class constructor may not be a{s}", .{if (e.kind != .method) "n accessor" else if (is_gen) " generator" else "n async method"});
                if (c.constructor != null) return p.fail(key.pos, "A class may only have one constructor", .{});
            }
            if (e.is_static and plain != null and plain.?.eqlAscii("prototype"))
                return p.fail(key.pos, "Classes may not have a static property named 'prototype'", .{});
            const f = try p.method(start, .{
                .is_async = is_async,
                .is_gen = is_gen,
                .getter = e.kind == .get,
                .setter = e.kind == .set,
                .constructor = is_ctor,
                .derived = is_ctor and c.heritage != null,
            });
            if (is_ctor) {
                c.constructor = f;
                return null;
            }
            e.value = try p.node(start, .{ .function = f });
            if (key.data == .private_name and !e.computed) {
                // Private methods are installed by the element functions; the closures are
                // made once, when the class is defined, and kept in class scope.
                const host = try p.elementFunction(c, e.is_static);
                e.key_var = try p.tempName();
                try c.scope.vars.put(p.arena, e.key_var.?, .{ .kind = .internal });
                try host.scope.refs.append(p.arena, .{ .name = key.data.private_name, .pos = start });
                try host.scope.refs.append(p.arena, .{ .name = e.key_var.?, .pos = start });
                try host.elements.append(p.arena, e);
            }
            return e;
        }

        // A field.
        e.kind = .field;
        if (is_ctor_name or (e.is_static and plain != null and plain.?.eqlAscii("prototype")))
            return p.fail(key.pos, "Classes may not have a field named '{f}'", .{p.rt.fmtView(plain.?)});
        const host = try p.elementFunction(c, e.is_static);
        if (key.data == .private_name and !e.computed)
            try host.scope.refs.append(p.arena, .{ .name = key.data.private_name, .pos = start });
        if (e.computed) {
            e.key_var = try p.tempName();
            try c.scope.vars.put(p.arena, e.key_var.?, .{ .kind = .internal });
            try host.scope.refs.append(p.arena, .{ .name = e.key_var.?, .pos = start });
        }
        if (p.tok.t == .assign) {
            const saved = p.ctx;
            const scope = p.scope;
            p.ctx = .{ .in_function = true, .super_prop = true, .new_target = true, .in_field = true, .labels = p.labels.items.len };
            p.scope = host.scope;
            try p.advance();
            e.value = try p.assignExpr(false, null);
            p.scope = scope;
            p.ctx = saved;
        }
        try p.semicolon();
        try host.elements.append(p.arena, e);
        return e;
    }

    fn endsElementName(t: Token) bool {
        return switch (t.t) {
            .lparen, .assign, .semi, .rbrace, .eof => true,
            else => false,
        };
    }

    fn tempName(p: *Parser) Error!*String {
        p.temp_count += 1;
        var b: string.Builder = .init(p.rt);
        defer b.deinit();
        try b.print(".t{d}", .{p.temp_count});
        return p.rt.internString(try b.finish());
    }

    /// At the `{` of `static { ... }`.
    fn staticBlock(p: *Parser, c: *ast.Class, start: u32) Error!ast.ClassElement {
        const host = try p.elementFunction(c, true);
        const f = try p.newFunction(start);
        f.kind = .{ .method = true, .strict = true };
        f.is_static_block = true;
        const outer = p.scope;
        const saved = p.ctx;
        p.scope = host.scope;
        try p.enterFunction(f);
        p.ctx = .{ .in_function = true, .super_prop = true, .new_target = true, .in_field = true, .in_static_block = true, .labels = p.labels.items.len };
        try p.advance();
        var list: std.ArrayList(*Node) = .empty;
        while (p.tok.t != .rbrace) try list.append(p.arena, try p.statement(.list));
        f.body = list.items;
        try p.finishVarScope(f);
        p.ctx = saved;
        p.scope = outer;
        try p.advance();
        f.end = p.last_end;
        const e: ast.ClassElement = .{ .kind = .static_block, .is_static = true, .value = try p.node(start, .{ .function = f }) };
        try host.elements.append(p.arena, e);
        return e;
    }

    // Statements --------------------------------------------------------------------------

    /// Where a statement appears: declarations are only allowed in lists.
    const Place = enum { list, single, if_body, label_body };

    fn isLetDecl(p: *Parser, place: Place) Error!bool {
        if (!p.isKw(.let)) return false;
        const n = try p.peek();
        switch (n.t) {
            .lbracket => return true,
            .lbrace => return place == .list,
            .name => {
                if (n.kw == .in or n.kw == .instanceof) if (!n.escaped) return false;
                if (place != .list) return !n.nl_before;
                return true;
            },
            else => return false,
        }
    }

    fn statement(p: *Parser, place: Place) Error!*Node {
        try p.rt.checkStack();
        const pos = p.tok.start;
        switch (p.tok.t) {
            .lbrace => return p.block(null),
            .semi => {
                try p.advance();
                return p.node(pos, .empty);
            },
            .name => if (!p.tok.escaped) switch (p.tok.kw) {
                .@"var" => {
                    try p.advance();
                    const d = try p.varDecls(pos, .@"var", false);
                    try p.semicolon();
                    return d;
                },
                .@"const" => {
                    if (place != .list) return p.unexpected();
                    try p.advance();
                    const d = try p.varDecls(pos, .@"const", false);
                    try p.semicolon();
                    return d;
                },
                .let => if (try p.isLetDecl(place)) {
                    if (place != .list) return p.fail(pos, "Lexical declaration cannot appear in a single-statement context", .{});
                    try p.advance();
                    const d = try p.varDecls(pos, .let, false);
                    try p.semicolon();
                    return d;
                },
                .function => return p.functionDecl(pos, false, place),
                .class => {
                    if (place != .list) return p.unexpected();
                    return p.node(pos, .{ .class_decl = try p.class(true, true) });
                },
                .async => {
                    const n = try p.peek();
                    if (n.t == .name and n.kw == .function and !n.nl_before and !n.escaped) {
                        if (place != .list) return p.fail(pos, "Async functions can only be declared at the top level or inside a block.", .{});
                        try p.advance();
                        return p.functionDecl(pos, true, place);
                    }
                },
                .@"if" => {
                    try p.advance();
                    try p.expect(.lparen);
                    const c = try p.expression(false, null);
                    try p.expect(.rparen);
                    const then = try p.statement(.if_body);
                    const other = if (try p.eatKw(.@"else")) try p.statement(.if_body) else null;
                    return p.node(pos, .{ .@"if" = .{ .cond = c, .then = then, .other = other } });
                },
                .@"for" => return p.forStatement(),
                .@"while" => {
                    try p.advance();
                    try p.expect(.lparen);
                    const c = try p.expression(false, null);
                    try p.expect(.rparen);
                    const b = try p.loopBody();
                    return p.node(pos, .{ .@"while" = .{ .cond = c, .body = b } });
                },
                .do => {
                    try p.advance();
                    const b = try p.loopBody();
                    try p.expectKw(.@"while");
                    try p.expect(.lparen);
                    const c = try p.expression(false, null);
                    try p.expect(.rparen);
                    _ = try p.eat(.semi);
                    return p.node(pos, .{ .do_while = .{ .cond = c, .body = b } });
                },
                .@"break", .@"continue" => return p.jump(),
                .@"return" => {
                    if (!p.ctx.in_function or p.ctx.in_static_block) return p.fail(pos, "Illegal return statement", .{});
                    try p.advance();
                    const e = if (p.tok.t == .semi or p.canInsertSemi()) null else try p.expression(false, null);
                    try p.semicolon();
                    return p.node(pos, .{ .@"return" = e });
                },
                .throw => {
                    try p.advance();
                    if (p.tok.nl_before) return p.fail(p.last_end, "Illegal newline after throw", .{});
                    const e = try p.expression(false, null);
                    try p.semicolon();
                    return p.node(pos, .{ .throw = e });
                },
                .@"try" => return p.tryStatement(),
                .@"switch" => return p.switchStatement(),
                .with => {
                    if (p.lx.strict) return p.fail(pos, "Strict mode code may not include a with statement", .{});
                    try p.advance();
                    try p.expect(.lparen);
                    const o = try p.expression(false, null);
                    try p.expect(.rparen);
                    const s = try p.pushScope(.with);
                    const b = try p.statement(.single);
                    p.popScope();
                    return p.node(pos, .{ .with = .{ .scope = s, .object = o, .body = b } });
                },
                .debugger => {
                    try p.advance();
                    try p.semicolon();
                    return p.node(pos, .debugger);
                },
                .import => {
                    const n = try p.peek();
                    if (n.t != .lparen and n.t != .dot) return p.fail(pos, "Cannot use import statement outside a module", .{});
                },
                else => {},
            },
            else => {},
        }
        // A label is not a reference, so it is recognized before an expression is read.
        if (p.tok.t == .name and (try p.peek()).t == .colon) {
            try p.checkReserved(p.tok);
            const name = p.tok.str.?;
            try p.advance();
            try p.advance();
            for (p.labels.items[p.ctx.labels..]) |l| if (l.name == name)
                return p.fail(pos, "Label '{f}' has already been declared", .{p.rt.fmtStr(name)});
            // `continue label` needs to know whether a loop follows any chain of labels.
            var kind: @FieldType(Label, "kind") = .plain;
            var look = p.lx;
            var t = p.tok;
            while (t.t == .name) {
                if (!t.escaped and (t.kw == .@"for" or t.kw == .@"while" or t.kw == .do)) {
                    kind = .loop;
                    break;
                }
                const colon = look.next() catch |err| switch (err) {
                    error.Throw => {
                        p.rt.exception = .undefined;
                        break;
                    },
                    else => return err,
                };
                if (colon.t != .colon) break;
                t = look.next() catch |err| switch (err) {
                    error.Throw => {
                        p.rt.exception = .undefined;
                        break;
                    },
                    else => return err,
                };
                try p.rt.tick(1);
            }
            try p.labels.append(p.arena, .{ .name = name, .kind = kind });
            const body = try p.statement(if (place == .list or place == .label_body) .label_body else .single);
            _ = p.labels.pop();
            return p.node(pos, .{ .labeled = .{ .label = name, .body = body } });
        }
        const e = try p.expression(false, null);
        try p.semicolon();
        return p.node(pos, .{ .expr = e });
    }

    fn functionDecl(p: *Parser, pos: u32, is_async: bool, place: Place) Error!*Node {
        if (place == .single or (place != .list and p.lx.strict))
            return p.fail(pos, "In strict mode code, functions can only be declared at top level or inside a block.", .{});
        // `if (x) function f(){}` behaves as if wrapped in a block.
        const wrap = place == .if_body;
        const outer: ?*Scope = if (wrap) try p.pushScope(.block) else null;
        try p.advance();
        const is_gen = p.tok.t == .star;
        if (is_gen) {
            if (place != .list) return p.fail(pos, "Generators can only be declared at the top level or inside a block.", .{});
            try p.advance();
        }
        const f = try p.newFunction(pos);
        f.kind = .{ .is_async = is_async, .generator = is_gen };
        const id = try p.bindingIdent();
        const n = try p.functionDeclRest(f, id.data.ident, id.pos, pos);
        if (outer) |s| {
            p.popScope();
            const list = try p.arena.dupe(*Node, &.{n});
            return p.node(pos, .{ .block = .{ .scope = s, .body = list } });
        }
        return n;
    }

    fn functionDeclRest(p: *Parser, f: *Function, name: *String, name_pos: u32, pos: u32) Error!*Node {
        f.name = name;
        try p.checkBindingName(name, name_pos, .@"var");
        const plain = !f.kind.is_async and !f.kind.generator;
        const top = p.scope.isVarScope();
        if (top) {
            if (p.scope.kind == .module) {
                try p.declare(name, .func_block, name_pos);
            } else try p.declare(name, .func_top, name_pos);
        } else {
            // Only plain sloppy functions may repeat in a block.
            if (!plain) if (p.scope.vars.contains(name)) return p.redeclared(name, name_pos);
            try p.declare(name, .func_block, name_pos);
            if (!plain) p.scope.vars.getPtr(name).?.is_function = false;
        }
        try p.functionRest(f, .{}, false);
        const n = try p.node(pos, .{ .function_decl = .{ .func = f, .annexb = false } });
        try p.scope.functions.append(p.arena, n);
        if (!top and plain and !p.lx.strict) try p.varFunction().annexb.append(p.arena, n);
        return n;
    }

    /// The function whose `var` scope encloses the current scope.
    fn varFunction(p: *Parser) *Function {
        var s = p.scope;
        while (!s.isVarScope()) s = s.parent.?;
        return s.func;
    }

    fn block(p: *Parser, scope: ?*Scope) Error!*Node {
        const pos = p.tok.start;
        try p.expect(.lbrace);
        const s = scope orelse try p.pushScope(.block);
        var list: std.ArrayList(*Node) = .empty;
        while (p.tok.t != .rbrace) try list.append(p.arena, try p.statement(.list));
        if (scope == null) p.popScope();
        try p.advance();
        return p.node(pos, .{ .block = .{ .scope = s, .body = list.items } });
    }

    fn varDecls(p: *Parser, pos: u32, kind: ast.VarDeclKind, in_for: bool) Error!*Node {
        const how: Binding = switch (kind) {
            .@"var" => .@"var",
            .let => .let,
            .@"const" => .@"const",
        };
        var list: std.ArrayList(ast.Declarator) = .empty;
        while (true) {
            const target = try p.bindingTarget();
            try p.declarePattern(target, how, null);
            if (kind == .@"var") try p.refPattern(target);
            var value: ?*Node = null;
            if (p.tok.t == .assign) {
                try p.advance();
                value = try p.assignExpr(in_for, null);
            } else if (!(in_for and (p.isKw(.in) or p.isKw(.of)))) {
                if (target.data != .ident) return p.fail(target.pos, "Missing initializer in destructuring declaration", .{});
                if (kind == .@"const") return p.fail(p.tok.start, "Missing initializer in const declaration", .{});
            }
            if (kind != .@"var" and !(in_for and list.items.len == 0 and value == null)) try p.initialized(target);
            try list.append(p.arena, .{ .target = target, .init = value });
            if (!try p.eat(.comma)) break;
        }
        return p.node(pos, .{ .var_decl = .{ .kind = kind, .decls = list.items } });
    }

    /// `var` targets resolve through enclosing `with` and `catch` scopes, so they count as
    /// references.
    fn refPattern(p: *Parser, n: *Node) Error!void {
        switch (n.data) {
            .ident => |name| try p.ref(name, n.pos),
            .array_pattern => |els| for (els) |e| if (e) |x| try p.refPattern(x),
            .object_pattern => |o| {
                for (o.props) |x| try p.refPattern(x.value);
                if (o.rest) |r| try p.refPattern(r);
            },
            .default => |d| try p.refPattern(d.target),
            .rest => |r| try p.refPattern(r),
            else => {},
        }
    }

    fn loopBody(p: *Parser) Error!*Node {
        try p.labels.append(p.arena, .{ .name = null, .kind = .loop });
        const b = try p.statement(.single);
        _ = p.labels.pop();
        return b;
    }

    fn forStatement(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        var is_await = false;
        const await_pos = p.tok.start;
        if (p.isKw(.await)) {
            if (!p.ctx.is_async) return p.unexpected();
            is_await = true;
            if (p.ctx.await_pos == none) p.ctx.await_pos = await_pos;
            if (!p.ctx.in_function) p.program.has_tla = true;
            try p.advance();
        }
        try p.expect(.lparen);
        const s = try p.pushScope(.block);
        defer p.scope = s.parent.?;
        if (p.tok.t == .semi) {
            if (is_await) return p.unexpected();
            return p.forRest(pos, s, null);
        }
        const start = p.tok;
        const kind: ?ast.VarDeclKind = if (p.isKw(.@"var")) .@"var" else if (p.isKw(.@"const")) .@"const" else if (try p.isLetDecl(.list)) .let else null;
        if (kind) |k| {
            try p.advance();
            const d = try p.varDecls(start.start, k, true);
            const decls = d.data.var_decl.decls;
            const is_of = p.isKw(.of);
            if ((is_of or (p.isKw(.in) and !is_await)) and decls.len == 1) {
                if (decls[0].init != null) {
                    // Annex B allows `for (var x = 1 in o)` in sloppy code.
                    if (is_of or p.lx.strict or k != .@"var" or decls[0].target.data != .ident)
                        return p.fail(start.start, "for-{s} loop variable declaration may not have an initializer.", .{if (is_of) "of" else "in"});
                }
                return p.forInOf(pos, s, d, is_of, is_await);
            }
            if (is_await) return p.unexpected();
            if (k != .@"var") {
                if (decls[0].init == null) {
                    if (k == .@"const") return p.fail(p.tok.start, "Missing initializer in const declaration", .{});
                    if (decls[0].target.data != .ident) return p.fail(start.start, "Missing initializer in destructuring declaration", .{});
                    try p.initialized(decls[0].target);
                }
            } else if (decls[0].init == null and decls[0].target.data != .ident)
                return p.fail(start.start, "Missing initializer in destructuring declaration", .{});
            return p.forRest(pos, s, d);
        }
        var cover: Cover = .{};
        const starts_let = p.isKw(.let);
        const starts_async = p.isKw(.async);
        const e = if (is_await) try p.leftHandSide(&cover) else try p.expression(true, &cover);
        const is_of = p.isKw(.of);
        if (is_of or (p.isKw(.in) and !is_await)) {
            if (is_of and starts_let and !e.paren) return p.fail(start.start, "The left-hand side of a for-of loop may not be 'let'.", .{});
            if (is_of and !is_await and starts_async and e.data == .ident and !e.paren and e.end - e.pos == 5)
                return p.fail(start.start, "The left-hand side of a for-of loop may not be 'async'.", .{});
            switch (e.data) {
                .array, .object => {
                    if (cover.trailing_comma != none) return p.fail(cover.trailing_comma, "Rest element must be last element", .{});
                    try p.toPattern(e, false);
                },
                else => try p.checkSimpleTarget(e, "in for-loop"),
            }
            return p.forInOf(pos, s, e, is_of, is_await);
        }
        try p.checkCover(&cover);
        if (is_await) return p.unexpected();
        const init_stmt = try p.node(start.start, .{ .expr = e });
        return p.forRest(pos, s, init_stmt);
    }

    fn forRest(p: *Parser, pos: u32, s: *Scope, init_stmt: ?*Node) Error!*Node {
        try p.expect(.semi);
        const c = if (p.tok.t == .semi) null else try p.expression(false, null);
        try p.expect(.semi);
        const u = if (p.tok.t == .rparen) null else try p.expression(false, null);
        try p.expect(.rparen);
        const b = try p.loopBody();
        return p.node(pos, .{ .@"for" = .{ .scope = s, .init = init_stmt, .cond = c, .update = u, .body = b } });
    }

    fn forInOf(p: *Parser, pos: u32, s: *Scope, left: *Node, is_of: bool, is_await: bool) Error!*Node {
        try p.advance();
        const right = if (is_of) try p.assignExpr(false, null) else try p.expression(false, null);
        if (left.data == .var_decl and left.data.var_decl.kind != .@"var")
            try p.initialized(left.data.var_decl.decls[0].target);
        try p.expect(.rparen);
        const b = try p.loopBody();
        if (is_of) return p.node(pos, .{ .for_of = .{ .scope = s, .left = left, .right = right, .body = b, .is_await = is_await } });
        return p.node(pos, .{ .for_in = .{ .scope = s, .left = left, .right = right, .body = b } });
    }

    fn jump(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        const is_break = p.tok.kw == .@"break";
        try p.advance();
        var name: ?*String = null;
        if (p.tok.t == .name and !p.canInsertSemi()) {
            const t = p.tok;
            try p.checkReserved(t);
            try p.advance();
            name = t.str;
        }
        const labels = p.labels.items[p.ctx.labels..];
        const ok = for (labels) |l| {
            if (name) |n| {
                if (l.name == n) {
                    if (!is_break and l.kind != .loop)
                        return p.fail(pos, "Illegal continue statement: '{f}' does not denote an iteration statement", .{p.rt.fmtStr(n)});
                    break true;
                }
            } else if (l.name == null and (l.kind == .loop or is_break)) break true;
        } else false;
        if (!ok) {
            if (name) |n| return p.fail(pos, "Undefined label '{f}'", .{p.rt.fmtStr(n)});
            if (is_break) return p.fail(pos, "Illegal break statement", .{});
            return p.fail(pos, "Illegal continue statement: no surrounding iteration statement", .{});
        }
        try p.semicolon();
        return p.node(pos, if (is_break) .{ .@"break" = name } else .{ .@"continue" = name });
    }

    fn tryStatement(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        const b = try p.block(null);
        var param: ?*Node = null;
        var handler: ?*Node = null;
        var scope: ?*Scope = null;
        if (try p.eatKw(.@"catch")) {
            const s = try p.pushScope(.catch_clause);
            scope = s;
            if (try p.eat(.lparen)) {
                const t = try p.bindingTarget();
                try p.declarePattern(t, if (t.data == .ident) .catch_simple else .catch_pattern, null);
                param = t;
                try p.expect(.rparen);
            }
            const inner = try p.pushScope(.block);
            inner.catch_body = true;
            handler = try p.block(inner);
            p.popScope();
            p.popScope();
        }
        const fin = if (try p.eatKw(.finally)) try p.block(null) else null;
        if (handler == null and fin == null) return p.fail(p.tok.start, "Missing catch or finally after try", .{});
        return p.node(pos, .{ .@"try" = .{ .block = b, .param = param, .catch_scope = scope, .handler = handler, .finalizer = fin } });
    }

    fn switchStatement(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        try p.expect(.lparen);
        const disc = try p.expression(false, null);
        try p.expect(.rparen);
        try p.expect(.lbrace);
        const s = try p.pushScope(.switch_block);
        try p.labels.append(p.arena, .{ .name = null, .kind = .@"switch" });
        var cases: std.ArrayList(ast.Case) = .empty;
        var has_default = false;
        while (p.tok.t != .rbrace) {
            var test_expr: ?*Node = null;
            if (try p.eatKw(.case)) {
                test_expr = try p.expression(false, null);
            } else {
                const at = p.tok.start;
                try p.expectKw(.default);
                if (has_default) return p.fail(at, "More than one default clause in switch statement", .{});
                has_default = true;
            }
            try p.expect(.colon);
            var body: std.ArrayList(*Node) = .empty;
            while (p.tok.t != .rbrace and !p.isKw(.case) and !p.isKw(.default))
                try body.append(p.arena, try p.statement(.list));
            try cases.append(p.arena, .{ .test_expr = test_expr, .body = body.items });
        }
        _ = p.labels.pop();
        p.popScope();
        try p.advance();
        return p.node(pos, .{ .@"switch" = .{ .scope = s, .disc = disc, .cases = cases.items } });
    }

    // Programs ----------------------------------------------------------------------------

    pub fn parseProgram(p: *Parser, ectx: bytecode.EvalContext) Error!*ast.Program {
        const prog = try p.arena.create(ast.Program);
        const f = try p.newFunction(0);
        prog.* = .{ .func = f };
        p.program = prog;
        const s = try p.arena.create(Scope);
        s.* = .{
            .kind = switch (p.mode) {
                .module => .module,
                .eval => .eval,
                else => .program,
            },
            .parent = null,
            .func = f,
        };
        f.scope = s;
        f.body_scope = s;
        p.scope = s;
        p.ctx = .{
            .super_prop = ectx.super_prop,
            .super_call = ectx.super_call,
            .new_target = ectx.new_target,
            .in_field = ectx.in_field,
            .is_async = p.mode == .module,
        };
        // Hashbang comment.
        if (p.lx.src.len() >= 2 and p.lx.src.at(0) == '#' and p.lx.src.at(1) == '!') p.lx.skipLine();
        try p.advance();
        var list: std.ArrayList(*Node) = .empty;
        try p.directives(&list);
        f.kind.strict = p.lx.strict;
        while (p.tok.t != .eof) {
            const n = if (p.mode == .module) try p.moduleItem() else try p.statement(.list);
            try list.append(p.arena, n);
        }
        f.body = list.items;
        f.end = @intCast(p.lx.src.len());
        f.kind.is_async = p.mode == .module and prog.has_tla;
        try p.finishVarScope(f);
        if (p.mode == .module) try p.checkExports();
        return prog;
    }

    /// `new Function(params, body)`: the source must be exactly one function expression.
    pub fn parseDynamicFunction(p: *Parser) Error!*ast.Program {
        const prog = try p.arena.create(ast.Program);
        const f = try p.newFunction(0);
        prog.* = .{ .func = f };
        p.program = prog;
        const s = try p.arena.create(Scope);
        s.* = .{ .kind = .program, .parent = null, .func = f };
        f.scope = s;
        f.body_scope = s;
        p.scope = s;
        try p.advance();
        const pos = p.tok.start;
        const is_async = p.isKw(.async);
        if (is_async) try p.advance();
        const e = try p.functionExprAt(pos, is_async);
        // The name `anonymous` is not a binding.
        e.data.function.self_name = null;
        if (p.tok.t != .eof) return p.unexpected();
        f.body = try p.arena.dupe(*Node, &.{try p.node(pos, .{ .expr = e })});
        f.end = @intCast(p.lx.src.len());
        return prog;
    }

    /// What follows a module's name: `with { type: "json" }`, which may be missing.
    fn request(p: *Parser, spec: *String) Error!u32 {
        const kind = if (try p.eatKw(.with)) try p.attributes() else null;
        for (p.program.requests.items, 0..) |r, i| {
            try p.rt.tick(1);
            if ((r.kind == null) != (kind == null)) continue;
            if (kind) |k| if (!try string.eql(p.rt, r.kind.?, k)) continue;
            if (try string.eql(p.rt, r.spec, spec)) return @intCast(i);
        }
        try p.program.requests.append(p.arena, .{ .spec = spec, .kind = kind });
        return @intCast(p.program.requests.items.len - 1);
    }

    fn attributes(p: *Parser) Error!?*String {
        try p.expect(.lbrace);
        var kind: ?*String = null;
        var seen: std.ArrayList(*String) = .empty;
        while (p.tok.t != .rbrace) {
            if (p.tok.t != .name and p.tok.t != .string) return p.unexpected();
            const at = p.tok.start;
            const key = try p.rt.internString(p.tok.str.?);
            for (seen.items) |x| {
                try p.rt.tick(1);
                if (x == key) return p.fail(at, "Import attributes has a duplicate key '{f}'", .{p.rt.fmtStr(key)});
            }
            try seen.append(p.arena, key);
            try p.advance();
            try p.expect(.colon);
            if (p.tok.t != .string) return p.unexpected();
            if ((try key.view(p.rt)).eqlAscii("type")) kind = p.tok.str.? else p.program.unknown_attribute = true;
            try p.advance();
            if (p.tok.t != .rbrace) try p.expect(.comma);
        }
        try p.advance();
        return kind;
    }

    fn fromClause(p: *Parser) Error!u32 {
        try p.expectKw(.from);
        if (p.tok.t != .string) return p.unexpected();
        const spec = p.tok.str.?;
        try p.advance();
        return p.request(spec);
    }

    /// An identifier name or a well-formed string.
    fn moduleExportName(p: *Parser) Error!Token {
        const t = p.tok;
        switch (t.t) {
            .name => {},
            .string => {
                const v = try t.str.?.view(p.rt);
                var i: usize = 0;
                while (i < v.len()) {
                    const c = v.codePoint(i);
                    if (c.cp >= 0xd800 and c.cp < 0xe000) return p.fail(t.start, "Invalid module export name: contains unpaired surrogate character", .{});
                    i += c.len;
                }
            },
            else => return p.unexpected(),
        }
        try p.advance();
        var out = t;
        out.str = try p.rt.internString(t.str.?);
        return out;
    }

    fn moduleItem(p: *Parser) Error!*Node {
        if (p.isKw(.import)) {
            const n = try p.peek();
            if (n.t != .lparen and n.t != .dot) return p.importDecl();
        }
        if (p.isKw(.@"export")) return p.exportDecl();
        return p.statement(.list);
    }

    fn importDecl(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        if (p.tok.t == .string) {
            const spec = p.tok.str.?;
            try p.advance();
            _ = try p.request(spec);
            try p.semicolon();
            return p.node(pos, .empty);
        }
        var list: std.ArrayList(ast.ImportEntry) = .empty;
        const Local = struct { name: *String, pos: u32 };
        var locals: std.ArrayList(Local) = .empty;
        var more = true;
        if (p.tok.t == .name) {
            const id = try p.bindingIdent();
            try list.append(p.arena, .{ .request = 0, .name = p.rt.atom(.default), .local = id.data.ident });
            try locals.append(p.arena, .{ .name = id.data.ident, .pos = id.pos });
            more = try p.eat(.comma);
        }
        if (more) {
            if (try p.eat(.star)) {
                if (!p.isKw(.as)) return p.unexpected();
                try p.advance();
                const id = try p.bindingIdent();
                try list.append(p.arena, .{ .request = 0, .name = null, .local = id.data.ident });
                try locals.append(p.arena, .{ .name = id.data.ident, .pos = id.pos });
            } else {
                try p.expect(.lbrace);
                while (p.tok.t != .rbrace) {
                    const t = try p.moduleExportName();
                    var local = t;
                    if (p.isKw(.as)) {
                        try p.advance();
                        const id = try p.bindingIdent();
                        local = .{ .t = .name, .str = id.data.ident, .start = id.pos };
                    } else {
                        if (t.t != .name) return p.unexpected();
                        try p.checkReserved(t);
                    }
                    try list.append(p.arena, .{ .request = 0, .name = t.str, .local = local.str.? });
                    try locals.append(p.arena, .{ .name = local.str.?, .pos = local.start });
                    if (p.tok.t != .rbrace) try p.expect(.comma);
                }
                try p.advance();
            }
        }
        const r = try p.fromClause();
        for (locals.items) |l| {
            try p.checkBindingName(l.name, l.pos, .import);
            try p.declare(l.name, .import, l.pos);
        }
        for (list.items) |*e| {
            e.request = r;
            try p.program.imports.append(p.arena, e.*);
        }
        try p.semicolon();
        return p.node(pos, .empty);
    }

    fn addExport(p: *Parser, e: ast.ExportEntry) Error!void {
        if (e.name) |n| for (p.program.exports.items) |x| if (x.name == n)
            return p.fail(e.pos, "Duplicate export of '{f}'", .{p.rt.fmtStr(n)});
        try p.rt.tick(p.program.exports.items.len / 64);
        try p.program.exports.append(p.arena, e);
    }

    fn exportNames(p: *Parser, n: *Node) Error!void {
        switch (n.data) {
            .ident => |name| try p.addExport(.{ .name = name, .local = name, .pos = n.pos }),
            .array_pattern => |els| for (els) |e| if (e) |x| try p.exportNames(x),
            .object_pattern => |o| {
                for (o.props) |x| try p.exportNames(x.value);
                if (o.rest) |r| try p.exportNames(r);
            },
            .default => |d| try p.exportNames(d.target),
            .rest => |r| try p.exportNames(r),
            else => {},
        }
    }

    fn exportDecl(p: *Parser) Error!*Node {
        const pos = p.tok.start;
        try p.advance();
        if (try p.eat(.star)) {
            var name: ?*String = null;
            if (p.isKw(.as)) {
                try p.advance();
                name = (try p.moduleExportName()).str;
            }
            const r = try p.fromClause();
            try p.addExport(.{ .name = name, .request = r, .pos = pos });
            try p.semicolon();
            return p.node(pos, .empty);
        }
        if (p.tok.t == .lbrace) {
            try p.advance();
            const Item = struct { local: Token, name: Token };
            var list: std.ArrayList(Item) = .empty;
            while (p.tok.t != .rbrace) {
                const l = try p.moduleExportName();
                var n = l;
                if (p.isKw(.as)) {
                    try p.advance();
                    n = try p.moduleExportName();
                }
                try list.append(p.arena, .{ .local = l, .name = n });
                if (p.tok.t != .rbrace) try p.expect(.comma);
            }
            try p.advance();
            if (p.isKw(.from)) {
                const r = try p.fromClause();
                for (list.items) |i| try p.addExport(.{ .name = i.name.str, .request = r, .import_name = i.local.str, .pos = i.name.start });
            } else for (list.items) |i| {
                if (i.local.t != .name) return p.unexpectedTok(i.local);
                try p.checkReserved(i.local);
                try p.ref(i.local.str.?, i.local.start);
                try p.addExport(.{ .name = i.name.str, .local = i.local.str, .pos = i.local.start });
            }
            try p.semicolon();
            return p.node(pos, .empty);
        }
        if (p.isKw(.default)) {
            try p.advance();
            const at = p.tok.start;
            const default_name = p.rt.atom(.@"*default*");
            const nk = if (p.isKw(.async)) try p.peek() else Token{};
            const is_async = nk.t == .name and nk.kw == .function and !nk.nl_before and !nk.escaped;
            if (p.isKw(.function) or is_async) {
                if (is_async) try p.advance();
                try p.advance();
                const f = try p.newFunction(at);
                f.kind = .{ .is_async = is_async, .generator = try p.eat(.star) };
                var name = default_name;
                if (p.tok.t == .name) name = (try p.bindingIdent()).data.ident;
                try p.addExport(.{ .name = p.rt.atom(.default), .local = name, .pos = at });
                const n = try p.functionDeclRest(f, name, at, at);
                if (name == default_name) f.name = p.rt.atom(.default);
                return n;
            }
            if (p.isKw(.class)) {
                const n = try p.peek();
                if (n.t == .name and n.kw != .extends) {
                    const c = try p.class(true, true);
                    try p.addExport(.{ .name = p.rt.atom(.default), .local = c.name.?, .pos = at });
                    return p.node(at, .{ .class_decl = c });
                }
                const c = try p.class(false, false);
                try p.declareDefault(at);
                return p.node(at, .{ .export_default = try p.node(at, .{ .class = c }) });
            }
            const e = try p.assignExpr(false, null);
            try p.semicolon();
            try p.declareDefault(at);
            return p.node(at, .{ .export_default = e });
        }
        const n = try p.statement(.list);
        switch (n.data) {
            .var_decl => |d| for (d.decls) |x| try p.exportNames(x.target),
            .function_decl => |d| try p.addExport(.{ .name = d.func.name, .local = d.func.name, .pos = pos }),
            .class_decl => |c| try p.addExport(.{ .name = c.name, .local = c.name, .pos = pos }),
            else => return p.fail(pos, "Unexpected token 'export'", .{}),
        }
        return n;
    }

    fn declareDefault(p: *Parser, pos: u32) Error!void {
        const name = p.rt.atom(.@"*default*");
        try p.declare(name, .let, pos);
        try p.addExport(.{ .name = p.rt.atom(.default), .local = name, .pos = pos });
        try p.ref(name, pos);
    }

    fn checkExports(p: *Parser) Error!void {
        for (p.program.exports.items) |e| {
            const l = e.local orelse continue;
            if (!p.scope.vars.contains(l))
                return p.fail(e.pos, "Export '{f}' is not defined in module", .{p.rt.fmtStr(l)});
        }
    }
};
