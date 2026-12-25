//! The functions of `$(name arguments)`.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const expand = @import("expand.zig");
const dirs = @import("dirs.zig");
const sysm = @import("sys.zig");
const Make = make.Make;
const Error = make.Error;
const List = text.List;
const Words = text.Words;
const Joiner = text.Joiner;

const Args = []const []const u8;

pub const Function = struct {
    name: []const u8,
    min: u8,
    /// 0: any number. A last allowed argument keeps its commas.
    max: u8,
    /// Arguments are expanded before the call.
    expands: bool = true,
    run: *const fn (*Make, *List, Args) Error!void,
};

const table = [_]Function{
    .{ .name = "abspath", .min = 0, .max = 1, .run = abspath },
    .{ .name = "addprefix", .min = 2, .max = 2, .run = addprefix },
    .{ .name = "addsuffix", .min = 2, .max = 2, .run = addsuffix },
    .{ .name = "and", .min = 1, .max = 0, .expands = false, .run = andFn },
    .{ .name = "basename", .min = 0, .max = 1, .run = basename },
    .{ .name = "call", .min = 1, .max = 0, .run = call },
    .{ .name = "dir", .min = 0, .max = 1, .run = dir },
    .{ .name = "error", .min = 0, .max = 1, .run = errorFn },
    .{ .name = "eval", .min = 0, .max = 1, .run = eval },
    .{ .name = "file", .min = 1, .max = 2, .run = file },
    .{ .name = "filter", .min = 2, .max = 2, .run = filter },
    .{ .name = "filter-out", .min = 2, .max = 2, .run = filterOut },
    .{ .name = "findstring", .min = 2, .max = 2, .run = findstring },
    .{ .name = "firstword", .min = 0, .max = 1, .run = firstword },
    .{ .name = "flavor", .min = 0, .max = 1, .run = flavor },
    .{ .name = "foreach", .min = 3, .max = 3, .expands = false, .run = foreach },
    .{ .name = "if", .min = 2, .max = 3, .expands = false, .run = ifFn },
    .{ .name = "info", .min = 0, .max = 1, .run = info },
    .{ .name = "intcmp", .min = 2, .max = 5, .expands = false, .run = intcmp },
    .{ .name = "join", .min = 2, .max = 2, .run = join },
    .{ .name = "lastword", .min = 0, .max = 1, .run = lastword },
    .{ .name = "let", .min = 3, .max = 3, .expands = false, .run = let },
    .{ .name = "notdir", .min = 0, .max = 1, .run = notdir },
    .{ .name = "or", .min = 1, .max = 0, .expands = false, .run = orFn },
    .{ .name = "origin", .min = 0, .max = 1, .run = origin },
    .{ .name = "patsubst", .min = 3, .max = 3, .run = patsubst },
    .{ .name = "realpath", .min = 0, .max = 1, .run = realpath },
    .{ .name = "shell", .min = 0, .max = 1, .run = shell },
    .{ .name = "sort", .min = 0, .max = 1, .run = sort },
    .{ .name = "strip", .min = 0, .max = 1, .run = strip },
    .{ .name = "subst", .min = 3, .max = 3, .run = subst },
    .{ .name = "suffix", .min = 0, .max = 1, .run = suffix },
    .{ .name = "value", .min = 0, .max = 1, .run = value },
    .{ .name = "warning", .min = 0, .max = 1, .run = warning },
    .{ .name = "wildcard", .min = 0, .max = 1, .run = wildcard },
    .{ .name = "word", .min = 2, .max = 2, .run = word },
    .{ .name = "wordlist", .min = 3, .max = 3, .run = wordlist },
    .{ .name = "words", .min = 0, .max = 1, .run = words },
};

const by_name = map: {
    var kv: [table.len]struct { []const u8, *const Function } = undefined;
    for (&table, &kv) |*f, *e| e.* = .{ f.name, f };
    break :map std.StaticStringMap(*const Function).initComptime(kv);
};

/// The function whose name stands at the start of `s`, before a blank or the end.
pub fn find(s: []const u8) ?*const Function {
    var n: usize = 0;
    while (n < s.len and n < 11 and (std.ascii.isLower(s[n]) or s[n] == '-')) n += 1;
    if (n == 0 or (n < s.len and !text.isSpace(s[n]))) return null;
    return by_name.get(s[0..n]);
}

/// `s` holds the arguments, not yet expanded.
pub fn callText(m: *Make, out: *List, f: *const Function, s: []const u8, open: u8, close: u8) Error!void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(m.gpa);
    var made: usize = 0;
    defer if (f.expands) for (args.items[0..made]) |a| m.gpa.free(a);
    var from: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (i < s.len) {
            const b = s[i];
            if (b == open) depth += 1 else if (b == close) depth -|= 1;
            if (b != ',' or depth > 0 or (f.max > 0 and args.items.len + 1 >= f.max)) continue;
        }
        try args.append(m.gpa, s[from..i]);
        if (f.expands) {
            args.items[made] = try expand.alloc(m, s[from..i]);
            made += 1;
        }
        from = i + 1;
        if (i >= s.len) break;
    }
    try run(m, out, f, args.items);
}

fn run(m: *Make, out: *List, f: *const Function, args: Args) Error!void {
    if (args.len < f.min)
        return m.fatal(m.place(), "insufficient number of arguments ({d}) to function '{s}'", .{ args.len, f.name });
    return f.run(m, out, args);
}

fn eachWord(m: *Make, out: *List, s: []const u8, comptime part: fn ([]const u8) []const u8) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(s);
    while (it.next()) |w| {
        const p = part(w);
        if (p.len > 0 or part == text.filePart) try j.word(&.{p});
    }
}
fn dirOf(w: []const u8) []const u8 {
    const d = text.dirPart(w);
    return if (d.len == 0) "./" else d;
}
fn baseOf(w: []const u8) []const u8 {
    return w[0 .. w.len - text.suffixPart(w).len];
}
fn dir(m: *Make, out: *List, a: Args) Error!void {
    return eachWord(m, out, a[0], dirOf);
}
fn notdir(m: *Make, out: *List, a: Args) Error!void {
    return eachWord(m, out, a[0], text.filePart);
}
fn suffix(m: *Make, out: *List, a: Args) Error!void {
    return eachWord(m, out, a[0], text.suffixPart);
}
fn basename(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[0]);
    while (it.next()) |w| try j.word(&.{baseOf(w)});
}
fn addprefix(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[1]);
    while (it.next()) |w| try j.word(&.{ a[0], w });
}
fn addsuffix(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[1]);
    while (it.next()) |w| try j.word(&.{ w, a[0] });
}
fn join(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var x: Words = .init(a[0]);
    var y: Words = .init(a[1]);
    while (true) {
        const p = x.next();
        const q = y.next();
        if (p == null and q == null) return;
        try j.word(&.{ p orelse "", q orelse "" });
    }
}
fn strip(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[0]);
    while (it.next()) |w| try j.word(&.{w});
}
fn firstword(m: *Make, out: *List, a: Args) Error!void {
    var it: Words = .init(a[0]);
    if (it.next()) |w| try out.appendSlice(m.gpa, w);
}
fn lastword(m: *Make, out: *List, a: Args) Error!void {
    const s = text.trimRight(a[0]);
    var i = s.len;
    while (i > 0 and !text.isSpace(s[i - 1])) i -= 1;
    try out.appendSlice(m.gpa, s[i..]);
}
fn words(m: *Make, out: *List, a: Args) Error!void {
    var it: Words = .init(a[0]);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try out.print(m.gpa, "{d}", .{n});
}

fn number(m: *Make, s: []const u8, which: []const u8, name: []const u8) Error!usize {
    const t = text.trim(s);
    if (t.len == 0) return m.fatal(m.place(), "invalid {s} argument to '{s}' function: empty value", .{ which, name });
    for (t) |b| if (!std.ascii.isDigit(b))
        return m.fatal(m.place(), "invalid {s} argument to '{s}' function: '{s}'", .{ which, name, s });
    const n = std.fmt.parseInt(u63, t, 10) catch
        return m.fatal(m.place(), "invalid {s} argument to '{s}' function: '{s}' out of range", .{ which, name, s });
    return n;
}

fn word(m: *Make, out: *List, a: Args) Error!void {
    var n = try number(m, a[0], "first", "word");
    if (n == 0) return m.fatal(m.place(), "first argument to 'word' function must be greater than 0", .{});
    var it: Words = .init(a[1]);
    while (it.next()) |w| {
        n -= 1;
        if (n == 0) return out.appendSlice(m.gpa, w);
    }
}
fn wordlist(m: *Make, out: *List, a: Args) Error!void {
    const from = try number(m, a[0], "first", "wordlist");
    if (from == 0) return m.fatal(m.place(), "invalid first argument to 'wordlist' function: '{s}'", .{a[0]});
    const to = try number(m, a[1], "second", "wordlist");
    if (to < from) return;
    var it: Words = .init(a[2]);
    var i: usize = 1;
    while (i < from) : (i += 1) if (it.next() == null) return;
    const first = it.next() orelse return;
    var last = first;
    while (i < to) : (i += 1) last = it.next() orelse break;
    const start = @intFromPtr(first.ptr) - @intFromPtr(a[2].ptr);
    const end = @intFromPtr(last.ptr) - @intFromPtr(a[2].ptr) + last.len;
    try out.appendSlice(m.gpa, a[2][start..end]);
}

fn subst(m: *Make, out: *List, a: Args) Error!void {
    if (a[0].len == 0) {
        try out.appendSlice(m.gpa, a[2]);
        return out.appendSlice(m.gpa, a[1]);
    }
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, a[2], from, a[0])) |i| {
        try out.appendSlice(m.gpa, a[2][from..i]);
        try out.appendSlice(m.gpa, a[1]);
        from = i + a[0].len;
    }
    try out.appendSlice(m.gpa, a[2][from..]);
}
fn patsubst(m: *Make, out: *List, a: Args) Error!void {
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    try text.patsubst(m.gpa, tmp.allocator(), out, a[2], a[0], a[1]);
}
fn findstring(m: *Make, out: *List, a: Args) Error!void {
    if (std.mem.indexOf(u8, a[1], a[0]) != null) try out.appendSlice(m.gpa, a[0]);
}

fn filterBy(m: *Make, out: *List, a: Args, keep: bool) Error!void {
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var plain: std.StringHashMapUnmanaged(void) = .empty;
    var wild: std.ArrayList(text.Pattern) = .empty;
    var pi: Words = .init(a[0]);
    while (pi.next()) |w| {
        const p = try text.Pattern.parse(ta, w);
        if (p.wild) try wild.append(ta, p) else try plain.put(ta, p.prefix, {});
    }
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[1]);
    while (it.next()) |w| {
        const hit = plain.contains(w) or for (wild.items) |p| {
            if (p.match(w) != null) break true;
        } else false;
        if (hit == keep) try j.word(&.{w});
    }
}
fn filter(m: *Make, out: *List, a: Args) Error!void {
    return filterBy(m, out, a, true);
}
fn filterOut(m: *Make, out: *List, a: Args) Error!void {
    return filterBy(m, out, a, false);
}

fn sort(m: *Make, out: *List, a: Args) Error!void {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(m.gpa);
    var it: Words = .init(a[0]);
    while (it.next()) |w| try list.append(m.gpa, w);
    std.mem.sort([]const u8, list.items, {}, text.lessThan);
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    for (list.items, 0..) |w, i| if (i == 0 or !text.eql(w, list.items[i - 1])) try j.word(&.{w});
}

// ---- Conditions ----

fn ifFn(m: *Make, out: *List, a: Args) Error!void {
    const c = try expand.alloc(m, text.trim(a[0]));
    defer m.gpa.free(c);
    if (c.len > 0) return expand.into(m, out, a[1]);
    if (a.len > 2) return expand.into(m, out, a[2]);
}
fn orFn(m: *Make, out: *List, a: Args) Error!void {
    for (a) |x| {
        const v = try expand.alloc(m, text.trim(x));
        defer m.gpa.free(v);
        if (v.len > 0) return out.appendSlice(m.gpa, v);
    }
}
fn andFn(m: *Make, out: *List, a: Args) Error!void {
    for (a, 1..) |x, i| {
        const v = try expand.alloc(m, text.trim(x));
        defer m.gpa.free(v);
        if (v.len == 0) return;
        if (i == a.len) return out.appendSlice(m.gpa, v);
    }
}

const Integer = struct {
    negative: bool,
    /// Without leading zeros.
    digits: []const u8,

    fn parse(m: *Make, s: []const u8, which: []const u8) Error!Integer {
        var t = text.trim(s);
        if (t.len == 0) return m.fatal(m.place(), "non-numeric {s} argument to 'intcmp' function: empty value", .{which});
        const neg = t[0] == '-';
        if (neg or t[0] == '+') t = t[1..];
        for (t) |b| if (!std.ascii.isDigit(b)) return bad(m, s, which);
        if (t.len == 0) return bad(m, s, which);
        while (t.len > 0 and t[0] == '0') t = t[1..];
        return .{ .negative = neg and t.len > 0, .digits = t };
    }
    fn bad(m: *Make, s: []const u8, which: []const u8) Error {
        return m.fatal(m.place(), "non-numeric {s} argument to 'intcmp' function: '{s}'", .{ which, s });
    }
    fn order(x: Integer, y: Integer) std.math.Order {
        if (x.negative != y.negative) return if (x.negative) .lt else .gt;
        const o = if (x.digits.len != y.digits.len) std.math.order(x.digits.len, y.digits.len) else std.mem.order(u8, x.digits, y.digits);
        return if (x.negative) o.invert() else o;
    }
};
fn intcmp(m: *Make, out: *List, a: Args) Error!void {
    const l = try expand.alloc(m, a[0]);
    defer m.gpa.free(l);
    const r = try expand.alloc(m, a[1]);
    defer m.gpa.free(r);
    const x: Integer = try .parse(m, l, "first");
    const o = x.order(try .parse(m, r, "second"));
    if (a.len == 2) {
        if (o != .eq) return;
        if (x.digits.len == 0) return out.append(m.gpa, '0');
        if (x.negative) try out.append(m.gpa, '-');
        return out.appendSlice(m.gpa, x.digits);
    }
    const pick: usize = switch (o) {
        .lt => 2,
        .eq => 3,
        // Without a last argument, the one for "equal" is for "not less".
        .gt => if (a.len > 4) 4 else 3,
    };
    if (pick < a.len) try expand.into(m, out, a[pick]);
}

// ---- Variables ----

fn setAutomatic(m: *Make, s: *vars.Scope, name: []const u8, val: []const u8) Error!void {
    _ = try vars.define(m, &s.set, name, val, .automatic, false, .{});
}

fn foreach(m: *Make, out: *List, a: Args) Error!void {
    const name = try expand.alloc(m, a[0]);
    defer m.gpa.free(name);
    const list = try expand.alloc(m, a[1]);
    defer m.gpa.free(list);
    var s: vars.Scope = .{};
    vars.push(m, &s);
    defer vars.pop(m, &s);
    var it: Words = .init(list);
    var any = false;
    while (it.next()) |w| {
        if (any) try out.append(m.gpa, ' ');
        any = true;
        try setAutomatic(m, &s, text.trim(name), w);
        try expand.into(m, out, a[2]);
    }
}

fn let(m: *Make, out: *List, a: Args) Error!void {
    const names = try expand.alloc(m, a[0]);
    defer m.gpa.free(names);
    const list = try expand.alloc(m, a[1]);
    defer m.gpa.free(list);
    var s: vars.Scope = .{};
    vars.push(m, &s);
    defer vars.pop(m, &s);
    var ni: Words = .init(names);
    var it: Words = .init(list);
    var name = ni.next();
    while (name) |n| {
        name = ni.next();
        const v = if (name == null) it.rest() else it.next() orelse "";
        try setAutomatic(m, &s, n, v);
    }
    try expand.into(m, out, a[2]);
}

fn call(m: *Make, out: *List, a: Args) Error!void {
    const name = text.trim(a[0]);
    if (name.len == 0) return;
    if (by_name.get(name)) |f| return callBuiltin(m, out, f, a[1..]);
    const v = try vars.lookup(m, name) orelse return expand.undefinedName(m, name);
    if (v.value.items.len == 0 and !v.append) return;
    var s: vars.Scope = .{};
    vars.push(m, &s);
    defer vars.pop(m, &s);
    var buf: [20]u8 = undefined;
    for (a, 0..) |x, i| try setAutomatic(m, &s, text.decimal(&buf, i), if (i == 0) name else x);
    // The arguments of the call outside are not seen in this one.
    var i = a.len;
    while (i < m.call_args) : (i += 1) try setAutomatic(m, &s, text.decimal(&buf, i), "");
    const args = m.call_args;
    m.call_args = @max(args, a.len);
    defer m.call_args = args;
    const may = v.may_recurse;
    v.may_recurse = true;
    defer v.may_recurse = may;
    try expand.variable(m, out, v);
}
fn callBuiltin(m: *Make, out: *List, f: *const Function, args: Args) Error!void {
    if (f.max == 0 or args.len <= f.max) {
        if (args.len == 0 and f.min == 0) return run(m, out, f, &.{""});
        return run(m, out, f, args);
    }
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(m.gpa);
    try list.appendSlice(m.gpa, args[0 .. f.max - 1]);
    const last = try std.mem.join(m.gpa, ",", args[f.max - 1 ..]);
    defer m.gpa.free(last);
    try list.append(m.gpa, last);
    return run(m, out, f, list.items);
}

fn origin(m: *Make, out: *List, a: Args) Error!void {
    const v = try vars.lookup(m, a[0]);
    try out.appendSlice(m.gpa, if (v) |x| x.origin.name() else "undefined");
}
fn flavor(m: *Make, out: *List, a: Args) Error!void {
    const v = try vars.lookup(m, a[0]);
    try out.appendSlice(m.gpa, if (v) |x| (if (x.recursive) "recursive" else "simple") else "undefined");
}
fn value(m: *Make, out: *List, a: Args) Error!void {
    if (try vars.lookup(m, a[0])) |v| try out.appendSlice(m.gpa, v.value.items);
}
fn eval(m: *Make, out: *List, a: Args) Error!void {
    _ = out;
    try @import("read.zig").evalText(m, a[0], m.loc);
}

// ---- The world outside ----

fn info(m: *Make, out: *List, a: Args) Error!void {
    _ = out;
    try m.print("{s}\n", .{a[0]});
}
fn warning(m: *Make, out: *List, a: Args) Error!void {
    _ = out;
    m.warn(m.loc, "{s}", .{a[0]});
}
fn errorFn(m: *Make, out: *List, a: Args) Error!void {
    _ = out;
    return m.fatal(m.loc, "{s}", .{a[0]});
}
fn shell(m: *Make, out: *List, a: Args) Error!void {
    return @import("shell.zig").function(m, out, a[0], true);
}

fn wildcard(m: *Make, out: *List, a: Args) Error!void {
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    var it: Words = .init(a[0]);
    while (it.next()) |w| {
        var found: std.ArrayList([]const u8) = .empty;
        var tmp: std.heap.ArenaAllocator = .init(m.gpa);
        defer tmp.deinit();
        try dirs.glob(m, tmp.allocator(), w, &found, true);
        for (found.items) |f| try j.word(&.{f});
    }
}

/// Without `.`, `..` and doubled slashes. The path must begin with a slash.
fn normal(m: *Make, out: *List, s: []const u8) Error!void {
    const start = out.items.len;
    var it = std.mem.tokenizeScalar(u8, s, '/');
    while (it.next()) |p| {
        if (text.eql(p, ".")) continue;
        if (text.eql(p, "..")) {
            const i = std.mem.lastIndexOfScalar(u8, out.items[start..], '/') orelse continue;
            out.shrinkRetainingCapacity(start + i);
            continue;
        }
        try out.append(m.gpa, '/');
        try out.appendSlice(m.gpa, p);
    }
    if (out.items.len == start) try out.append(m.gpa, '/');
}
fn absolute(m: *Make, w: []const u8) Error![]u8 {
    return if (w[0] == '/') m.gpa.dupe(u8, w) else std.mem.concat(m.gpa, u8, &.{ m.cwd, "/", w });
}
fn abspath(m: *Make, out: *List, a: Args) Error!void {
    var it: Words = .init(a[0]);
    var any = false;
    while (it.next()) |w| {
        if (any) try out.append(m.gpa, ' ');
        any = true;
        const full = try absolute(m, w);
        defer m.gpa.free(full);
        try normal(m, out, full);
    }
}

fn realpath(m: *Make, out: *List, a: Args) Error!void {
    var it: Words = .init(a[0]);
    var j: Joiner = .{ .out = out, .gpa = m.gpa };
    while (it.next()) |w| {
        const full = try absolute(m, w);
        defer m.gpa.free(full);
        const r = try resolve(m, full) orelse continue;
        defer m.gpa.free(r);
        try j.word(&.{r});
    }
}
/// The path without symbolic links; null when there is no such file.
fn resolve(m: *Make, full: []const u8) Error!?[]u8 {
    var left: List = .empty;
    defer left.deinit(m.gpa);
    try left.appendSlice(m.gpa, full);
    var done: List = .empty;
    defer done.deinit(m.gpa);
    var links: usize = 0;
    while (true) {
        const s = std.mem.trimStart(u8, left.items, "/");
        if (s.len == 0) break;
        const n = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
        const part = s[0..n];
        const rest = left.items.len - s.len + n;
        if (text.eql(part, "..")) {
            done.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, done.items, '/') orelse 0);
        } else if (!text.eql(part, ".")) {
            const before = done.items.len;
            try done.append(m.gpa, '/');
            try done.appendSlice(m.gpa, part);
            const p = try m.path(done.items);
            defer m.gpa.free(p);
            const st = m.sys.stat(p, false) catch return null;
            if (st.kind == .link) {
                links += 1;
                if (links > 40) return null;
                var buf: [4096]u8 = undefined;
                const to = m.sys.readlink(p, &buf) catch return null;
                done.shrinkRetainingCapacity(if (to.len > 0 and to[0] == '/') 0 else before);
                const next = try std.mem.concat(m.gpa, u8, &.{ to, left.items[rest..] });
                defer m.gpa.free(next);
                left.clearRetainingCapacity();
                try left.appendSlice(m.gpa, next);
                continue;
            }
            if (rest < left.items.len and st.kind != .dir) return null;
        }
        std.mem.copyForwards(u8, left.items, left.items[rest..]);
        left.shrinkRetainingCapacity(left.items.len - rest);
    }
    if (done.items.len == 0) try done.append(m.gpa, '/');
    return try done.toOwnedSlice(m.gpa);
}

fn file(m: *Make, out: *List, a: Args) Error!void {
    var s = text.trim(a[0]);
    const Mode = enum { read, write, append };
    const mode: Mode = if (std.mem.startsWith(u8, s, ">>")) .append else if (std.mem.startsWith(u8, s, ">")) .write else if (std.mem.startsWith(u8, s, "<")) .read else return m.fatal(m.place(), "file: invalid file operation: {s}", .{s});
    s = text.trimLeft(s[if (mode == .append) 2 else 1..]);
    if (s.len == 0) return m.fatal(m.place(), "file: missing filename", .{});
    if (mode == .read and a.len > 1) return m.fatal(m.place(), "file: too many arguments", .{});
    const p = try m.path(s);
    defer m.gpa.free(p);
    m.listings.forget();
    const fd = m.sys.open(p, .{
        .read = mode == .read,
        .write = mode != .read,
        .create = mode != .read,
        .truncate = mode == .write,
        .append = mode == .append,
    }, 0o666) catch |e| {
        if (mode == .read and e == error.NoEnt) return;
        return m.fatal(m.place(), "open: {s}: {s}", .{ s, sysm.message(e) });
    };
    defer m.sys.close(fd);
    if (mode == .read) {
        const start = out.items.len;
        try readAll(m, out, fd, s);
        if (out.items.len > start and out.items[out.items.len - 1] == '\n') out.shrinkRetainingCapacity(out.items.len - 1);
        return;
    }
    if (a.len < 2) return;
    try writeFile(m, fd, a[1], s);
    if (a[1].len == 0 or a[1][a[1].len - 1] != '\n') try writeFile(m, fd, "\n", s);
}
fn writeFile(m: *Make, fd: sysm.Fd, bytes: []const u8, name: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = m.sys.write(fd, rest) catch |e| {
            if (e == error.Intr and sysm.pendingSignal() == 0) continue;
            return m.fatal(m.place(), "write: {s}: {s}", .{ name, sysm.message(e) });
        };
        rest = rest[n..];
    }
}

pub fn readAll(m: *Make, out: *List, fd: sysm.Fd, name: []const u8) Error!void {
    while (true) {
        try out.ensureUnusedCapacity(m.gpa, 4096);
        const room = out.unusedCapacitySlice();
        const n = m.sys.read(fd, room) catch |e| {
            if (e == error.Intr) {
                if (sysm.pendingSignal() != 0) return error.Signal;
                continue;
            }
            return m.fatal(m.place(), "read: {s}: {s}", .{ name, sysm.message(e) });
        };
        if (n == 0) return;
        out.items.len += n;
    }
}
