//! Arithmetic expansion (POSIX.1-2024 2.6.4): the integer expressions of C on signed 64-bit
//! numbers, which wrap. Variables are read and assigned through the embedder.
const std = @import("std");
const ast = @import("ast.zig");
const mem = @import("mem.zig");

pub const Error = error{ Arith, TooDeep, OutOfMemory, Fatal };

/// Variables. `get` gives null for one that is unset, and fails for that itself under `set -u`.
pub const Env = struct {
    ctx: *anyopaque,
    get: *const fn (*anyopaque, []const u8) Error!?[]const u8,
    set: *const fn (*anyopaque, []const u8, i64) Error!void,
};

const Op = enum {
    end,
    num,
    name,
    lparen,
    rparen,
    comma,
    question,
    colon,
    assign,
    not,
    tilde,
    incr,
    decr,
    // Binary operators, each also `op=` where C has it.
    mul,
    div,
    mod,
    add,
    sub,
    shl,
    shr,
    lt,
    le,
    gt,
    ge,
    eq,
    ne,
    band,
    bxor,
    bor,
    land,
    lor,

    fn precedence(o: Op) u8 {
        return switch (o) {
            .mul, .div, .mod => 10,
            .add, .sub => 9,
            .shl, .shr => 8,
            .lt, .le, .gt, .ge => 7,
            .eq, .ne => 6,
            .band => 5,
            .bxor => 4,
            .bor => 3,
            .land => 2,
            .lor => 1,
            else => 0,
        };
    }
};

pub const Eval = struct {
    s: []const u8,
    env: Env,
    guard: mem.Guard,
    i: usize = 0,
    op: Op = .end,
    /// The operator was followed by `=`.
    compound: bool = false,
    num: i64 = 0,
    name: []const u8 = "",
    start: usize = 0,
    /// In a part C would not evaluate: parsed, without effects.
    dead: u32 = 0,
    err: []const u8 = "",

    const Value = struct { v: i64, name: ?[]const u8 = null };

    pub fn run(e: *Eval) Error!i64 {
        try e.next();
        if (e.op == .end) return 0;
        const r = try e.comma();
        if (e.op != .end) return e.fail("arithmetic syntax error");
        return r;
    }

    fn fail(e: *Eval, m: []const u8) Error {
        e.err = m;
        return error.Arith;
    }

    fn next(e: *Eval) Error!void {
        const s = e.s;
        while (e.i < s.len and std.ascii.isWhitespace(s[e.i])) e.i += 1;
        e.start = e.i;
        e.compound = false;
        if (e.i >= s.len) {
            e.op = .end;
            return;
        }
        const c = s[e.i];
        if (std.ascii.isDigit(c)) {
            const from = e.i;
            while (e.i < s.len and ast.nameChar(s[e.i])) e.i += 1;
            e.num = number(s[from..e.i]) orelse return e.fail("bad number");
            e.op = .num;
            return;
        }
        if (ast.nameStart(c)) {
            const from = e.i;
            while (e.i < s.len and ast.nameChar(s[e.i])) e.i += 1;
            e.name = s[from..e.i];
            e.op = .name;
            return;
        }
        const d = if (e.i + 1 < s.len) s[e.i + 1] else 0;
        e.i += 1;
        const two = c == d;
        e.op = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            ',' => .comma,
            '?' => .question,
            ':' => .colon,
            '~' => .tilde,
            '*' => .mul,
            '/' => .div,
            '%' => .mod,
            '^' => .bxor,
            '+' => if (two) .incr else .add,
            '-' => if (two) .decr else .sub,
            '<' => if (two) .shl else if (d == '=') .le else .lt,
            '>' => if (two) .shr else if (d == '=') .ge else .gt,
            '=' => if (two) .eq else .assign,
            '!' => if (d == '=') .ne else .not,
            '&' => if (two) .land else .band,
            '|' => if (two) .lor else .bor,
            else => return e.fail("arithmetic syntax error"),
        };
        switch (e.op) {
            .incr, .decr, .shl, .le, .shr, .ge, .eq, .ne, .land, .lor => e.i += 1,
            else => {},
        }
        switch (e.op) {
            .mul, .div, .mod, .add, .sub, .shl, .shr, .band, .bxor, .bor => if (e.i < s.len and s[e.i] == '=') {
                e.compound = true;
                e.i += 1;
            },
            else => {},
        }
    }

    /// Decimal, octal or hexadecimal. One too large is held to the largest, as strtoimax does.
    pub fn number(s: []const u8) ?i64 {
        var base: u8 = 10;
        var t = s;
        if (s.len > 1 and s[0] == '0') {
            if (s[1] == 'x' or s[1] == 'X') {
                base = 16;
                t = s[2..];
                if (t.len == 0) return null;
            } else {
                base = 8;
                t = s[1..];
            }
        }
        var v: i64 = 0;
        for (t) |c| {
            const d = std.fmt.charToDigit(c, base) catch return null;
            v = v *| base +| d;
        }
        return v;
    }

    fn load(e: *Eval, x: Value) Error!i64 {
        const n = x.name orelse return x.v;
        if (e.dead > 0) return 0;
        const text = try e.env.get(e.env.ctx, n) orelse return 0;
        const t = std.mem.trim(u8, text, " \t\n");
        if (t.len == 0) return 0;
        const signed = t[0] == '-' or t[0] == '+';
        const v = number(t[@intFromBool(signed)..]) orelse {
            e.name = n;
            return e.fail("illegal number in variable");
        };
        if (signed and t.len == 1) return e.fail("illegal number in variable");
        return if (t[0] == '-') 0 -% v else v;
    }

    fn store(e: *Eval, n: []const u8, v: i64) Error!void {
        if (e.dead == 0) try e.env.set(e.env.ctx, n, v);
    }

    fn comma(e: *Eval) Error!i64 {
        var r = try e.assignment();
        while (e.op == .comma) {
            try e.next();
            r = try e.assignment();
        }
        return r;
    }

    fn assignment(e: *Eval) Error!i64 {
        return e.load(try e.assignValue());
    }

    fn assignValue(e: *Eval) Error!Value {
        try e.guard.check();
        const left = try e.conditional();
        if (e.op != .assign and !e.compound) return left;
        const n = left.name orelse return e.fail("assignment to something that is not a variable");
        const op = e.op;
        try e.next();
        const right = try e.assignment();
        const v = if (op == .assign) right else try e.apply(op, try e.load(left), right);
        try e.store(n, v);
        return .{ .v = v };
    }

    fn conditional(e: *Eval) Error!Value {
        const c = try e.binary(1);
        if (e.op != .question) return c;
        const yes = try e.load(c) != 0;
        try e.next();
        e.dead += @intFromBool(!yes);
        const a = try e.comma();
        e.dead -= @intFromBool(!yes);
        if (e.op != .colon) return e.fail("arithmetic syntax error: expecting ':'");
        try e.next();
        e.dead += @intFromBool(yes);
        try e.guard.check();
        const b = try e.load(try e.conditional());
        e.dead -= @intFromBool(yes);
        return .{ .v = if (yes) a else b };
    }

    fn binary(e: *Eval, min: u8) Error!Value {
        var left = try e.unary();
        while (true) {
            if ((e.op == .incr or e.op == .decr) and left.name == null) {
                // 5--3 is 5 - -3: nothing here can be counted up or down.
                e.op = if (e.op == .incr) .add else .sub;
                e.i = e.start + 1;
            }
            const op = e.op;
            const prec = op.precedence();
            if (prec < min or prec == 0 or e.compound) return left;
            const l = try e.load(left);
            try e.next();
            const skip = (op == .land and l == 0) or (op == .lor and l != 0);
            e.dead += @intFromBool(skip);
            const r = try e.load(try e.binary(prec + 1));
            e.dead -= @intFromBool(skip);
            left = .{ .v = try e.apply(op, l, r) };
        }
    }

    fn apply(e: *Eval, op: Op, l: i64, r: i64) Error!i64 {
        return switch (op) {
            .mul => l *% r,
            .div, .mod => {
                if (r == 0) return if (e.dead > 0) 0 else e.fail("division by zero");
                // The smallest number has no positive twin.
                if (r == -1) return if (op == .div) 0 -% l else 0;
                return if (op == .div) @divTrunc(l, r) else @rem(l, r);
            },
            .add => l +% r,
            .sub => l -% r,
            .shl => l << @truncate(@as(u64, @bitCast(r))),
            .shr => l >> @truncate(@as(u64, @bitCast(r))),
            .lt => @intFromBool(l < r),
            .le => @intFromBool(l <= r),
            .gt => @intFromBool(l > r),
            .ge => @intFromBool(l >= r),
            .eq => @intFromBool(l == r),
            .ne => @intFromBool(l != r),
            .band => l & r,
            .bxor => l ^ r,
            .bor => l | r,
            .land => @intFromBool(l != 0 and r != 0),
            .lor => @intFromBool(l != 0 or r != 0),
            else => unreachable,
        };
    }

    fn unary(e: *Eval) Error!Value {
        try e.guard.check();
        const op = e.op;
        if (e.compound) return e.fail("arithmetic syntax error");
        switch (op) {
            .add, .sub, .not, .tilde => {
                try e.next();
                const v = try e.load(try e.unary());
                return .{ .v = switch (op) {
                    .add => v,
                    .sub => 0 -% v,
                    .not => @intFromBool(v == 0),
                    else => ~v,
                } };
            },
            .incr, .decr => {
                try e.next();
                const x = try e.unary();
                const by: i64 = if (op == .incr) 1 else -1;
                // On a number these are two signs.
                const n = x.name orelse return .{ .v = x.v };
                const v = try e.load(x) +% by;
                try e.store(n, v);
                return .{ .v = v };
            },
            .num => {
                const v = e.num;
                try e.next();
                return .{ .v = v };
            },
            .name => {
                const n = e.name;
                try e.next();
                if (e.op == .incr or e.op == .decr) {
                    const by: i64 = if (e.op == .incr) 1 else -1;
                    const v = try e.load(.{ .v = 0, .name = n });
                    try e.store(n, v +% by);
                    try e.next();
                    return .{ .v = v };
                }
                return .{ .v = 0, .name = n };
            },
            .lparen => {
                try e.next();
                var r = try e.assignValue();
                while (e.op == .comma) {
                    _ = try e.load(r);
                    try e.next();
                    r = try e.assignValue();
                }
                if (e.op != .rparen) return e.fail("arithmetic syntax error: expecting ')'");
                try e.next();
                return r;
            },
            .end => return e.fail("arithmetic syntax error: unexpected end"),
            else => return e.fail("arithmetic syntax error"),
        }
    }
};

test "constants, as strtoimax reads them" {
    // ISO C: out of range gives INTMAX_MAX.
    try std.testing.expectEqual(std.math.maxInt(i64), Eval.number("9223372036854775807"));
    try std.testing.expectEqual(std.math.maxInt(i64), Eval.number("9223372036854775808"));
    try std.testing.expectEqual(std.math.maxInt(i64), Eval.number("0xffffffffffffffffffff"));
    try std.testing.expectEqual(255, Eval.number("0377"));
    try std.testing.expectEqual(null, Eval.number("08"));
    try std.testing.expectEqual(null, Eval.number("0x"));
}
