//! ztest - evaluate a condition, as GNU test does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

pub fn main(i: core.Init) u8 {
    core.write_error_status = 2;
    return core.start(i, "ztest", "", run);
}

/// The expression and how far it has been read.
var argv: []const []const u8 = &.{};
var pos: usize = 0;

fn bad(comptime fmt: []const u8, args: anytype) noreturn {
    core.die(2, fmt, args);
}

fn missing() noreturn {
    bad("missing argument after {f}", .{core.q(argv[argv.len - 1])});
}

/// Step on; `more` says that something has to follow.
fn advance(more: bool) void {
    pos += 1;
    if (more and pos >= argv.len) missing();
}

fn is(i: usize, s: []const u8) bool {
    return i < argv.len and std.mem.eql(u8, argv[i], s);
}

fn run(args: []const []const u8) u8 {
    if (args.len == 0) return 1;
    argv = args;
    const v = some(args.len);
    if (pos != argv.len) bad("extra argument {f}", .{core.q(argv[pos])});
    return if (v) 0 else 1;
}

/// POSIX fixes the meaning of up to four arguments by their number alone.
fn some(n: usize) bool {
    switch (n) {
        1 => return one(),
        2 => return two(),
        3 => return three(),
        4 => {
            if (is(pos, "!")) {
                advance(true);
                return !three();
            }
            if (is(pos, "(") and is(pos + 3, ")")) {
                advance(false);
                const v = two();
                advance(false);
                return v;
            }
        },
        else => {},
    }
    return either();
}

fn one() bool {
    pos += 1;
    return argv[pos - 1].len > 0;
}

fn two() bool {
    if (is(pos, "!")) {
        advance(false);
        return !one();
    }
    if (argv[pos].len == 2 and argv[pos][0] == '-') return unary();
    missing();
}

fn three() bool {
    if (operator(argv[pos + 1])) |op| return binary(op);
    if (is(pos, "!")) {
        advance(true);
        return !two();
    }
    if (is(pos, "(") and is(pos + 2, ")")) {
        advance(false);
        const v = one();
        advance(false);
        return v;
    }
    if (is(pos + 1, "-a") or is(pos + 1, "-o")) return either();
    bad("{f}: binary operator expected", .{core.q(argv[pos + 1])});
}

fn either() bool {
    var v = false;
    while (true) {
        // Both sides are always read, for errors in either to show.
        const x = both();
        v = v or x;
        if (!is(pos, "-o")) return v;
        advance(false);
    }
}

fn both() bool {
    var v = true;
    while (true) {
        const x = term();
        v = v and x;
        if (!is(pos, "-a")) return v;
        advance(false);
    }
}

fn term() bool {
    var not = false;
    while (is(pos, "!")) {
        advance(true);
        not = !not;
    }
    if (pos >= argv.len) missing();
    const v = v: {
        if (is(pos, "(")) {
            advance(true);
            var n: usize = 1;
            while (pos + n < argv.len and !is(pos + n, ")")) : (n += 1) if (n == 4) {
                n = argv.len - pos;
                break;
            };
            const x = some(n);
            if (pos >= argv.len) bad("{f} expected", .{core.q(")")});
            if (!is(pos, ")")) bad("{f} expected, found {f}", .{ core.q(")"), core.q(argv[pos]) });
            advance(false);
            break :v x;
        }
        const left = argv.len - pos;
        // "-l STRING" stands for the length of the string.
        if (left >= 4 and is(pos, "-l")) if (operator(argv[pos + 2])) |op| break :v lengthFirst(op);
        if (left >= 3) if (operator(argv[pos + 1])) |op| break :v binary(op);
        if (argv[pos].len == 2 and argv[pos][0] == '-') break :v unary();
        break :v one();
    };
    return v != not;
}

const Op = enum { eq, ne, lt, le, gt, ge, nt, ot, ef, same, differ, before, after };

fn operator(s: []const u8) ?Op {
    const table = [_]struct { []const u8, Op }{
        .{ "=", .same }, .{ "==", .same }, .{ "!=", .differ }, .{ "<", .before }, .{ ">", .after },
        .{ "-eq", .eq }, .{ "-ne", .ne },  .{ "-lt", .lt },    .{ "-le", .le },   .{ "-gt", .gt },
        .{ "-ge", .ge }, .{ "-nt", .nt },  .{ "-ot", .ot },    .{ "-ef", .ef },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], s)) return t[1];
    return null;
}

fn lengthFirst(op: Op) bool {
    advance(false);
    return compare(op, true);
}

fn binary(op: Op) bool {
    return compare(op, false);
}

/// `pos` is at the left side.
fn compare(op: Op, left_length: bool) bool {
    const l = argv[pos];
    var r = argv[pos + 2];
    const right_length = pos + 3 < argv.len and std.mem.eql(u8, r, "-l");
    switch (op) {
        .eq, .ne, .lt, .le, .gt, .ge => {
            if (right_length) r = argv[pos + 3];
            pos += if (right_length) 4 else 3;
            var a: [24]u8 = undefined;
            var b: [24]u8 = undefined;
            const c = order(if (left_length) length(&a, l) else integer(l), if (right_length) length(&b, r) else integer(r));
            return switch (op) {
                .eq => c == .eq,
                .ne => c != .eq,
                .lt => c == .lt,
                .le => c != .gt,
                .gt => c == .gt,
                else => c != .lt,
            };
        },
        .nt, .ot, .ef => {
            const name = argv[pos + 1];
            pos += 3;
            if (left_length or right_length) bad("{s} does not accept -l", .{name});
            const a = sys.stat(l) catch null;
            const b = sys.stat(r) catch null;
            return switch (op) {
                .ef => a != null and b != null and a.?.same(b.?),
                .nt => a != null and (b == null or a.?.mtime.order(b.?.mtime) == .gt),
                else => b != null and (a == null or a.?.mtime.order(b.?.mtime) == .lt),
            };
        },
        else => {
            pos += 3;
            return switch (op) {
                .same => std.mem.eql(u8, l, r),
                .differ => !std.mem.eql(u8, l, r),
                .before => sys.collate(l, r) == .lt,
                else => sys.collate(l, r) == .gt,
            };
        },
    }
}

fn length(b: []u8, s: []const u8) []const u8 {
    return std.fmt.bufPrint(b, "{d}", .{s.len}) catch unreachable;
}

/// The digits of an integer of any size, with a minus sign if it has one.
fn integer(s: []const u8) []const u8 {
    var t = std.mem.trim(u8, s, " \t");
    if (t.len > 0 and t[0] == '+') t = t[1..];
    const d = if (t.len > 0 and t[0] == '-' and t.ptr != s.ptr + s.len) t[1..] else t;
    const plus_minus = s.len > 0 and std.mem.indexOf(u8, s, "+-") != null;
    var ok = d.len > 0 and !plus_minus;
    for (d) |c| if (!std.ascii.isDigit(c)) {
        ok = false;
    };
    if (!ok) bad("invalid integer {f}", .{core.q(s)});
    return t;
}

fn order(a: []const u8, b: []const u8) std.math.Order {
    const x = signed(a);
    const y = signed(b);
    if (x[0] != y[0]) return if (x[0]) .lt else .gt;
    const m = if (x[1].len != y[1].len) std.math.order(x[1].len, y[1].len) else std.mem.order(u8, x[1], y[1]);
    return if (x[0]) m.invert() else m;
}

/// Whether it is below zero, and its digits without leading zeros.
fn signed(s: []const u8) struct { bool, []const u8 } {
    const minus = s[0] == '-';
    const d = std.mem.trimStart(u8, if (minus) s[1..] else s, "0");
    return .{ minus and d.len > 0, d };
}

fn unary() bool {
    const op = argv[pos][1];
    if (std.mem.indexOfScalar(u8, "erwxNOGfdsScbpLhugktnz", op) == null)
        bad("{f}: unary operator expected", .{core.q(argv[pos])});
    advance(true);
    pos += 1;
    const a = argv[pos - 1];
    switch (op) {
        'n' => return a.len > 0,
        'z' => return a.len == 0,
        'r' => return may(a, .{ .r = true }),
        'w' => return may(a, .{ .w = true }),
        'x' => return may(a, .{ .x = true }),
        't' => {
            const fd = std.fmt.parseInt(i32, integer(a), 10) catch return false;
            return fd >= 0 and sys.isatty(fd);
        },
        else => {},
    }
    const st = sys.statAt(sys.cwd, a, if (op == 'L' or op == 'h') .nofollow else .follow) catch return false;
    const S = sys.S;
    return switch (op) {
        'e' => true,
        'N' => st.atime.order(st.mtime) == .lt,
        'O' => st.uid == sys.geteuid(),
        'G' => st.gid == sys.getegid(),
        'f' => st.isReg(),
        'd' => st.isDir(),
        's' => st.size > 0,
        'S' => st.kind() == S.IFSOCK,
        'c' => st.kind() == S.IFCHR,
        'b' => st.kind() == S.IFBLK,
        'p' => st.kind() == S.IFIFO,
        'L', 'h' => st.isLink(),
        'u' => st.mode & S.ISUID != 0,
        'g' => st.mode & S.ISGID != 0,
        'k' => st.mode & S.ISVTX != 0,
        else => unreachable,
    };
}

fn may(path: []const u8, a: sys.Access) bool {
    return if (sys.access(sys.cwd, path, a)) |_| true else |_| false;
}
