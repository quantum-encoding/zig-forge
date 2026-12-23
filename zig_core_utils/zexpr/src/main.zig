//! zexpr - evaluate an expression given as arguments, as GNU expr does.

const std = @import("std");
const core = @import("core");
const regex = core.regex;
const Int = std.math.big.int.Managed;

pub const std_options = core.std_options;

const help =
    \\Usage: zexpr EXPRESSION
    \\Print the value of EXPRESSION, whose parts are separate arguments. From the
    \\weakest to the strongest binding:
    \\
    \\  A | B              A if it is neither empty nor 0, otherwise B
    \\  A & B              A if neither is empty or 0, otherwise 0
    \\  A < B   A <= B   A = B   A != B   A >= B   A > B
    \\                     compare as numbers if both are, else as text: 1 or 0
    \\  A + B   A - B
    \\  A * B   A / B   A % B
    \\  TEXT : REGEX       match the basic regular expression REGEX at the start of
    \\                       TEXT: gives what \(...\) matched, or without \(...\) the
    \\                       number of characters
    \\  match TEXT REGEX   the same
    \\  substr TEXT POS LEN   LEN characters of TEXT from POS on, counted from 1
    \\  index TEXT CHARS   where any of CHARS first stands in TEXT, or 0
    \\  length TEXT        the number of characters
    \\  + TOKEN            TOKEN as text, even if it is an operator or keyword
    \\  ( EXPRESSION )
    \\
    \\Integers can be of any size. Many operators must be quoted for the shell.
    \\
    \\Exit status: 0 if the value is neither empty nor 0, 1 if it is, 2 if EXPRESSION
    \\is not valid, 3 if an error occurred.
    \\
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
;

const invalid = 2;
const failure = 3;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zexpr", help, run);
}

const Value = union(enum) {
    int: Int,
    text: []const u8,

    fn string(v: Value) []const u8 {
        return switch (v) {
            .text => |t| t,
            .int => |n| n.toString(core.arena, 10, .lower) catch core.oom(),
        };
    }

    /// Empty, or some spelling of zero.
    fn isNull(v: Value) bool {
        switch (v) {
            .int => |n| return n.eqlZero(),
            .text => |t| {
                const d = if (t.len > 0 and t[0] == '-') t[1..] else t;
                if (d.len == 0) return t.len == 0;
                return std.mem.allEqual(u8, d, '0');
            },
        }
    }

    fn number(v: Value) ?Int {
        return switch (v) {
            .int => |n| n,
            .text => |t| parseInt(t),
        };
    }
};

fn parseInt(t: []const u8) ?Int {
    const d = if (t.len > 0 and t[0] == '-') t[1..] else t;
    if (d.len == 0) return null;
    for (d) |c| if (!std.ascii.isDigit(c)) return null;
    var n = Int.init(core.arena) catch core.oom();
    n.setString(10, t) catch core.oom();
    return n;
}

fn int(n: anytype) Value {
    return .{ .int = Int.initSet(core.arena, n) catch core.oom() };
}

var args: []const []const u8 = &.{};
var at: usize = 0;
/// How deep words are nested, limited so that they cannot exhaust the stack.
var depth: usize = 0;

fn run(all: []const []const u8) u8 {
    core.write_error_status = failure;
    args = all;
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) core.help();
        if (std.mem.eql(u8, args[0], "--version")) core.version();
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
    if (args.len == 0) core.usageErr(invalid, "missing operand", .{});
    const v = either(true);
    if (at < args.len) core.die(invalid, "syntax error: unexpected argument {f}", .{core.q(args[at])});
    core.out.write(v.string());
    core.out.byte('\n');
    return @intFromBool(v.isNull());
}

fn next(s: []const u8) bool {
    if (at >= args.len or !std.mem.eql(u8, args[at], s)) return false;
    at += 1;
    return true;
}

fn need() void {
    if (at < args.len) return;
    core.die(invalid, "syntax error: missing argument after {f}", .{core.q(args[at - 1])});
}

/// The parts that do not decide the result are parsed but not calculated, so that
/// "0 & 1 / 0" is no error.
fn either(go: bool) Value {
    var l = both(go);
    while (next("|")) {
        const r = both(go and l.isNull());
        if (l.isNull()) {
            l = r;
            if (l.isNull()) l = int(0);
        }
    }
    return l;
}

fn both(go: bool) Value {
    var l = compare(go);
    while (next("&")) {
        const r = compare(go and !l.isNull());
        if (l.isNull() or r.isNull()) l = int(0);
    }
    return l;
}

fn compare(go: bool) Value {
    var l = sum(go);
    while (true) {
        const ops = [_][]const u8{ "<", "<=", "=", "==", "!=", ">=", ">" };
        const op = for (ops, 0..) |s, i| {
            if (next(s)) break i;
        } else return l;
        const r = sum(go);
        if (!go) continue;
        const ord = if (l.number()) |a| (if (r.number()) |b| a.order(b) else null) else null;
        const o = ord orelse core.sys.collate(l.string(), r.string());
        l = int(@as(u8, @intFromBool(switch (op) {
            0 => o == .lt,
            1 => o != .gt,
            2, 3 => o == .eq,
            4 => o != .eq,
            5 => o != .lt,
            else => o == .gt,
        })));
    }
}

fn operand(v: Value) Int {
    return v.number() orelse core.die(invalid, "non-integer argument", .{});
}

fn sum(go: bool) Value {
    var l = product(go);
    while (true) {
        const plus = next("+");
        if (!plus and !next("-")) return l;
        const r = product(go);
        if (!go) continue;
        const a = operand(l);
        const b = operand(r);
        var n = Int.init(core.arena) catch core.oom();
        (if (plus) n.add(&a, &b) else n.sub(&a, &b)) catch core.oom();
        l = .{ .int = n };
    }
}

fn product(go: bool) Value {
    var l = matching(go);
    while (true) {
        const op: u8 = if (next("*")) '*' else if (next("/")) '/' else if (next("%")) '%' else return l;
        const r = matching(go);
        if (!go) continue;
        const a = operand(l);
        const b = operand(r);
        if (op != '*' and b.eqlZero()) core.die(invalid, "division by zero", .{});
        var n = Int.init(core.arena) catch core.oom();
        if (op == '*') {
            n.mul(&a, &b) catch core.oom();
        } else {
            // Towards zero, as in C, so the remainder has the sign of A.
            var rest = Int.init(core.arena) catch core.oom();
            n.divTrunc(&rest, &a, &b) catch core.oom();
            if (op == '%') n = rest;
        }
        l = .{ .int = n };
    }
}

fn matching(go: bool) Value {
    var l = word(go);
    while (next(":")) {
        const r = word(go);
        if (go) l = match(l.string(), r.string());
    }
    return l;
}

fn match(text: []const u8, pattern: []const u8) Value {
    var r = regex.Regex.compile(core.arena, pattern, .{ .utf8 = core.utf8 }) catch |e| core.die(invalid, "{s}", .{regex.message(e)});
    var caps: [2]?regex.Span = undefined;
    const hit = r.matchAt(text, 0, &caps);
    if (r.gave_up) core.die(failure, "error in regular expression matcher", .{});
    if (r.groups > 0) return .{ .text = if (hit) (if (caps[1]) |c| text[c.start..c.end] else "") else "" };
    return int(if (hit) length(text[0..caps[0].?.end]) else 0);
}

fn length(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += regex.decode(s, i, core.utf8).len;
    return n;
}

fn word(go: bool) Value {
    depth += 1;
    defer depth -= 1;
    if (depth > 4000) core.die(failure, "the expression is nested too deeply", .{});
    if (next("+")) {
        need();
        at += 1;
        return .{ .text = args[at - 1] };
    }
    if (next("length")) return int(length(word(go).string()));
    if (next("match")) {
        const l = word(go);
        const r = word(go);
        return if (go) match(l.string(), r.string()) else l;
    }
    if (next("index")) {
        const s = word(go).string();
        const set = word(go).string();
        var i: usize = 0;
        var n: usize = 0;
        while (i < s.len) {
            const c = regex.decode(s, i, core.utf8);
            i += c.len;
            n += 1;
            var k: usize = 0;
            while (k < set.len) {
                const x = regex.decode(set, k, core.utf8);
                if (x.c == c.c) return int(n);
                k += x.len;
            }
        }
        return int(0);
    }
    if (next("substr")) {
        const s = word(go).string();
        const from = word(go).number();
        const len = word(go).number();
        if (from == null or len == null or !from.?.isPositive() or !len.?.isPositive() or from.?.eqlZero() or len.?.eqlZero()) return .{ .text = "" };
        // What does not fit is past the end of any text.
        const skip = (from.?.toInt(usize) catch return .{ .text = "" }) - 1;
        const take = len.?.toInt(usize) catch s.len;
        const b = offset(s, 0, skip);
        return .{ .text = s[b..offset(s, b, take)] };
    }
    return primary(go);
}

/// The byte `n` characters after `from`.
fn offset(s: []const u8, from: usize, n: usize) usize {
    var i = from;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) i += regex.decode(s, i, core.utf8).len;
    return i;
}

fn primary(go: bool) Value {
    need();
    if (next("(")) {
        const v = either(go);
        if (at >= args.len) core.die(invalid, "syntax error: expecting ')' after {f}", .{core.q(args[at - 1])});
        if (!next(")")) core.die(invalid, "syntax error: expecting ')' instead of {f}", .{core.q(args[at])});
        return v;
    }
    if (next(")")) core.die(invalid, "syntax error: unexpected ')'", .{});
    at += 1;
    return .{ .text = args[at - 1] };
}
