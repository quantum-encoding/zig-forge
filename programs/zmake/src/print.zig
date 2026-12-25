//! `-p`: the variables, rules and files, in a form that is itself a makefile.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const Make = make.Make;
const Error = make.Error;

pub fn database(m: *Make) Error!void {
    try m.print("\n# Make data base\n\n# Variables\n\n", .{});
    for (m.global.set.values()) |v| try variable(m, "", v);
    if (m.pattern_vars.items.len > 0) {
        try m.print("# Pattern-specific Variable Values\n\n", .{});
        for (m.pattern_vars.items) |v| {
            const op = switch (v.op) {
                .simple => ":=",
                .append => "+=",
                .conditional => "?=",
                else => "=",
            };
            try m.print("{s}%{s} : {s} {s} {s}\n", .{ v.pattern.prefix, v.pattern.suffix, v.name, op, v.value });
        }
    }
    try m.print("\n# Implicit Rules\n", .{});
    for (m.rules.items) |r| {
        try m.print("\n", .{});
        for (r.targets, 0..) |t, i| try m.print("{s}{s}%{s}", .{ if (i > 0) " " else "", t.prefix, t.suffix });
        try m.print("{s}", .{if (r.terminal) "::" else ":"});
        var bar = false;
        for (r.deps) |d| {
            try m.print("{s} {s}", .{ if (d.order_only and !bar) " |" else "", d.name });
            bar = bar or d.order_only;
        }
        try m.print("\n", .{});
        if (r.cmds) |c| try recipe(m, c);
    }
    try m.print("\n# Files\n", .{});
    for (m.files.values()) |head| {
        if (head.renamed != null) continue;
        var f: ?*files.File = head;
        while (f) |x| : (f = x.next) try file(m, x);
    }
    try m.print("\n# Finished Make data base\n\n", .{});
}

fn variable(m: *Make, prefix: []const u8, v: *vars.Var) Error!void {
    const o = switch (v.origin) {
        .automatic => "automatic",
        .default => "default",
        .env => "environment",
        .file => "makefile",
        .env_override => "environment under -e",
        .command => "command line",
        .override => "'override' directive",
    };
    try m.print("# {s}", .{o});
    if (v.loc.known()) try m.print(" (from '{s}', line {d})", .{ v.loc.file, v.loc.line });
    try m.print("\n", .{});
    const s = v.value.items;
    if (v.recursive and std.mem.indexOfScalar(u8, s, '\n') != null)
        return m.print("{s}define {s}\n{s}\nendef\n", .{ prefix, v.name, s });
    try m.print("{s}{s} {s} ", .{ prefix, v.name, if (v.append) "+=" else if (v.recursive) "=" else ":=" });
    if (v.recursive) return m.print("{s}\n", .{s});
    // As it would have to be written.
    for (s) |b| try m.print("{s}{c}", .{ if (b == '$') "$" else "", b });
    try m.print("\n", .{});
}

fn recipe(m: *Make, c: *const files.Commands) Error!void {
    if (c.loc.line > 0) try m.print("#  recipe to execute (from '{s}', line {d}):\n", .{ c.loc.file, c.loc.line }) else try m.print("#  recipe to execute (built-in):\n", .{});
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, c.text, "\n"), '\n');
    while (it.next()) |l| try m.print("{c}{s}\n", .{ c.prefix, l });
}

fn file(m: *Make, f: *files.File) Error!void {
    try m.print("\n", .{});
    if (!f.is_target) try m.print("# Not a target:\n", .{});
    if (f.scope) |s| for (s.set.values()) |v| if (v.origin != .automatic) {
        var buf: text.List = .empty;
        defer buf.deinit(m.gpa);
        try buf.print(m.gpa, "{s}: ", .{f.name});
        try variable(m, buf.items, v);
    };
    try m.print("{s}:{s}", .{ f.name, if (f.isDouble()) ":" else "" });
    for (f.deps.items) |d| if (!d.order_only) try m.print(" {s}", .{d.name});
    var bar = false;
    for (f.deps.items) |d| if (d.order_only) {
        try m.print("{s}{s}", .{ if (bar) " " else " | ", d.name });
        bar = true;
    };
    try m.print("\n", .{});
    if (f.phony) try m.print("#  Phony target (prerequisite of .PHONY).\n", .{});
    if (f.precious) try m.print("#  Precious file (prerequisite of .PRECIOUS).\n", .{});
    if (f.stem) |s| try m.print("#  Implicit/static pattern stem: '{s}'\n", .{s});
    if (f.intermediate) try m.print("#  File is an intermediate prerequisite.\n", .{});
    for (f.also_make) |x| try m.print("#  Also makes: {s}\n", .{x.name});
    if (f.cmds) |c| try recipe(m, c);
}
