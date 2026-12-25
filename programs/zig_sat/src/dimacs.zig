//! Reads formulas in DIMACS CNF and proofs in LRAT text. Everything in a file may be a lie:
//! nothing is allocated for what a header promises, only for what is there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const types = @import("types.zig");
const Lit = types.Lit;
const Checker = @import("Checker.zig");

pub const Error = error{ BadInput, ReadFailed, OutOfMemory };

pub const Input = struct {
    in: *Reader,
    line: u64 = 1,
    /// Why, after `error.BadInput`.
    why: []const u8 = "",

    pub fn bad(i: *Input, why: []const u8) Error {
        i.why = why;
        return error.BadInput;
    }

    pub fn peek(i: *Input) Error!?u8 {
        return i.in.peekByte() catch |e| switch (e) {
            error.EndOfStream => null,
            error.ReadFailed => error.ReadFailed,
        };
    }

    fn skip(i: *Input) void {
        if (i.in.buffered()[0] == '\n') i.line += 1;
        i.in.toss(1);
    }

    pub fn endLine(i: *Input) Error!void {
        while (try i.peek()) |c| {
            i.skip();
            if (c == '\n') return;
        }
    }

    pub fn blanks(i: *Input, lines: bool) Error!void {
        while (try i.peek()) |c| switch (c) {
            ' ', '\t', '\r' => i.skip(),
            '\n' => if (lines) i.skip() else return,
            else => return,
        };
    }

    /// A word that has to stand here.
    pub fn word(i: *Input, comptime w: []const u8) Error!void {
        for (w) |c| {
            if (try i.peek() != c) return i.bad("expected \"" ++ w ++ "\"");
            i.skip();
        }
        if (try i.peek()) |c| if (!space(c)) return i.bad("expected \"" ++ w ++ "\"");
    }

    pub fn number(i: *Input) Error!i64 {
        const negative = try i.peek() == '-';
        if (negative) i.skip();
        var n: u63 = 0;
        var digits: usize = 0;
        while (try i.peek()) |c| {
            if (!std.ascii.isDigit(c)) {
                if (space(c)) break;
                return i.bad("not a number");
            }
            i.skip();
            digits += 1;
            n = std.math.mul(u63, n, 10) catch return i.bad("the number is too large");
            n = std.math.add(u63, n, c - '0') catch return i.bad("the number is too large");
        }
        if (digits == 0) return i.bad("not a number");
        return if (negative) -@as(i64, n) else n;
    }

    /// Literals up to a 0.
    pub fn literals(i: *Input, gpa: Allocator, out: *std.ArrayList(Lit)) Error!void {
        out.clearRetainingCapacity();
        while (true) {
            try i.blanks(true);
            if (try i.peek() == null) return i.bad("the last clause has no 0 at its end");
            const n = try i.number();
            if (n == 0) return;
            const l = Lit.fromDimacs(n) orelse return i.bad("the variable is too large");
            if (out.items.len == types.max_clause) return i.bad("the clause is too long");
            try out.append(gpa, l);
        }
    }

    fn space(c: u8) bool {
        return c == ' ' or c == '\n' or c == '\t' or c == '\r';
    }
};

/// "p cnf", then clauses.
pub const Cnf = struct {
    input: Input,
    vars: u64 = 0,
    clauses: u64 = 0,
    read: u64 = 0,
    clause: std.ArrayList(Lit) = .empty,

    /// Reads up to the end of the header.
    pub fn init(in: *Reader) Cnf {
        return .{ .input = .{ .in = in } };
    }

    pub fn deinit(c: *Cnf, gpa: Allocator) void {
        c.clause.deinit(gpa);
        c.* = undefined;
    }

    pub fn header(c: *Cnf) Error!void {
        const i = &c.input;
        while (true) {
            try i.blanks(true);
            if (try i.peek() != 'c') break;
            try i.endLine();
        }
        try i.word("p");
        try i.blanks(false);
        try i.word("cnf");
        for ([_]*u64{ &c.vars, &c.clauses }) |x| {
            try i.blanks(false);
            const n = try i.number();
            if (n < 0) return i.bad("a negative count");
            x.* = @intCast(n);
        }
        if (c.vars > types.max_vars) return i.bad("too many variables");
        try i.blanks(false);
        const end = try i.peek();
        if (end != null and end != '\n') return i.bad("something after the header");
    }

    /// The next clause, which is good until the one after it is read. Null after the last.
    pub fn next(c: *Cnf, gpa: Allocator) Error!?[]const Lit {
        const i = &c.input;
        while (true) {
            try i.blanks(true);
            const b = try i.peek() orelse {
                if (c.read < c.clauses) return i.bad("fewer clauses than the header says");
                return null;
            };
            if (b == 'c') {
                try i.endLine();
                continue;
            }
            // The files of SATLIB end like this.
            if (b == '%' and c.read == c.clauses) return null;
            break;
        }
        if (c.read == c.clauses) return i.bad("more clauses than the header says");
        try i.literals(gpa, &c.clause);
        for (c.clause.items) |l| if (l.v >= c.vars) return i.bad("a variable beyond the header's count");
        c.read += 1;
        return c.clause.items;
    }
};

/// Weighted clauses, in the form with "p wcnf" or in that of the MaxSAT Evaluations since
/// 2022, which has no header and an "h" before hard clauses.
pub const Wcnf = struct {
    input: Input,
    /// Null in the form without a header.
    header: ?struct { vars: u64, clauses: u64, top: u64 } = null,
    read: u64 = 0,
    clause: std.ArrayList(Lit) = .empty,

    pub const Clause = struct {
        /// Null for a hard clause.
        weight: ?u64,
        lits: []const Lit,
    };

    pub fn init(in: *Reader) Wcnf {
        return .{ .input = .{ .in = in } };
    }

    pub fn deinit(c: *Wcnf, gpa: Allocator) void {
        c.clause.deinit(gpa);
        c.* = undefined;
    }

    pub fn next(c: *Wcnf, gpa: Allocator) Error!?Clause {
        const i = &c.input;
        const first = while (true) {
            try i.blanks(true);
            const b = try i.peek() orelse {
                if (c.header) |h| if (c.read < h.clauses) return i.bad("fewer clauses than the header says");
                return null;
            };
            switch (b) {
                'c' => try i.endLine(),
                'p' => {
                    if (c.header != null or c.read != 0) return i.bad("a header that is not at the start");
                    try c.readHeader();
                },
                else => break b,
            }
        };
        if (c.header) |h| if (c.read == h.clauses) return i.bad("more clauses than the header says");
        var weight: ?u64 = null;
        if (first == 'h' and c.header == null) try i.word("h") else {
            const n = try i.number();
            if (n < 0) return i.bad("a negative weight");
            weight = @intCast(n);
            if (c.header) |h| if (weight.? >= h.top) {
                weight = null;
            };
        }
        try i.literals(gpa, &c.clause);
        if (c.header) |h| for (c.clause.items) |l| if (l.v >= h.vars) return i.bad("a variable beyond the header's count");
        c.read += 1;
        return .{ .weight = weight, .lits = c.clause.items };
    }

    fn readHeader(c: *Wcnf) Error!void {
        const i = &c.input;
        try i.word("p");
        try i.blanks(false);
        try i.word("wcnf");
        // Without the last one there are no hard clauses.
        var n = [3]u64{ 0, 0, std.math.maxInt(u64) };
        for (&n, 0..) |*x, k| {
            try i.blanks(false);
            const end = try i.peek();
            if (k == 2 and (end == null or end == '\n')) break;
            const v = try i.number();
            if (v < 0) return i.bad("a negative count");
            x.* = @intCast(v);
        }
        if (n[0] > types.max_vars) return i.bad("too many variables");
        try i.blanks(false);
        const end = try i.peek();
        if (end != null and end != '\n') return i.bad("something after the header");
        c.header = .{ .vars = n[0], .clauses = n[1], .top = n[2] };
    }
};

/// The next line of an LRAT proof, given to the checker. False at the end.
pub const Lrat = struct {
    input: Input,
    /// A variable beyond these is refused. The checker needs memory for the largest one.
    vars: u64 = types.max_vars,
    lits: std.ArrayList(Lit) = .empty,
    hints: std.ArrayList(i64) = .empty,

    pub fn deinit(p: *Lrat, gpa: Allocator) void {
        p.lits.deinit(gpa);
        p.hints.deinit(gpa);
        p.* = undefined;
    }

    pub fn step(p: *Lrat, gpa: Allocator, checker: *Checker) (Error || Checker.Error)!bool {
        const i = &p.input;
        while (true) {
            try i.blanks(true);
            const c = try i.peek() orelse return false;
            if (c != 'c') break;
            try i.endLine();
        }
        const id = try i.number();
        if (id <= 0) return i.bad("a clause's number must be positive");
        try i.blanks(false);
        const deletion = try i.peek() == 'd';
        if (deletion) try i.word("d") else try i.literals(gpa, &p.lits);
        if (!deletion) for (p.lits.items) |l| if (l.v >= p.vars) return i.bad("the variable is too large");
        p.hints.clearRetainingCapacity();
        while (true) {
            try i.blanks(true);
            if (try i.peek() == null) return i.bad("the last line has no 0 at its end");
            const n = try i.number();
            if (n == 0) break;
            if (deletion and n < 0) return i.bad("a clause's number must be positive");
            if (deletion) try checker.remove(@intCast(n), null) else try p.hints.append(gpa, n);
        }
        if (!deletion) try checker.addRat(@intCast(id), p.lits.items, p.hints.items);
        return true;
    }
};

test "headers and clauses" {
    const gpa = std.testing.allocator;
    const Case = struct { []const u8, ?usize };
    for ([_]Case{
        .{ "c x\np cnf 3 2\n1 -3 0\nc between\n2\n3\t-1 0\n", 2 },
        .{ "p cnf 0 0\n", 0 },
        .{ "p cnf 0 0", 0 },
        .{ "p cnf 5 1\n0\n", 1 },
        .{ "p cnf 1 1\r\n1 0\r\n%\n0\n", 1 },
        .{ "", null },
        .{ "p\n", null },
        .{ "p cnf\n", null },
        .{ "p cnfx 1 1\n", null },
        .{ "p cnf 1 1 1\n1 0\n", null },
        .{ "p cnf -1 1\n", null },
        .{ "p cnf 1 2\n1 0\n", null },
        .{ "p cnf 1 1\n1 0\n1 0\n", null },
        .{ "p cnf 1 1\n1\n", null },
        .{ "p cnf 1 1\n1", null },
        .{ "p cnf 1 1\n2 0\n", null },
        .{ "p cnf 1 1\n1x 0\n", null },
        .{ "p cnf 1 1\n- 0\n", null },
        .{ "p cnf 1 1\n99999999999999999999999 0\n", null },
        .{ "p cnf 268435457 0\n", null },
        .{ "p cnf 1 1\n%\n0\n", null },
    }) |t| {
        var in: Reader = .fixed(t[0]);
        var c: Cnf = .init(&in);
        defer c.deinit(gpa);
        const n: Error!usize = blk: {
            c.header() catch |e| break :blk e;
            while (c.next(gpa) catch |e| break :blk e) |_| {}
            break :blk c.read;
        };
        if (t[1]) |want| try std.testing.expectEqual(want, try n) else try std.testing.expectError(error.BadInput, n);
    }
}

test "proofs that drat-trim made" {
    const gpa = std.testing.allocator;
    const Files = struct { []const u8, []const u8 };
    for ([_]Files{
        .{ @embedFile("testdata/example-4-vars.cnf"), @embedFile("testdata/example-4-vars.lrat") },
        .{ @embedFile("testdata/example-5-vars.cnf"), @embedFile("testdata/example-5-vars.lrat") },
        .{ @embedFile("testdata/uuf-30-1.cnf"), @embedFile("testdata/uuf-30-1.lrat") },
        .{ @embedFile("testdata/uuf-50-2.cnf"), @embedFile("testdata/uuf-50-2.lrat") },
    }) |f| {
        try std.testing.expect(try proves(gpa, f[0], f[1]));
        // Cut short, it proves nothing.
        try std.testing.expect(!try proves(gpa, f[0], f[1][0 .. std.mem.lastIndexOfScalar(u8, f[1][0 .. f[1].len - 1], '\n').? + 1]));
        // No RUP step can do without its last hint. In a RAT step it can be one too many, and
        // the example with five variables makes a sixth, about which anything goes.
        if (std.mem.startsWith(u8, f[0], "p cnf 5 ")) continue;
        var lines = std.mem.splitScalar(u8, f[1], '\n');
        while (lines.next()) |l| {
            if (l.len == 0 or std.mem.indexOfScalar(u8, l, 'd') != null) continue;
            if (std.mem.indexOfScalar(u8, l[std.mem.indexOf(u8, l, " 0 ").?..], '-') != null) continue;
            const last = std.mem.lastIndexOfScalar(u8, l[0 .. l.len - 2], ' ').?;
            const at = @intFromPtr(l.ptr) - @intFromPtr(f[1].ptr);
            const bad = try std.mem.concat(gpa, u8, &.{ f[1][0 .. at + last], " 0", f[1][at + l.len ..] });
            defer gpa.free(bad);
            errdefer std.debug.print("line {s}\n", .{l});
            try std.testing.expect(!try proves(gpa, f[0], bad));
        }
    }
}

fn proves(gpa: Allocator, formula: []const u8, text: []const u8) !bool {
    var checker: Checker = .init(gpa);
    defer checker.deinit();
    var in: Reader = .fixed(formula);
    var c: Cnf = .init(&in);
    defer c.deinit(gpa);
    try c.header();
    while (try c.next(gpa)) |lits| try checker.addOriginal(c.read, lits);
    var pin: Reader = .fixed(text);
    var p: Lrat = .{ .input = .{ .in = &pin } };
    defer p.deinit(gpa);
    while (true) {
        if (!(p.step(gpa, &checker) catch |e| switch (e) {
            error.BadProof => return false,
            else => return e,
        })) return checker.refuted;
    }
}

test "weighted clauses in both forms" {
    const gpa = std.testing.allocator;
    const hard = std.math.maxInt(u64);
    for ([_]struct { []const u8, ?[]const u64 }{
        .{ "c x\np wcnf 2 3 10\n10 1 0\n3 -1 2 0\n9 -2 0\n", &.{ hard, 3, 9 } },
        .{ "p wcnf 2 2\n10 1 0\n3 -1 2 0\n", &.{ 10, 3 } },
        .{ "c x\nh 1 2 0\n5 -1 0\nc y\nh -2 0\n1 0\n", &.{ hard, 5, hard, 1 } },
        .{ "", &.{} },
        .{ "h 1 0\np wcnf 1 1 1\n1 1 0\n", null },
        .{ "p wcnf 1 1 5\nh 1 0\n", null },
        .{ "p wcnf 1 1 5\n1 2 0\n", null },
        .{ "p wcnf 1 2 5\n1 1 0\n", null },
        .{ "p wcnf 1 1 5 5\n1 1 0\n", null },
        .{ "-1 1 0\n", null },
        .{ "h1 0\n", null },
        .{ "h 1\n", null },
        .{ "99999999999999999999 1 0\n", null },
    }) |t| {
        var in: Reader = .fixed(t[0]);
        var c: Wcnf = .init(&in);
        defer c.deinit(gpa);
        var got: [4]u64 = undefined;
        var n: usize = 0;
        const failed: ?Error = while (true) {
            const x = c.next(gpa) catch |e| break e;
            const y = x orelse break null;
            got[n] = y.weight orelse hard;
            n += 1;
        };
        if (t[1]) |want| {
            try std.testing.expectEqual(null, failed);
            try std.testing.expectEqualSlices(u64, want, got[0..n]);
        } else try std.testing.expectEqual(error.BadInput, failed.?);
    }
}
