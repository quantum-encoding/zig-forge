//! `$` in text: references, substitution references and the call of functions.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const functions = @import("functions.zig");
const Make = make.Make;
const Error = make.Error;
const List = text.List;
const indexOf = std.mem.indexOfScalarPos;

/// Adds the expansion of `s` to `out`. `s` must not be in `out`.
pub fn into(m: *Make, out: *List, s: []const u8) Error!void {
    var i = indexOf(u8, s, 0, '$') orelse return out.appendSlice(m.gpa, s);
    try m.guard.check();
    try m.tick();
    m.depth += 1;
    defer {
        m.depth -= 1;
        if (m.depth == 0 and m.graves.items.len > 0) m.clearGraves();
    }
    var from: usize = 0;
    while (true) {
        try out.appendSlice(m.gpa, s[from..i]);
        if (i + 1 == s.len) return out.append(m.gpa, '$');
        const b = s[i + 1];
        from = i + 2;
        switch (b) {
            '$' => try out.append(m.gpa, '$'),
            '(', '{' => from = try reference(m, out, s, i + 1),
            else => if (!text.isSpace(b)) try named(m, out, s[i + 1 .. i + 2]),
        }
        i = indexOf(u8, s, from, '$') orelse return out.appendSlice(m.gpa, s[from..]);
    }
}

pub fn alloc(m: *Make, s: []const u8) Error![]u8 {
    var out: List = .empty;
    errdefer out.deinit(m.gpa);
    try into(m, &out, s);
    return out.toOwnedSlice(m.gpa);
}

/// Expand in the scope of a target.
pub fn allocIn(m: *Make, scope: *vars.Scope, s: []const u8) Error![]u8 {
    const old = m.scope;
    m.scope = scope;
    defer m.scope = old;
    return alloc(m, s);
}

/// The index of the closer that ends a text whose opener is before `i`.
pub fn closer(s: []const u8, start: usize, open: u8, close: u8) ?usize {
    var depth: usize = 0;
    for (s[start..], start..) |b, i| {
        if (b == open) depth += 1 else if (b == close) {
            if (depth == 0) return i;
            depth -= 1;
        }
    }
    return null;
}

/// `s[at]` is the opener. Returns the index behind the closer.
fn reference(m: *Make, out: *List, s: []const u8, at: usize) Error!usize {
    const open = s[at];
    const close: u8 = if (open == '(') ')' else '}';
    const start = at + 1;
    if (functions.find(s[start..])) |f| {
        const end = closer(s, start, open, close) orelse
            return m.fatal(m.place(), "unterminated call to function '{s}': missing '{c}'", .{ f.name, close });
        try functions.callText(m, out, f, text.trimLeft(s[start + f.name.len .. end]), open, close);
        return end + 1;
    }
    var end = indexOf(u8, s, start, close) orelse return m.fatal(m.place(), "unterminated variable reference", .{});
    if (indexOf(u8, s[0..end], start, '$') == null) {
        try referenceText(m, out, s[start..end]);
        return end + 1;
    }
    end = closer(s, start, open, close) orelse end;
    const inner = try alloc(m, s[start..end]);
    defer m.gpa.free(inner);
    try referenceText(m, out, inner);
    return end + 1;
}

/// `name` or `name:from=to`.
fn referenceText(m: *Make, out: *List, s: []const u8) Error!void {
    const colon = indexOf(u8, s, 0, ':') orelse return named(m, out, s);
    const eq = indexOf(u8, s, colon + 1, '=') orelse return named(m, out, s);
    var value: List = .empty;
    defer value.deinit(m.gpa);
    try named(m, &value, s[0..colon]);
    if (value.items.len == 0) return;
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var from = s[colon + 1 .. eq];
    var to = s[eq + 1 ..];
    if (!(try text.Pattern.parse(a, from)).wild) {
        from = try std.mem.concat(a, u8, &.{ "%", from });
        to = try std.mem.concat(a, u8, &.{ "%", to });
    }
    try text.patsubst(m.gpa, a, out, value.items, from, to);
}

fn named(m: *Make, out: *List, name: []const u8) Error!void {
    const v = try vars.lookup(m, name) orelse return undefinedName(m, name);
    if (v.value.items.len == 0 and !v.append) return;
    if (!v.recursive and !v.append) return out.appendSlice(m.gpa, v.value.items);
    try variable(m, out, v);
}

pub fn undefinedName(m: *Make, name: []const u8) void {
    if (!m.opt.warn_undefined) return;
    const quiet = [_][]const u8{ "MAKECMDGOALS", "MAKE_RESTARTS", "GNUMAKEFLAGS", "SUFFIXES", "MAKE_TERMOUT", "MAKE_TERMERR", "MAKEOVERRIDES", ".DEFAULT", "-*-command-variables-*-", "-*-eval-flags-*-", "VPATH", "GPATH", ".DEFAULT_GOAL", ".RECIPEPREFIX", ".SHELLSTATUS", ".LOADED", ".INCLUDE_DIRS", ".LIBPATTERNS" };
    for (quiet) |q| if (text.eql(q, name)) return;
    const loc: make.Loc = if (m.loc.line == 0) .{} else m.loc;
    m.warn(loc, "warning: undefined variable '{s}'", .{name});
}

/// Adds the value of a variable to `out`.
pub fn variable(m: *Make, out: *List, v: *vars.Var) Error!void {
    if (v.expanding and !v.may_recurse) {
        if (m.env_depth == 0)
            return m.fatal(if (v.loc.known()) v.loc else m.place(), "Recursive variable '{s}' references itself (eventually)", .{v.name});
        // `$(shell)` in the value of an exported variable: the program gets what make got.
        for (m.environ) |e| {
            const s = std.mem.span(e);
            if (s.len > v.name.len and s[v.name.len] == '=' and std.mem.startsWith(u8, s, v.name))
                return out.appendSlice(m.gpa, s[v.name.len + 1 ..]);
        }
        return;
    }
    const loc = m.var_loc;
    if (v.loc.known()) m.var_loc = v.loc;
    defer m.var_loc = loc;
    if (v.append) return appended(m, out, v);
    const was = v.expanding;
    v.expanding = true;
    defer v.expanding = was;
    if (v.recursive) try into(m, out, v.value.items) else try out.appendSlice(m.gpa, v.value.items);
}

/// The values of `+=` on targets and patterns, each behind that of the scope outside.
fn appended(m: *Make, out: *List, v: *vars.Var) Error!void {
    var chain: std.ArrayList(*vars.Var) = .empty;
    defer chain.deinit(m.gpa);
    var scope: ?*vars.Scope = m.scope;
    var parent = false;
    var found = false;
    while (scope) |s| : (scope = s.next) {
        if (s.set.get(v.name)) |x| {
            if (x == v) found = true;
            if (found and !(x.private and parent)) {
                try chain.append(m.gpa, x);
                if (!x.append) break;
            }
        }
        parent = parent or s.next_is_parent;
    }
    if (!found) try chain.append(m.gpa, v);
    var i = chain.items.len;
    var any = false;
    while (i > 0) {
        i -= 1;
        const x = chain.items[i];
        if (any and x.value.items.len > 0) try out.append(m.gpa, ' ');
        const before = out.items.len;
        const was = x.expanding;
        x.expanding = true;
        defer x.expanding = was;
        if (x.recursive) try into(m, out, x.value.items) else try out.appendSlice(m.gpa, x.value.items);
        if (out.items.len > before) any = true;
    }
}
