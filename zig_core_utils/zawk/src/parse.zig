//! Reads awk programs into trees.

const std = @import("std");
const core = @import("core");

/// A variable: a parameter of the function it stands in, or global.
pub const Var = struct { local: bool, i: u32 };

pub const Builtin = enum {
    length,
    substr,
    index,
    split,
    sub,
    gsub,
    gensub,
    match,
    sprintf,
    sin,
    cos,
    atan2,
    exp,
    log,
    sqrt,
    int,
    rand,
    srand,
    tolower,
    toupper,
    system,
    close,
    fflush,
    strftime,
    mktime,
    systime,
    @"and",
    @"or",
    xor,
    lshift,
    rshift,
    compl,
    strtonum,
    asort,
    asorti,
    patsplit,
    typeof,
    isarray,
};

pub const Expr = union(enum) {
    num: f64,
    str: []const u8,
    /// Matches $0 as a value; in the places that take a pattern it is that.
    regex: []const u8,
    /// Scalar, or a whole array where one is meant.
    name: Var,
    field: *Expr,
    elem: struct { array: Var, sub: []const *Expr },
    assign: struct { op: u8, to: *Expr, value: *Expr },
    cond: struct { test_: *Expr, yes: *Expr, no: *Expr },
    both: [2]*Expr,
    either: [2]*Expr,
    not: *Expr,
    neg: *Expr,
    plus: *Expr,
    math: struct { op: u8, a: *Expr, b: *Expr },
    compare: struct { op: Tag, a: *Expr, b: *Expr },
    match: struct { not: bool, text: *Expr, re: *Expr },
    in: struct { sub: []const *Expr, array: Var },
    concat: [2]*Expr,
    step: struct { before: bool, by: f64, of: *Expr },
    call: struct { func: u32, args: []const *Expr },
    builtin: struct { id: Builtin, args: []const *Expr },
    getline: struct { from: enum { input, file, command }, source: ?*Expr, to: ?*Expr },
    group: *Expr,
    /// "(a, b)" before it is known what for.
    list: []const *Expr,
};

pub const Redirect = enum { none, file, append, pipe };

pub const Stmt = union(enum) {
    expr: *Expr,
    print: struct { args: []const *Expr, to: Redirect, target: ?*Expr, format: bool, line: u32 },
    block: []const Stmt,
    if_: struct { test_: *Expr, yes: *const Stmt, no: ?*const Stmt },
    while_: struct { test_: *Expr, body: *const Stmt },
    do: struct { test_: *Expr, body: *const Stmt },
    for_: struct { init: ?*const Stmt, test_: ?*Expr, step: ?*const Stmt, body: *const Stmt },
    for_in: struct { key: *Expr, array: Var, body: *const Stmt },
    switch_: struct { value: *Expr, cases: []const Case },
    delete: struct { array: Var, sub: ?[]const *Expr },
    break_,
    continue_,
    next,
    nextfile,
    exit: ?*Expr,
    return_: ?*Expr,
};

pub const Case = struct {
    /// Null for "default".
    value: ?*Expr,
    body: []const Stmt,
};

pub const Rule = struct {
    pattern: ?*Expr = null,
    end: ?*Expr = null,
    /// Null prints the record.
    body: ?[]const Stmt,
    active: bool = false,
};

pub const Function = struct {
    name: []const u8,
    params: u32 = 0,
    body: ?[]const Stmt = null,
    /// Which parameters are arrays.
    arrays: []bool = &.{},
    line: u32,
};

pub const Program = struct {
    begin: std.ArrayListUnmanaged([]const Stmt) = .empty,
    end: std.ArrayListUnmanaged([]const Stmt) = .empty,
    beginfile: std.ArrayListUnmanaged([]const Stmt) = .empty,
    endfile: std.ArrayListUnmanaged([]const Stmt) = .empty,
    rules: std.ArrayListUnmanaged(Rule) = .empty,
    functions: std.ArrayListUnmanaged(Function) = .empty,
    globals: std.ArrayListUnmanaged(Global) = .empty,
    names: std.StringHashMapUnmanaged(u32) = .empty,

    pub const Global = struct { name: []const u8, array: bool = false };

    pub fn global(p: *Program, name: []const u8) u32 {
        const e = p.names.getOrPut(core.arena, name) catch core.oom();
        if (!e.found_existing) {
            e.key_ptr.* = core.dupe(name);
            e.value_ptr.* = @intCast(p.globals.items.len);
            p.globals.append(core.arena, .{ .name = e.key_ptr.* }) catch core.oom();
        }
        return e.value_ptr.*;
    }
};

pub const Tag = enum {
    end,
    newline,
    number,
    string,
    regex,
    name,
    funcname,
    builtin,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    semicolon,
    comma,
    plus,
    minus,
    star,
    slash,
    percent,
    caret,
    not,
    gt,
    lt,
    pipe,
    question,
    colon,
    tilde,
    not_tilde,
    dollar,
    assign,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
    mod_assign,
    pow_assign,
    eq,
    ne,
    le,
    ge,
    and_,
    or_,
    incr,
    decr,
    append,
    kw_begin,
    kw_end,
    kw_beginfile,
    kw_endfile,
    kw_function,
    kw_if,
    kw_else,
    kw_while,
    kw_do,
    kw_for,
    kw_break,
    kw_continue,
    kw_next,
    kw_nextfile,
    kw_exit,
    kw_return,
    kw_delete,
    kw_in,
    kw_getline,
    kw_print,
    kw_printf,
    kw_switch,
    kw_case,
    kw_default,
};

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "BEGIN", .kw_begin },   .{ "END", .kw_end },       .{ "BEGINFILE", .kw_beginfile }, .{ "ENDFILE", .kw_endfile }, .{ "function", .kw_function },
    .{ "func", .kw_function }, .{ "if", .kw_if },         .{ "else", .kw_else },           .{ "while", .kw_while },     .{ "do", .kw_do },
    .{ "for", .kw_for },       .{ "break", .kw_break },   .{ "continue", .kw_continue },   .{ "next", .kw_next },       .{ "nextfile", .kw_nextfile },
    .{ "exit", .kw_exit },     .{ "return", .kw_return }, .{ "delete", .kw_delete },       .{ "in", .kw_in },           .{ "getline", .kw_getline },
    .{ "print", .kw_print },   .{ "printf", .kw_printf }, .{ "switch", .kw_switch },       .{ "case", .kw_case },       .{ "default", .kw_default },
});

/// Take the escapes out of a string. Unknown ones lose their backslash.
pub fn unescape(s: []const u8) []const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            b.append(core.arena, s[i]) catch core.oom();
            i += 1;
            continue;
        }
        const c = s[i + 1];
        i += 2;
        const x: u8 = switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'a' => 7,
            'b' => 8,
            'f' => 12,
            'v' => 11,
            '\n' => continue,
            '0'...'7' => oct: {
                var v: u32 = c - '0';
                var n: usize = 1;
                while (n < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                    v = v * 8 + (s[i] - '0');
                    i += 1;
                }
                break :oct @truncate(v);
            },
            'x' => hex: {
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 2 and i < s.len and std.ascii.isHex(s[i])) : (n += 1) {
                    v = v * 16 + (std.fmt.charToDigit(s[i], 16) catch unreachable);
                    i += 1;
                }
                break :hex if (n == 0) 'x' else @truncate(v);
            },
            '"', '\\', '/' => c,
            else => other: {
                // Kept with its backslash when it could matter to a pattern.
                if (!std.ascii.isAlphanumeric(c)) b.append(core.arena, '\\') catch core.oom();
                break :other c;
            },
        };
        b.append(core.arena, x) catch core.oom();
    }
    return b.items;
}

const Token = struct { tag: Tag, text: []const u8 = "", n: f64 = 0, line: u32 = 1, spaced: bool = false };

/// How deep expressions and statements may nest, so that a program cannot exhaust
/// the stack while it is read.
const max_depth = 2000;

pub const Parser = struct {
    src: []const u8,
    /// Name for messages: "cmd. line" or a file.
    where: []const u8,
    i: usize = 0,
    line: u32 = 1,
    tok: Token = .{ .tag = .newline },
    prog: *Program,
    /// Called with each pattern; does not return if it is wrong.
    check: *const fn ([]const u8) void,
    params: std.ArrayListUnmanaged([]const u8) = .empty,
    func: ?u32 = null,
    /// ">" is a redirection here, and "in" belongs to a for.
    no_gt: bool = false,
    no_in: bool = false,
    depth: u32 = 0,
    loops: u32 = 0,
    switches: u32 = 0,
    /// Where names were passed to functions, for finding out which are arrays.
    passed: std.ArrayListUnmanaged(Passed) = .empty,
    /// The rule being read when it is one without records.
    special_rule: ?[]const u8 = null,

    const Passed = struct { v: Var, in: ?u32, callee: u32, arg: u32 };

    pub fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) noreturn {
        core.die(1, "{s}:{d}: " ++ fmt, .{ p.where, p.tok.line } ++ args);
    }

    fn syntax(p: *Parser) noreturn {
        const t = p.tok;
        const what: []const u8 = switch (t.tag) {
            .end => "unexpected end of program",
            .newline => "unexpected newline or end of string",
            else => t.text,
        };
        if (t.tag == .end or t.tag == .newline) p.fail("syntax error: {s}", .{what});
        p.fail("syntax error at or near {s}", .{what});
    }

    fn make(p: *Parser, e: Expr) *Expr {
        _ = p;
        const r = core.arena.create(Expr) catch core.oom();
        r.* = e;
        return r;
    }

    fn keep(p: *Parser, s: Stmt) *const Stmt {
        _ = p;
        const r = core.arena.create(Stmt) catch core.oom();
        r.* = s;
        return r;
    }

    // ── Tokens ──────────────────────────────────────────────────────────────

    fn next(p: *Parser) void {
        p.tok = p.scan();
    }

    fn scan(p: *Parser) Token {
        const s = p.src;
        var spaced = false;
        while (p.i < s.len) {
            const c = s[p.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                p.i += 1;
            } else if (c == '\\' and p.i + 1 < s.len and s[p.i + 1] == '\n') {
                p.i += 2;
                p.line += 1;
            } else if (c == '\\' and p.i + 2 < s.len and s[p.i + 1] == '\r' and s[p.i + 2] == '\n') {
                p.i += 3;
                p.line += 1;
            } else if (c == '#') {
                while (p.i < s.len and s[p.i] != '\n') p.i += 1;
            } else break;
            spaced = true;
        }
        const begin = p.i;
        var t: Token = .{ .tag = .end, .line = p.line, .spaced = spaced };
        if (p.i >= s.len) return t;
        const c = s[p.i];
        if (c == '\n') {
            p.i += 1;
            p.line += 1;
            t.tag = .newline;
            return t;
        }
        if (std.ascii.isDigit(c) or (c == '.' and p.i + 1 < s.len and std.ascii.isDigit(s[p.i + 1]))) {
            if (c == '0' and p.i + 2 < s.len and (s[p.i + 1] | 0x20) == 'x' and std.ascii.isHex(s[p.i + 2])) {
                p.i += 2;
                while (p.i < s.len and std.ascii.isHex(s[p.i])) : (p.i += 1) t.n = t.n * 16 + @as(f64, @floatFromInt(std.fmt.charToDigit(s[p.i], 16) catch unreachable));
            } else {
                while (p.i < s.len and std.ascii.isDigit(s[p.i])) p.i += 1;
                if (p.i < s.len and s[p.i] == '.') p.i += 1;
                while (p.i < s.len and std.ascii.isDigit(s[p.i])) p.i += 1;
                if (p.i < s.len and s[p.i] | 0x20 == 'e') {
                    var k = p.i + 1;
                    if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
                    if (k < s.len and std.ascii.isDigit(s[k])) {
                        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
                        p.i = k;
                    }
                }
                const d = s[begin..p.i];
                t.n = std.fmt.parseFloat(f64, d) catch 0;
                // As in C, a leading zero means octal.
                if (d.len > 1 and d[0] == '0' and std.mem.indexOfNone(u8, d, "01234567") == null) {
                    t.n = 0;
                    for (d) |x| t.n = t.n * 8 + @as(f64, @floatFromInt(x - '0'));
                }
            }
            t.tag = .number;
            t.text = s[begin..p.i];
            return t;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (p.i < s.len and (std.ascii.isAlphanumeric(s[p.i]) or s[p.i] == '_')) p.i += 1;
            t.text = s[begin..p.i];
            if (keywords.get(t.text)) |k| {
                t.tag = k;
            } else if (std.meta.stringToEnum(Builtin, t.text) != null) {
                t.tag = .builtin;
            } else t.tag = if (p.i < s.len and s[p.i] == '(') .funcname else .name;
            return t;
        }
        if (c == '"') {
            p.i += 1;
            while (true) {
                if (p.i >= s.len or s[p.i] == '\n') {
                    p.tok = t;
                    p.fail("unterminated string", .{});
                }
                if (s[p.i] == '"') break;
                if (s[p.i] == '\\' and p.i + 1 < s.len) {
                    if (s[p.i + 1] == '\n') p.line += 1;
                    p.i += 1;
                }
                p.i += 1;
            }
            t.tag = .string;
            t.text = s[begin + 1 .. p.i];
            p.i += 1;
            return t;
        }
        const three = [_]struct { []const u8, Tag }{ .{ "**=", .pow_assign }, .{ "**", .caret }, .{ "+=", .add_assign }, .{ "-=", .sub_assign }, .{ "*=", .mul_assign }, .{ "/=", .div_assign }, .{ "%=", .mod_assign }, .{ "^=", .pow_assign }, .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "&&", .and_ }, .{ "||", .or_ }, .{ "++", .incr }, .{ "--", .decr }, .{ ">>", .append }, .{ "!~", .not_tilde }, .{ "{", .lbrace }, .{ "}", .rbrace }, .{ "(", .lparen }, .{ ")", .rparen }, .{ "[", .lbracket }, .{ "]", .rbracket }, .{ ";", .semicolon }, .{ ",", .comma }, .{ "+", .plus }, .{ "-", .minus }, .{ "*", .star }, .{ "/", .slash }, .{ "%", .percent }, .{ "^", .caret }, .{ "!", .not }, .{ ">", .gt }, .{ "<", .lt }, .{ "|", .pipe }, .{ "?", .question }, .{ ":", .colon }, .{ "~", .tilde }, .{ "$", .dollar }, .{ "=", .assign } };
        for (three) |x| if (std.mem.startsWith(u8, s[p.i..], x[0])) {
            p.i += x[0].len;
            t.tag = x[1];
            t.text = x[0];
            return t;
        };
        p.tok = t;
        p.fail("syntax error at or near {s}", .{s[p.i..][0..1]});
    }

    /// The slash just read begins a pattern: read the rest of it.
    fn pattern(p: *Parser) *Expr {
        const s = p.src;
        const begin = p.i - (p.tok.text.len - 1);
        p.i = begin;
        var bracket = false;
        while (true) : (p.i += 1) {
            if (p.i >= s.len or s[p.i] == '\n') p.fail("unterminated regexp", .{});
            if (s[p.i] == '\\') {
                p.i += 1;
                if (p.i >= s.len) p.fail("unterminated regexp", .{});
            } else if (bracket) {
                if (s[p.i] == ']') bracket = false;
            } else if (s[p.i] == '[') {
                bracket = true;
                // "]" first, or after "^", is one of the characters.
                if (p.i + 1 < s.len and s[p.i + 1] == '^') p.i += 1;
                if (p.i + 1 < s.len and s[p.i + 1] == ']') p.i += 1;
            } else if (s[p.i] == '/') break;
        }
        p.check(s[begin..p.i]);
        const r = p.make(.{ .regex = s[begin..p.i] });
        p.i += 1;
        p.next();
        return r;
    }

    fn is(p: *Parser, t: Tag) bool {
        return p.tok.tag == t;
    }
    fn take(p: *Parser, t: Tag) bool {
        if (p.tok.tag != t) return false;
        p.next();
        return true;
    }
    fn need(p: *Parser, t: Tag) void {
        if (!p.take(t)) p.syntax();
    }
    fn skipLines(p: *Parser) void {
        while (p.is(.newline)) p.next();
    }
    fn skipEnds(p: *Parser) void {
        while (p.is(.newline) or p.is(.semicolon)) p.next();
    }

    // ── Program ─────────────────────────────────────────────────────────────

    pub fn program(p: *Parser) void {
        p.next();
        while (true) {
            p.skipEnds();
            switch (p.tok.tag) {
                .end => return,
                .kw_begin => p.special(&p.prog.begin),
                .kw_end => p.special(&p.prog.end),
                .kw_beginfile => p.special(&p.prog.beginfile),
                .kw_endfile => p.special(&p.prog.endfile),
                .kw_function => p.function(),
                .lbrace => p.prog.rules.append(core.arena, .{ .body = p.braces() }) catch core.oom(),
                else => {
                    var r: Rule = .{ .body = null, .pattern = p.expression() };
                    if (p.take(.comma)) {
                        p.skipLines();
                        r.end = p.expression();
                    }
                    if (p.is(.lbrace)) r.body = p.braces() else if (!p.is(.newline) and !p.is(.semicolon) and !p.is(.end)) p.syntax();
                    p.prog.rules.append(core.arena, r) catch core.oom();
                },
            }
        }
    }

    fn special(p: *Parser, list: *std.ArrayListUnmanaged([]const Stmt)) void {
        const name = p.tok.text;
        p.next();
        if (!p.is(.lbrace)) p.syntax();
        p.special_rule = name;
        defer p.special_rule = null;
        list.append(core.arena, p.braces()) catch core.oom();
    }

    fn functionIndex(p: *Parser, name: []const u8) u32 {
        for (p.prog.functions.items, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        p.prog.functions.append(core.arena, .{ .name = name, .line = p.tok.line }) catch core.oom();
        return @intCast(p.prog.functions.items.len - 1);
    }

    fn function(p: *Parser) void {
        p.next();
        if (!p.is(.name) and !p.is(.funcname)) p.syntax();
        const i = p.functionIndex(p.tok.text);
        if (p.prog.functions.items[i].body != null) p.fail("function name `{s}' previously defined", .{p.tok.text});
        p.next();
        p.need(.lparen);
        p.params.clearRetainingCapacity();
        while (!p.is(.rparen)) {
            if (!p.is(.name)) p.syntax();
            for (p.params.items) |x| if (std.mem.eql(u8, x, p.tok.text)) p.fail("duplicate parameter `{s}'", .{x});
            p.params.append(core.arena, p.tok.text) catch core.oom();
            p.next();
            p.skipLines();
            if (!p.take(.comma)) break;
            p.skipLines();
        }
        p.need(.rparen);
        p.skipLines();
        const arrays = core.alloc(bool, p.params.items.len);
        @memset(arrays, false);
        p.prog.functions.items[i].arrays = arrays;
        p.prog.functions.items[i].params = @intCast(p.params.items.len);
        p.func = i;
        const body = p.braces();
        p.prog.functions.items[i].body = body;
        p.func = null;
        p.params.clearRetainingCapacity();
    }

    fn variable(p: *Parser, name: []const u8) Var {
        for (p.params.items, 0..) |x, i| if (std.mem.eql(u8, x, name)) return .{ .local = true, .i = @intCast(i) };
        return .{ .local = false, .i = p.prog.global(name) };
    }

    fn markArray(p: *Parser, v: Var, func: ?u32) bool {
        const flag = if (v.local) &p.prog.functions.items[func.?].arrays[v.i] else &p.prog.globals.items[v.i].array;
        const was = flag.*;
        flag.* = true;
        return !was;
    }

    fn arrayName(p: *Parser) Var {
        if (!p.is(.name)) p.syntax();
        const v = p.variable(p.tok.text);
        _ = p.markArray(v, p.func);
        p.next();
        return v;
    }

    /// Settle which names are arrays: one passed to an array parameter is one, and so
    /// is a parameter that is given one.
    pub fn resolve(p: *Parser) void {
        for (p.prog.functions.items) |f| if (f.body == null) {
            p.tok.line = f.line;
            core.die(2, "{s}:{d}: fatal: function `{s}' not defined", .{ p.where, f.line, f.name });
        };
        var again = true;
        while (again) {
            again = false;
            for (p.passed.items) |x| {
                const f = p.prog.functions.items[x.callee];
                if (x.arg >= f.params) continue;
                const outer = if (x.v.local) p.prog.functions.items[x.in.?].arrays[x.v.i] else p.prog.globals.items[x.v.i].array;
                if (f.arrays[x.arg] and !outer and p.markArray(x.v, x.in)) again = true;
                if (outer and !f.arrays[x.arg]) {
                    f.arrays[x.arg] = true;
                    again = true;
                }
            }
        }
    }

    // ── Statements ──────────────────────────────────────────────────────────

    fn deeper(p: *Parser) void {
        p.depth += 1;
        if (p.depth > max_depth) p.fail("the program is nested too deeply", .{});
    }

    fn braces(p: *Parser) []const Stmt {
        p.deeper();
        defer p.depth -= 1;
        p.need(.lbrace);
        var list: std.ArrayListUnmanaged(Stmt) = .empty;
        while (true) {
            p.skipEnds();
            if (p.is(.rbrace)) break;
            if (p.is(.end)) p.syntax();
            list.append(core.arena, p.statement()) catch core.oom();
        }
        p.next();
        return list.items;
    }

    /// What ends a simple statement: a newline, a semicolon, or "}" ahead.
    fn terminator(p: *Parser) void {
        switch (p.tok.tag) {
            .newline, .semicolon => p.next(),
            .rbrace, .end => {},
            else => p.syntax(),
        }
    }

    fn branch(p: *Parser) *const Stmt {
        p.skipLines();
        if (p.take(.semicolon)) return p.keep(.{ .block = &.{} });
        return p.keep(p.statement());
    }

    fn condition(p: *Parser) *Expr {
        p.need(.lparen);
        const e = p.plain();
        p.need(.rparen);
        return e;
    }

    /// An expression in which ">" and "in" have their usual meaning.
    fn plain(p: *Parser) *Expr {
        const gt = p.no_gt;
        const in = p.no_in;
        p.no_gt = false;
        p.no_in = false;
        defer {
            p.no_gt = gt;
            p.no_in = in;
        }
        return p.expression();
    }

    fn statement(p: *Parser) Stmt {
        p.deeper();
        defer p.depth -= 1;
        switch (p.tok.tag) {
            .lbrace => return .{ .block = p.braces() },
            .kw_if => {
                p.next();
                const c = p.condition();
                const yes = p.branch();
                // An "else" may stand after newlines and one semicolon.
                const save = .{ p.i, p.line, p.tok };
                p.skipEnds();
                if (p.take(.kw_else)) return .{ .if_ = .{ .test_ = c, .yes = yes, .no = p.branch() } };
                p.i, p.line, p.tok = save;
                return .{ .if_ = .{ .test_ = c, .yes = yes, .no = null } };
            },
            .kw_while => {
                p.next();
                const c = p.condition();
                p.loops += 1;
                defer p.loops -= 1;
                return .{ .while_ = .{ .test_ = c, .body = p.branch() } };
            },
            .kw_do => {
                p.next();
                p.loops += 1;
                const b = p.branch();
                p.loops -= 1;
                p.skipEnds();
                p.need(.kw_while);
                const c = p.condition();
                p.terminator();
                return .{ .do = .{ .test_ = c, .body = b } };
            },
            .kw_for => return p.forLoop(),
            .kw_switch => return p.switchCase(),
            .semicolon => {
                p.next();
                return .{ .block = &.{} };
            },
            else => {
                const s = p.simple();
                p.terminator();
                return s;
            },
        }
    }

    fn forLoop(p: *Parser) Stmt {
        p.next();
        p.need(.lparen);
        var init: ?*const Stmt = null;
        if (!p.is(.semicolon)) {
            // "for (k in a)" and "for (k in a; ...)" begin the same.
            if (p.is(.name)) {
                const save = .{ p.i, p.line, p.tok };
                const name = p.tok.text;
                p.next();
                if (p.take(.kw_in) and p.is(.name)) {
                    const array = p.tok.text;
                    p.next();
                    if (p.take(.rparen)) {
                        const key = p.make(.{ .name = p.variable(name) });
                        const a = p.variable(array);
                        _ = p.markArray(a, p.func);
                        p.loops += 1;
                        defer p.loops -= 1;
                        return .{ .for_in = .{ .key = key, .array = a, .body = p.branch() } };
                    }
                }
                p.i, p.line, p.tok = save;
            }
            init = p.keep(p.simple());
        }
        p.need(.semicolon);
        p.skipLines();
        const c = if (p.is(.semicolon)) null else p.expression();
        p.need(.semicolon);
        p.skipLines();
        const step = if (p.is(.rparen)) null else p.keep(p.simple());
        p.need(.rparen);
        p.loops += 1;
        defer p.loops -= 1;
        return .{ .for_ = .{ .init = init, .test_ = c, .step = step, .body = p.branch() } };
    }

    fn switchCase(p: *Parser) Stmt {
        p.next();
        const v = p.condition();
        p.skipLines();
        p.need(.lbrace);
        p.switches += 1;
        defer p.switches -= 1;
        var cases: std.ArrayListUnmanaged(Case) = .empty;
        p.skipEnds();
        while (!p.is(.rbrace)) {
            var value: ?*Expr = null;
            if (p.take(.kw_case)) {
                value = switch (p.tok.tag) {
                    .slash, .div_assign => p.pattern(),
                    .minus, .plus, .number, .string => p.unary(),
                    else => p.syntax(),
                };
            } else p.need(.kw_default);
            p.need(.colon);
            var list: std.ArrayListUnmanaged(Stmt) = .empty;
            while (true) {
                p.skipEnds();
                if (p.is(.kw_case) or p.is(.kw_default) or p.is(.rbrace)) break;
                list.append(core.arena, p.statement()) catch core.oom();
            }
            cases.append(core.arena, .{ .value = value, .body = list.items }) catch core.oom();
        }
        p.next();
        return .{ .switch_ = .{ .value = v, .cases = cases.items } };
    }

    fn atEnd(p: *Parser) bool {
        return switch (p.tok.tag) {
            .newline, .semicolon, .rbrace, .end => true,
            else => false,
        };
    }

    fn simple(p: *Parser) Stmt {
        switch (p.tok.tag) {
            .kw_print, .kw_printf => return p.print(),
            .kw_break => {
                if (p.loops == 0 and p.switches == 0) p.fail("`break' is not allowed outside a loop or switch", .{});
                p.next();
                return .break_;
            },
            .kw_continue => {
                if (p.loops == 0) p.fail("`continue' is not allowed outside a loop", .{});
                p.next();
                return .continue_;
            },
            .kw_next => {
                p.recordsOnly();
                p.next();
                return .next;
            },
            .kw_nextfile => {
                p.recordsOnly();
                p.next();
                return .nextfile;
            },
            .kw_exit => {
                p.next();
                return .{ .exit = if (p.atEnd()) null else p.expression() };
            },
            .kw_return => {
                if (p.func == null) p.fail("`return' used outside function context", .{});
                p.next();
                return .{ .return_ = if (p.atEnd()) null else p.expression() };
            },
            .kw_delete => {
                p.next();
                const paren = p.take(.lparen);
                const a = p.arrayName();
                var sub: ?[]const *Expr = null;
                if (p.take(.lbracket)) {
                    sub = p.exprs(.rbracket);
                    p.need(.rbracket);
                }
                if (paren) p.need(.rparen);
                return .{ .delete = .{ .array = a, .sub = sub } };
            },
            else => return .{ .expr = p.expression() },
        }
    }

    fn recordsOnly(p: *Parser) void {
        const r = p.special_rule orelse return;
        if (p.is(.kw_nextfile) and std.mem.eql(u8, r, "BEGINFILE")) return;
        p.fail("`{s}' used in {s} action", .{ p.tok.text, r });
    }

    fn print(p: *Parser) Stmt {
        const format = p.is(.kw_printf);
        const line = p.tok.line;
        p.next();
        p.no_gt = true;
        defer p.no_gt = false;
        var args: []const *Expr = &.{};
        const none = p.atEnd() or p.is(.gt) or p.is(.append) or p.is(.pipe);
        if (!none) {
            args = p.exprs(.end);
            if (args.len == 1 and args[0].* == .list) args = args[0].list;
        }
        for (args) |a| if (a.* == .list) p.syntax();
        if (format and args.len == 0) p.fail("printf: no arguments", .{});
        const to: Redirect = switch (p.tok.tag) {
            .gt => .file,
            .append => .append,
            .pipe => .pipe,
            else => .none,
        };
        var target: ?*Expr = null;
        if (to != .none) {
            p.next();
            target = p.concatenation(true);
        }
        return .{ .print = .{ .args = args, .to = to, .target = target, .format = format, .line = line } };
    }

    /// Expressions with commas between them, up to but not including `end`.
    fn exprs(p: *Parser, end: Tag) []const *Expr {
        var l: std.ArrayListUnmanaged(*Expr) = .empty;
        const closed = end != .end;
        while (true) {
            l.append(core.arena, if (closed) p.plain() else p.expression()) catch core.oom();
            if (!p.take(.comma)) break;
            p.skipLines();
        }
        return l.items;
    }

    // ── Expressions, from the weakest operator to the strongest ─────────────

    fn lvalue(e: *Expr) bool {
        return switch (e.*) {
            .name, .field, .elem => true,
            else => false,
        };
    }

    pub fn expression(p: *Parser) *Expr {
        p.deeper();
        defer p.depth -= 1;
        const l = p.ternary();
        const op: u8 = switch (p.tok.tag) {
            .assign => '=',
            .add_assign => '+',
            .sub_assign => '-',
            .mul_assign => '*',
            .div_assign => '/',
            .mod_assign => '%',
            .pow_assign => '^',
            else => return l,
        };
        // "a && b = 1" assigns to b, as the left side can only be that.
        const spot = p.spotIn(l) orelse p.syntax();
        p.next();
        p.skipLines();
        spot.* = p.make(.{ .assign = .{ .op = op, .to = spot.*, .value = p.expression() } });
        return if (lvalue(l)) spot.* else l;
    }

    /// Where in `l` an assignment that follows it goes.
    fn spotIn(p: *Parser, l: *Expr) ?**Expr {
        if (lvalue(l)) {
            const r = core.arena.create(*Expr) catch core.oom();
            r.* = l;
            return r;
        }
        return switch (l.*) {
            .both, .either, .concat => |*x| p.inner(&x[1]),
            .not, .neg, .plus => |*x| p.inner(x),
            .compare => |*x| p.inner(&x.b),
            .match => |*x| p.inner(&x.re),
            .cond => |*x| p.inner(&x.no),
            .math => |*x| p.inner(&x.b),
            else => null,
        };
    }

    fn inner(p: *Parser, x: **Expr) ?**Expr {
        return if (lvalue(x.*)) x else p.spotIn(x.*);
    }

    fn ternary(p: *Parser) *Expr {
        const c = p.disjunction();
        if (!p.take(.question)) return c;
        p.skipLines();
        const yes = p.expression();
        p.skipLines();
        p.need(.colon);
        p.skipLines();
        return p.make(.{ .cond = .{ .test_ = c, .yes = yes, .no = p.expression() } });
    }

    fn disjunction(p: *Parser) *Expr {
        var l = p.conjunction();
        while (p.take(.or_)) {
            p.skipLines();
            l = p.make(.{ .either = .{ l, p.conjunction() } });
        }
        return l;
    }

    fn conjunction(p: *Parser) *Expr {
        var l = p.membership();
        while (p.take(.and_)) {
            p.skipLines();
            l = p.make(.{ .both = .{ l, p.membership() } });
        }
        return l;
    }

    fn membership(p: *Parser) *Expr {
        var l = p.matching();
        while (!p.no_in and p.take(.kw_in)) {
            const sub = if (l.* == .list) l.list else core.arena.dupe(*Expr, &.{l}) catch core.oom();
            l = p.make(.{ .in = .{ .sub = sub, .array = p.arrayName() } });
        }
        return l;
    }

    fn matching(p: *Parser) *Expr {
        var l = p.comparison();
        while (p.is(.tilde) or p.is(.not_tilde)) {
            const not = p.is(.not_tilde);
            p.next();
            l = p.make(.{ .match = .{ .not = not, .text = l, .re = p.comparison() } });
        }
        return l;
    }

    fn comparison(p: *Parser) *Expr {
        const l = p.concatenation(false);
        switch (p.tok.tag) {
            .gt => if (p.no_gt) return l,
            .lt, .le, .eq, .ne, .ge => {},
            else => return l,
        }
        const op = p.tok.tag;
        p.next();
        return p.make(.{ .compare = .{ .op = op, .a = l, .b = p.concatenation(false) } });
    }

    /// With `quiet`, "|" is left alone: it follows the target of a redirection.
    fn concatenation(p: *Parser, quiet: bool) *Expr {
        var l = p.additive();
        while (true) {
            switch (p.tok.tag) {
                .number, .string, .name, .funcname, .builtin, .dollar, .not, .minus, .plus, .lparen, .incr, .decr => {
                    l = p.make(.{ .concat = .{ l, p.additive() } });
                },
                .pipe => {
                    if (quiet) return l;
                    const save = .{ p.i, p.line, p.tok };
                    p.next();
                    if (!p.take(.kw_getline)) {
                        p.i, p.line, p.tok = save;
                        return l;
                    }
                    l = p.make(.{ .getline = .{ .from = .command, .source = l, .to = p.optionalLvalue() } });
                },
                else => return l,
            }
        }
    }

    fn optionalLvalue(p: *Parser) ?*Expr {
        return switch (p.tok.tag) {
            .name, .dollar => p.primary(),
            else => null,
        };
    }

    fn additive(p: *Parser) *Expr {
        var l = p.product();
        while (p.is(.plus) or p.is(.minus)) {
            const op: u8 = if (p.is(.plus)) '+' else '-';
            p.next();
            l = p.make(.{ .math = .{ .op = op, .a = l, .b = p.product() } });
        }
        return l;
    }

    fn product(p: *Parser) *Expr {
        var l = p.unary();
        while (true) {
            const op: u8 = switch (p.tok.tag) {
                .star => '*',
                .slash => '/',
                .percent => '%',
                else => return l,
            };
            p.next();
            l = p.make(.{ .math = .{ .op = op, .a = l, .b = p.unary() } });
        }
    }

    fn unary(p: *Parser) *Expr {
        p.deeper();
        defer p.depth -= 1;
        if (p.take(.not)) return p.make(.{ .not = p.unary() });
        if (p.take(.minus)) return p.make(.{ .neg = p.unary() });
        if (p.take(.plus)) return p.make(.{ .plus = p.unary() });
        return p.power();
    }

    fn power(p: *Parser) *Expr {
        const l = p.postfix();
        if (!p.take(.caret)) return l;
        // To the right first, and "2^-1" is allowed.
        return p.make(.{ .math = .{ .op = '^', .a = l, .b = if (p.is(.minus) or p.is(.plus) or p.is(.not)) p.unary() else p.power() } });
    }

    fn postfix(p: *Parser) *Expr {
        const e = p.primary();
        if (!lvalue(e)) return e;
        if (p.take(.incr)) return p.make(.{ .step = .{ .before = false, .by = 1, .of = e } });
        if (p.take(.decr)) return p.make(.{ .step = .{ .before = false, .by = -1, .of = e } });
        return e;
    }

    fn primary(p: *Parser) *Expr {
        p.deeper();
        defer p.depth -= 1;
        const t = p.tok;
        switch (t.tag) {
            .number => {
                p.next();
                return p.make(.{ .num = t.n });
            },
            .string => {
                p.next();
                return p.make(.{ .str = unescape(t.text) });
            },
            .slash, .div_assign => return p.pattern(),
            .dollar => {
                p.next();
                const e = if (p.is(.incr) or p.is(.decr)) p.primary() else if (p.take(.minus)) p.make(.{ .neg = p.primary() }) else p.primary();
                return p.make(.{ .field = e });
            },
            .incr, .decr => {
                p.next();
                const e = p.primary();
                if (!lvalue(e)) p.syntax();
                return p.make(.{ .step = .{ .before = true, .by = if (t.tag == .incr) 1 else -1, .of = e } });
            },
            .not, .minus, .plus => return p.unary(),
            .lparen => {
                p.next();
                const l = p.exprs(.rparen);
                p.need(.rparen);
                if (l.len == 1) return p.make(.{ .group = l[0] });
                if (!p.is(.kw_in) and !p.no_gt) p.syntax();
                return p.make(.{ .list = l });
            },
            .name => {
                p.next();
                const v = p.variable(t.text);
                if (!p.take(.lbracket)) return p.make(.{ .name = v });
                _ = p.markArray(v, p.func);
                const sub = p.exprs(.rbracket);
                p.need(.rbracket);
                if (p.is(.lbracket)) p.fail("arrays of arrays are not supported", .{});
                return p.make(.{ .elem = .{ .array = v, .sub = sub } });
            },
            .funcname => {
                p.next();
                const f = p.functionIndex(t.text);
                p.next();
                p.skipLines();
                const args = if (p.is(.rparen)) @as([]const *Expr, &.{}) else p.exprs(.rparen);
                p.need(.rparen);
                for (args, 0..) |a, i| if (a.* == .name) p.passed.append(core.arena, .{ .v = a.name, .in = p.func, .callee = f, .arg = @intCast(i) }) catch core.oom();
                return p.make(.{ .call = .{ .func = f, .args = args } });
            },
            .builtin => return p.call(),
            .kw_getline => {
                p.next();
                const to = p.optionalLvalue();
                if (!p.take(.lt)) return p.make(.{ .getline = .{ .from = .input, .source = null, .to = to } });
                return p.make(.{ .getline = .{ .from = .file, .source = p.postfix(), .to = to } });
            },
            else => p.syntax(),
        }
    }

    fn call(p: *Parser) *Expr {
        const id = std.meta.stringToEnum(Builtin, p.tok.text).?;
        const name = p.tok.text;
        p.next();
        var args: []const *Expr = &.{};
        if (p.is(.lparen)) {
            p.next();
            p.skipLines();
            if (!p.is(.rparen)) args = p.exprs(.rparen);
            p.skipLines();
            p.need(.rparen);
        } else if (id != .length) p.syntax();
        const least: usize, const most: usize = switch (id) {
            .length, .fflush, .srand => .{ 0, 1 },
            .rand, .systime => .{ 0, 0 },
            .strftime => .{ 0, 3 },
            .substr, .sub, .gsub => .{ 2, 3 },
            .match => .{ 2, 3 },
            .split, .patsplit => .{ 2, 4 },
            .gensub => .{ 3, 4 },
            .index, .atan2, .lshift, .rshift => .{ 2, 2 },
            .@"and", .@"or", .xor => .{ 2, 999 },
            .sprintf => .{ 1, 1 << 20 },
            .close, .mktime => .{ 1, 2 },
            .asort, .asorti => .{ 1, 3 },
            else => .{ 1, 1 },
        };
        if (args.len < least or args.len > most) p.fail("{d} is invalid as number of arguments for {s}", .{ args.len, name });
        const arrays: []const usize = switch (id) {
            .split, .patsplit => &.{ 1, 3 },
            .match => &.{2},
            .asort, .asorti => &.{ 0, 1 },
            else => &.{},
        };
        for (arrays) |k| if (k < args.len) {
            if (args[k].* != .name) p.fail("{s}: argument {d} is not an array", .{ name, k + 1 });
            _ = p.markArray(args[k].name, p.func);
        };
        return p.make(.{ .builtin = .{ .id = id, .args = args } });
    }
};
