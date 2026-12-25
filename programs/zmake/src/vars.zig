//! Variables: where they come from, in which scope they are, and how they are set.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const expand = @import("expand.zig");
const Make = make.Make;
const Error = make.Error;
const Loc = make.Loc;
const List = text.List;

/// A definition replaces one of the same or a lower origin.
pub const Origin = enum(u8) {
    default,
    env,
    file,
    env_override,
    command,
    override,
    automatic,

    pub fn name(o: Origin) []const u8 {
        return switch (o) {
            .default => "default",
            .env => "environment",
            .file => "file",
            .env_override => "environment override",
            .command => "command line",
            .override => "override",
            .automatic => "automatic",
        };
    }
};

pub const Export = enum { unset, yes, no, if_set };

pub const Var = struct {
    name: []const u8,
    value: List = .empty,
    loc: Loc = .{},
    origin: Origin,
    recursive: bool,
    exported: Export = .unset,
    /// Of a target: its value goes behind that of the scope outside.
    append: bool = false,
    private: bool = false,
    expanding: bool = false,
    /// `$(call)` of a function that calls itself.
    may_recurse: bool = false,
};

pub const Set = std.StringArrayHashMapUnmanaged(*Var);

pub const Scope = struct {
    set: Set = .empty,
    next: ?*Scope = null,
    /// `next` belongs to another target, whose private variables do not count here.
    next_is_parent: bool = false,
};

pub fn lookupIn(set: *const Set, name: []const u8) ?*Var {
    return set.get(name);
}

pub fn lookup(m: *Make, name: []const u8) Error!?*Var {
    var scope: ?*Scope = m.scope;
    var parent = false;
    while (scope) |s| : (scope = s.next) {
        if (s.set.get(name)) |v| {
            if (!v.private or !parent) {
                if (s == &m.global and name.len == 10 and name[0] == '.' and text.eql(name, ".VARIABLES")) try listNames(m, v);
                return v;
            }
        }
        parent = parent or s.next_is_parent;
    }
    return null;
}

fn listNames(m: *Make, v: *Var) Error!void {
    var out: List = .empty;
    errdefer out.deinit(m.gpa);
    var j: text.Joiner = .{ .out = &out, .gpa = m.gpa };
    for (m.global.set.values()) |x| try j.word(&.{x.name});
    try m.bury(&v.value);
    v.value = out;
}

pub fn create(m: *Make, set: *Set, name: []const u8, origin: Origin, recursive: bool) Error!*Var {
    const v = try m.gpa.create(Var);
    errdefer m.gpa.destroy(v);
    const own = try m.gpa.dupe(u8, name);
    errdefer m.gpa.free(own);
    v.* = .{ .name = own, .origin = origin, .recursive = recursive };
    try set.put(m.gpa, own, v);
    return v;
}

pub fn setValue(m: *Make, v: *Var, value: []const u8) Error!void {
    var fresh: List = .empty;
    try fresh.appendSlice(m.gpa, value);
    try m.bury(&v.value);
    v.value = fresh;
}

/// Defines without regard to flavors: `value` is stored as it is.
pub fn define(m: *Make, set: *Set, name: []const u8, value: []const u8, origin: Origin, recursive: bool, loc: Loc) Error!*Var {
    if (set.get(name)) |v| {
        if (m.opt.env_overrides and v.origin == .env) v.origin = .env_override;
        if (@intFromEnum(origin) < @intFromEnum(v.origin)) return v;
        try setValue(m, v, value);
        v.origin = origin;
        v.recursive = recursive;
        v.append = false;
        v.loc = loc;
        return v;
    }
    const v = try create(m, set, name, origin, recursive);
    try v.value.appendSlice(m.gpa, value);
    v.loc = loc;
    return v;
}

pub fn defineGlobal(m: *Make, name: []const u8, value: []const u8, origin: Origin, recursive: bool) Error!*Var {
    return define(m, &m.global.set, name, value, origin, recursive, .{});
}

pub fn undefine(m: *Make, set: *Set, name: []const u8, origin: Origin) Error!void {
    const v = set.get(name) orelse return;
    if (m.opt.env_overrides and v.origin == .env) v.origin = .env_override;
    if (@intFromEnum(origin) < @intFromEnum(v.origin)) return;
    _ = set.swapRemove(name);
    try m.graves.append(m.gpa, .{ .variable = v });
}

pub fn free(m: *Make, v: *Var) void {
    v.value.deinit(m.gpa);
    m.gpa.free(v.name);
    m.gpa.destroy(v);
}

/// A scope for the length of one expansion.
pub fn push(m: *Make, s: *Scope) void {
    s.next = m.scope;
    m.scope = s;
}
pub fn pop(m: *Make, s: *Scope) void {
    m.scope = s.next.?;
    for (s.set.values()) |v| free(m, v);
    s.set.deinit(m.gpa);
}

pub const Op = enum { recursive, simple, posix_simple, append, conditional, shell };

pub const Assignment = struct {
    name: []const u8,
    value: []const u8,
    op: Op,
};

/// Reads `name = value` in any of its forms; null when the line is no assignment.
pub fn parseAssignment(line: []const u8) ?Assignment {
    const s = text.trimLeft(line);
    var i: usize = 0;
    var end: ?usize = null;
    while (i < s.len) {
        const b = s[i];
        if (b == '#') return null;
        if (b == '$') {
            i += 1;
            if (i == s.len) return null;
            const open = s[i];
            const close: u8 = switch (open) {
                '(' => ')',
                '{' => '}',
                else => {
                    i += 1;
                    if (end != null) return null;
                    continue;
                },
            };
            if (end != null) return null;
            var depth: usize = 0;
            while (i < s.len) : (i += 1) {
                if (s[i] == open) depth += 1 else if (s[i] == close) {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (i == s.len) return null;
            i += 1;
            continue;
        }
        if (text.isSpace(b)) {
            if (end == null) end = i;
            i += 1;
            continue;
        }
        const op: ?struct { Op, usize } = switch (b) {
            '=' => .{ .recursive, 1 },
            ':' => if (starts(s, i, ":=")) .{ .simple, 2 } else if (starts(s, i, "::=")) .{ .simple, 3 } else if (starts(s, i, ":::=")) .{ .posix_simple, 4 } else return null,
            '+' => if (starts(s, i, "+=")) .{ .append, 2 } else null,
            '?' => if (starts(s, i, "?=")) .{ .conditional, 2 } else null,
            '!' => if (starts(s, i, "!=")) .{ .shell, 2 } else null,
            else => null,
        };
        if (op) |o| return .{ .name = s[0 .. end orelse i], .value = text.trimLeft(s[i + o[1] ..]), .op = o[0] };
        // A second word before any operator.
        if (end != null) return null;
        i += 1;
    }
    return null;
}
fn starts(s: []const u8, i: usize, what: []const u8) bool {
    return std.mem.startsWith(u8, s[i..], what);
}

pub const Target = enum { global, target };

/// Carries out an assignment whose name is already expanded.
pub fn assign(m: *Make, set: *Set, name: []const u8, value: []const u8, op: Op, origin: Origin, kind: Target, loc: Loc) Error!*Var {
    var buf: List = .empty;
    defer buf.deinit(m.gpa);
    var val = value;
    var recursive = true;
    var append = false;
    switch (op) {
        .recursive => {},
        .simple => {
            try expand.into(m, &buf, value);
            val = buf.items;
            recursive = false;
        },
        .posix_simple => {
            var t: List = .empty;
            defer t.deinit(m.gpa);
            try expand.into(m, &t, value);
            for (t.items) |b| {
                if (b == '$') try buf.append(m.gpa, '$');
                try buf.append(m.gpa, b);
            }
            val = buf.items;
        },
        .shell => {
            var t: List = .empty;
            defer t.deinit(m.gpa);
            try expand.into(m, &t, value);
            try @import("shell.zig").function(m, &buf, t.items, false);
            val = buf.items;
        },
        .conditional => if (try lookup(m, name)) |v| return v,
        .append => append: {
            const old = if (kind == .target) lookupIn(set, name) else try lookup(m, name);
            const v = old orelse {
                append = kind == .target;
                break :append;
            };
            const own: Origin = if (m.opt.env_overrides and v.origin == .env) .env_override else v.origin;
            if (value.len > 0) v.origin = own;
            if (@intFromEnum(origin) < @intFromEnum(own)) {
                // Not used, but an error in it counts.
                if (!v.recursive) try expand.into(m, &buf, value);
                return v;
            }
            if (set == &m.global.set and text.eql(name, "MAKEFLAGS")) {
                // Behind the text would be behind its variables, so it goes among the options.
                try @import("options.zig").makeflagsAdded(m, value);
                return v;
            }
            var more = value;
            if (!v.recursive) {
                try expand.into(m, &buf, value);
                more = buf.items;
            }
            if (more.len == 0) return v;
            const room = v.value.items.len + more.len + 1;
            if (m.depth > 0 and v.value.capacity < room) {
                var bigger: List = try .initCapacity(m.gpa, room *| 2);
                try bigger.appendSlice(m.gpa, v.value.items);
                try m.bury(&v.value);
                v.value = bigger;
            }
            if (v.value.items.len > 0) try v.value.append(m.gpa, ' ');
            try v.value.appendSlice(m.gpa, more);
            v.origin = origin;
            v.loc = loc;
            try changed(m, set, name, v);
            return v;
        },
    }
    const v = try define(m, set, name, val, origin, recursive, loc);
    if (append) v.append = true;
    try changed(m, set, name, v);
    return v;
}

/// Some variables are read by make itself.
fn changed(m: *Make, set: *Set, name: []const u8, v: *Var) Error!void {
    if (set != &m.global.set) return;
    if (text.eql(name, ".RECIPEPREFIX")) {
        m.recipe_prefix = if (v.value.items.len == 0) '\t' else v.value.items[0];
    } else if (text.eql(name, "MAKEFLAGS")) {
        try @import("options.zig").makeflagsChanged(m);
    }
}

pub fn isExported(m: *Make, v: *const Var) bool {
    return switch (v.exported) {
        .yes => true,
        .no => false,
        .if_set => v.origin != .default,
        .unset => switch (v.origin) {
            .default, .automatic => false,
            .command, .env, .env_override => if (v.origin == .command) isPlainName(v.name) else true,
            else => m.export_all and isPlainName(v.name),
        },
    };
}

fn isPlainName(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |b| if (!std.ascii.isAlphanumeric(b) and b != '_') return false;
    return true;
}

pub const Environment = struct {
    arena: std.heap.ArenaAllocator,
    list: [:null]?[*:0]const u8 = undefined,

    pub fn deinit(e: *Environment) void {
        e.arena.deinit();
    }
};

/// The environment of a program that make starts from `scope`. `jobs`: it is a make, or may
/// be one, and gets its share of the job slots.
pub fn environment(m: *Make, scope: *Scope, jobs: bool) Error!Environment {
    var e: Environment = .{ .arena = .init(m.gpa) };
    errdefer e.arena.deinit();
    const a = e.arena.allocator();
    var seen: std.StringArrayHashMapUnmanaged(?*Var) = .empty;
    var s: ?*Scope = scope;
    var parent = false;
    while (s) |x| : (s = x.next) {
        for (x.set.values()) |v| {
            if (v.private and parent) continue;
            const g = try seen.getOrPut(a, v.name);
            if (!g.found_existing) {
                g.value_ptr.* = v;
                continue;
            }
            // `export` outside counts for a target's own value.
            const have = g.value_ptr.* orelse continue;
            if (have.exported == .unset and v.exported != .unset) have.exported = v.exported;
        }
        parent = parent or x.next_is_parent;
    }
    var out: std.ArrayList(?[*:0]const u8) = .empty;
    const old = m.scope;
    m.scope = scope;
    defer m.scope = old;
    var shell_done = false;
    for (seen.values()) |maybe| {
        const v = maybe.?;
        if (text.eql(v.name, "MAKELEVEL")) continue;
        if (text.eql(v.name, "SHELL") and v.exported != .yes) continue;
        if (!isExported(m, v)) continue;
        if (text.eql(v.name, "SHELL")) shell_done = true;
        var val: List = .empty;
        defer val.deinit(m.gpa);
        if ((v.recursive and v.origin != .env and v.origin != .env_override) or v.append or text.eql(v.name, "MAKEFLAGS")) {
            const loc = m.loc;
            defer m.loc = loc;
            if (v.loc.known() and m.env_depth == 0) m.loc = v.loc;
            try expand.variable(m, &val, v);
        } else try val.appendSlice(m.gpa, v.value.items);
        if (text.eql(v.name, "MAKEFLAGS") and !jobs) try @import("options.zig").withoutJobs(m, &val);
        try out.append(a, try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ v.name, val.items }, 0));
    }
    if (!shell_done) if (m.env_shell) |sh| try out.append(a, try std.fmt.allocPrintSentinel(a, "SHELL={s}", .{sh}, 0));
    try out.append(a, try std.fmt.allocPrintSentinel(a, "MAKELEVEL={d}", .{m.level + 1}, 0));
    e.list = try out.toOwnedSliceSentinel(a, null);
    return e;
}

pub fn valueOf(m: *Make, name: []const u8) Error![]u8 {
    var out: List = .empty;
    errdefer out.deinit(m.gpa);
    if (try lookup(m, name)) |v| try expand.variable(m, &out, v);
    return out.toOwnedSlice(m.gpa);
}

test parseAssignment {
    const t = std.testing;
    try t.expectEqual(null, parseAssignment("a b = c"));
    try t.expectEqual(null, parseAssignment("a: b=c"));
    const x = parseAssignment("$(a b) ::= c d ").?;
    try t.expectEqualStrings("$(a b)", x.name);
    try t.expectEqualStrings("c d ", x.value);
    try t.expectEqual(Op.simple, x.op);
    try t.expectEqual(Op.posix_simple, parseAssignment("a:::=b").?.op);
    try t.expectEqual(Op.append, parseAssignment("a+=b").?.op);
    try t.expectEqualStrings("a+", parseAssignment("a+ = b").?.name);
}
