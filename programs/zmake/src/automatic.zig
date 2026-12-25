//! `$@`, `$<` and the others.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const archive = @import("archive.zig");
const Make = make.Make;
const Error = make.Error;
const File = files.File;

/// `$(@D)` and so on, once.
pub fn defineParts(m: *Make) Error!void {
    inline for ("@%*<^+?") |c| {
        const n = [1]u8{c};
        _ = try vars.defineGlobal(m, n ++ "D", "$(patsubst %/,%,$(dir $" ++ n ++ "))", .automatic, true);
        _ = try vars.defineGlobal(m, n ++ "F", "$(notdir $" ++ n ++ ")", .automatic, true);
    }
}

fn set(m: *Make, scope: *vars.Scope, name: []const u8, value: []const u8) Error!void {
    if (scope.set.get(name)) |v| {
        if (v.origin == .automatic and !v.recursive and text.eql(v.value.items, value)) return;
    }
    _ = try vars.define(m, &scope.set, name, value, .automatic, false, .{});
}

/// Sets the automatic variables from the prerequisites that are known.
pub fn define(m: *Make, f: *File, scope: *vars.Scope, given_stem: ?[]const u8) Error!void {
    var at: []const u8 = f.name;
    var member: []const u8 = "";
    if (archive.split(f.name)) |x| {
        at = x.archive;
        member = x.member;
    }
    const stem = given_stem orelse stem: {
        // An explicit rule: what is before a known suffix.
        const name = if (member.len > 0) member else f.name;
        if (files.lookup(m, ".SUFFIXES")) |s| for (s.deps.items) |d| {
            if (d.name.len < name.len and std.mem.endsWith(u8, name, d.name)) break :stem name[0 .. name.len - d.name.len];
        };
        break :stem "";
    };
    try set(m, scope, "@", at);
    try set(m, scope, "%", member);
    try set(m, scope, "*", stem);

    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var all: text.List = .empty;
    var once: text.List = .empty;
    var newer: text.List = .empty;
    var orders: text.List = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var jall: text.Joiner = .{ .out = &all, .gpa = a };
    var jonce: text.Joiner = .{ .out = &once, .gpa = a };
    var jnew: text.Joiner = .{ .out = &newer, .gpa = a };
    var jord: text.Joiner = .{ .out = &orders, .gpa = a };
    var first: ?[]const u8 = null;
    const deps = f.deps.items;
    for (deps) |*d| {
        if (d.dropped or d.hidden or d.second or d.order_only) continue;
        const n = nameOf(d);
        if (first == null) first = d.target().name;
        try jall.word(&.{n});
        if ((try seen.getOrPut(a, n)).found_existing) continue;
        try jonce.word(&.{n});
        if (d.changed or m.opt.always_make) try jnew.word(&.{n});
    }
    for (deps) |*d| {
        if (d.dropped or d.hidden or d.second or !d.order_only) continue;
        const n = nameOf(d);
        if ((try seen.getOrPut(a, n)).found_existing) continue;
        try jord.word(&.{n});
    }
    var less = first orelse "";
    if (f.by_default) less = at;
    if (first != null) if (archive.split(less)) |x| {
        less = x.member;
    };
    try set(m, scope, "<", less);
    try set(m, scope, "^", once.items);
    try set(m, scope, "+", all.items);
    try set(m, scope, "?", newer.items);
    try set(m, scope, "|", orders.items);
}

fn nameOf(d: *files.Dep) []const u8 {
    const n = d.target().name;
    return if (archive.split(n)) |x| x.member else n;
}
