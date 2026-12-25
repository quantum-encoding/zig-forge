//! Records what a rule says, and the special targets.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const read = @import("read.zig");
const Make = make.Make;
const Error = make.Error;
const Loc = make.Loc;
const File = files.File;
const Dep = files.Dep;
const eql = text.eql;

pub const Parsed = struct {
    targets: []const []const u8,
    grouped: bool = false,
    double: bool = false,
    pattern: ?text.Pattern = null,
    deps: []const u8,
    /// Each line ends with a newline. null: there is none; empty lines are a recipe.
    recipe: ?[]const u8,
    recipe_loc: Loc = .{},
    loc: Loc = .{},
    prefix: u8 = '\t',
};

/// The words of a prerequisite list, with `|` and `.WAIT` made into marks.
fn parseDeps(m: *Make, a: std.mem.Allocator, s: []const u8) Error![]const files.RuleDep {
    const names = try read.parseNames(m, a, s, true);
    var out: std.ArrayList(files.RuleDep) = .empty;
    var wait = false;
    for (names) |n| {
        if (eql(n.name, ".WAIT")) {
            wait = true;
            continue;
        }
        try out.append(a, .{ .name = files.plain(n.name), .order_only = n.order_only, .wait = wait });
        wait = false;
    }
    return out.items;
}

/// With .SECONDEXPANSION, `%` becomes a reference that the second expansion resolves.
pub fn starForPercent(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: text.List = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const from = i;
        while (i < s.len and !text.isSpace(s[i])) i += 1;
        const w = s[from..i];
        const p: text.Pattern = try .parse(a, w);
        try out.appendSlice(a, p.prefix);
        if (p.wild) {
            try out.appendSlice(a, "$*");
            try out.appendSlice(a, p.suffix);
        }
        while (i < s.len and text.isSpace(s[i])) : (i += 1) try out.append(a, s[i]);
    }
    return out.items;
}

pub fn record(m: *Make, p: *const Parsed) Error!void {
    if (m.rules_closed) return m.fatal(p.loc, "prerequisites cannot be defined in recipes", .{});
    const a = m.arena();
    var cmds: ?*files.Commands = null;
    if (p.recipe) |r| {
        cmds = try a.create(files.Commands);
        cmds.?.* = .{ .text = try a.dupe(u8, r), .loc = p.recipe_loc, .prefix = p.prefix };
    } else if (p.grouped) return m.fatal(p.loc, "grouped targets must provide a recipe", .{});

    const first: text.Pattern = try .parse(a, p.targets[0]);
    const deps_text = try a.dupe(u8, p.deps);
    const second = m.second_expansion and std.mem.indexOfScalar(u8, deps_text, '$') != null;
    if (first.wild and p.pattern == null) return patternRule(m, p, cmds, deps_text, second);
    if (first.wild) return m.fatal(p.loc, "mixed implicit and static pattern rules", .{});

    const deps: []const files.RuleDep = if (second) &.{} else try parseDeps(m, a, deps_text);
    var group: std.ArrayList(*File) = .empty;
    for (p.targets) |name| {
        if (name.len > 0 and name[0] == '.') try special(m, name, p);
        if (name.len > 1 and name[0] != '.' and (try text.Pattern.parse(a, name)).wild and p.pattern == null)
            m.warn(p.loc, "*** mixed implicit and normal rules: deprecated syntax", .{});
        const plain = (try text.Pattern.parse(a, name));
        const target_name = if (plain.wild) name else plain.prefix;
        var stem: ?[]const u8 = null;
        if (p.pattern) |pat| {
            stem = pat.match(files.plain(target_name));
            if (stem == null) m.warn(p.loc, "target '{s}' doesn't match the target pattern", .{target_name});
        }
        var f = try files.enter(m, target_name);
        if (!p.double) {
            if (f.isDouble()) return m.fatal(p.loc, "target file '{s}' has both : and :: entries", .{f.name});
            if (cmds != null and cmds == f.cmds) {
                m.warn(p.loc, "target '{s}' given more than once in the same rule", .{f.name});
            } else if (cmds != null and f.cmds != null and f.is_target) {
                m.warn(cmds.?.loc, "warning: overriding recipe for target '{s}'", .{f.name});
                m.warn(f.cmds.?.loc, "warning: ignoring old recipe for target '{s}'", .{f.name});
            }
            // `.DEFAULT:` with nothing takes the recipe away.
            if (cmds == null and deps_text.len == 0 and eql(name, ".DEFAULT")) {
                f.cmds = null;
                continue;
            }
            if (cmds != null) f.cmds = cmds;
            if (deps_text.len == 0 and eql(name, ".SUFFIXES")) f.deps = .empty;
        } else {
            if (f.is_target and !f.isDouble()) return m.fatal(p.loc, "target file '{s}' has both : and :: entries", .{f.name});
            f = try files.enterDouble(m, f);
            f.cmds = cmds;
        }
        f.explicit = true;
        f.is_target = true;
        if (p.grouped) try group.append(a, f);
        if (p.pattern != null) f.stem = try a.dupe(u8, stem orelse target_name);

        var own: std.ArrayList(Dep) = .empty;
        if (p.pattern != null and stem == null) {
            // It does not match, so the rule's prerequisites are not its.
        } else if (second) {
            f.second = true;
            const s = if (p.pattern != null) try starForPercent(a, deps_text) else deps_text;
            try own.append(a, .{ .name = s, .second = true, .stem = f.stem });
        } else for (deps) |d| {
            var n = d.name;
            if (p.pattern != null) {
                const dp: text.Pattern = try .parse(a, n);
                n = if (dp.wild) try std.mem.concat(a, u8, &.{ dp.prefix, stem.?, dp.suffix }) else dp.prefix;
                if (n.len == 0) continue;
            }
            const df = try files.enterMentioned(m, n);
            try own.append(a, .{ .name = df.name, .file = df, .order_only = d.order_only, .wait = d.wait, .explicit = true });
        }
        if (own.items.len > 0) {
            // The prerequisites of the rule with the recipe come first, for `$<`.
            if (cmds != null and f.deps.items.len > 0) try f.deps.insertSlice(a, 0, own.items) else try f.deps.appendSlice(a, own.items);
        }
    }
    if (p.grouped) for (group.items) |f| {
        if (f.grouped) m.warn(if (cmds) |c| c.loc else p.loc, "warning: overriding group membership for target '{s}'", .{f.name});
        var others: std.ArrayList(*File) = .empty;
        for (group.items) |x| if (x != f) try others.append(a, x);
        f.also_make = others.items;
        f.grouped = true;
    };
}

fn patternRule(m: *Make, p: *const Parsed, cmds: ?*files.Commands, deps_text: []const u8, second: bool) Error!void {
    const a = m.arena();
    const targets = try a.alloc(text.Pattern, p.targets.len);
    for (p.targets, targets) |n, *t| {
        t.* = try .parse(a, try a.dupe(u8, files.plain(n)));
        if (!t.wild) return m.fatal(p.loc, "mixed implicit and normal rules", .{});
    }
    const r = try a.create(files.Rule);
    const deps = if (second) blk: {
        const d = try a.alloc(files.RuleDep, 1);
        d[0] = .{ .name = deps_text };
        break :blk d;
    } else try parseDeps(m, a, deps_text);
    r.* = .{ .targets = targets, .deps = deps, .cmds = cmds, .terminal = p.double, .second = second, .loc = p.loc };
    try addRule(m, r, true);
}

/// A rule for one pattern goes when the new one has that pattern and the same prerequisites,
/// or keeps the new one out if not `replace`. Rules for several patterns always stay.
pub fn addRule(m: *Make, r: *files.Rule, replace: bool) Error!void {
    for (r.targets) |t| {
        const old = m.rule_index.get(try ruleKey(m, t, r.deps)) orelse continue;
        if (!replace) return;
        for (m.rules.items, 0..) |x, i| if (x == old) {
            _ = m.rules.orderedRemove(i);
            break;
        };
    }
    if (r.targets.len == 1) try m.rule_index.put(m.gpa, try ruleKey(m, r.targets[0], r.deps), r);
    try m.rules.append(m.gpa, r);
}
fn ruleKey(m: *Make, t: text.Pattern, deps: []const files.RuleDep) Error![]const u8 {
    var out: text.List = .empty;
    const a = m.arena();
    try out.print(a, "{s}%{s}\x00", .{ t.prefix, t.suffix });
    for (deps) |d| try out.print(a, "{s}\n", .{d.name});
    return out.items;
}

/// Known as soon as the rule is read, for the next line may ask for it.
pub fn defaultGoal(m: *Make, target: []const u8) Error!void {
    const name = files.plain(target);
    const v = m.global.set.get(".DEFAULT_GOAL") orelse return;
    if (v.value.items.len > 0) return;
    if (name.len > 0 and name[0] == '.' and std.mem.indexOfScalar(u8, name, '/') == null) return;
    if (files.lookup(m, ".SUFFIXES")) |s| for (s.deps.items) |d| {
        if (d.name.len > 0 and d.name[0] != '.' and eql(d.name, name)) return;
        if (std.mem.startsWith(u8, name, d.name)) for (s.deps.items) |e|
            if (eql(name[d.name.len..], e.name)) return;
    };
    try vars.setValue(m, v, name);
    v.origin = .file;
    v.recursive = false;
}

/// Special targets that count from where they stand.
fn special(m: *Make, name: []const u8, p: *const Parsed) Error!void {
    if (eql(name, ".POSIX")) {
        try posix(m);
    } else if (eql(name, ".SECONDEXPANSION")) {
        m.second_expansion = true;
    } else if (eql(name, ".ONESHELL")) {
        m.one_shell = true;
    } else if (eql(name, ".WAIT")) {
        if (p.deps.len > 0) m.warn(p.loc, ".WAIT should not have prerequisites", .{});
        if (p.recipe != null) m.warn(p.recipe_loc, ".WAIT should not have commands", .{});
    }
}
pub fn posix(m: *Make) Error!void {
    if (m.posix) return;
    m.posix = true;
    for ([_][2][]const u8{ .{ ".SHELLFLAGS", "-ec" }, .{ "CC", "c99" }, .{ "CFLAGS", "-O1" }, .{ "FC", "fort77" }, .{ "FFLAGS", "-O1" }, .{ "SCCSGETFLAGS", "-s" }, .{ "ARFLAGS", "-rv" } }) |d|
        _ = try vars.defineGlobal(m, d[0], d[1], .default, false);
}

fn depsOf(m: *Make, name: []const u8) ?struct { file: *File, deps: []Dep } {
    const f = files.lookup(m, name) orelse return null;
    if (!f.is_target) return null;
    return .{ .file = f, .deps = f.deps.items };
}

/// The special targets that count when all makefiles are read.
pub fn finish(m: *Make) Error!void {
    m.rules_closed = true;
    // Second expansion may name further files, so those of special targets are done here.
    for ([_][]const u8{ ".PRECIOUS", ".PHONY", ".LOW_RESOLUTION_TIME", ".INTERMEDIATE", ".SECONDARY", ".NOTINTERMEDIATE", ".IGNORE", ".SILENT", ".NOTPARALLEL", ".SUFFIXES" }) |n|
        if (depsOf(m, n)) |x| try @import("update.zig").expandDeps(m, x.file);
    if (depsOf(m, ".PRECIOUS")) |x| for (x.deps) |*d| each(d.target(), "precious");
    if (depsOf(m, ".LOW_RESOLUTION_TIME")) |x| for (x.deps) |*d| each(d.target(), "low_resolution");
    if (depsOf(m, ".PHONY")) |x| for (x.deps) |*d| {
        var f: ?*File = d.target();
        while (f) |t| : (f = t.next) {
            t.phony = true;
            t.is_target = true;
            t.mtime = files.Time.missing;
            t.mtime_before = files.Time.missing;
        }
    };
    if (depsOf(m, ".NOTINTERMEDIATE")) |x| {
        for (x.deps) |*d| each(d.target(), "not_intermediate");
        if (x.deps.len == 0) m.no_intermediates = true;
    }
    if (depsOf(m, ".INTERMEDIATE")) |x| for (x.deps) |*d| {
        const f = d.target();
        if (f.not_intermediate) return m.fatal(.{}, "{s} cannot be both .NOTINTERMEDIATE and .INTERMEDIATE", .{f.name});
        each(f, "intermediate");
    };
    if (depsOf(m, ".SECONDARY")) |x| {
        for (x.deps) |*d| {
            const f = d.target();
            if (f.not_intermediate) return m.fatal(.{}, "{s} cannot be both .NOTINTERMEDIATE and .SECONDARY", .{f.name});
            each(f, "intermediate");
            each(f, "secondary");
        }
        if (x.deps.len == 0) {
            if (m.no_intermediates) return m.fatal(.{}, ".NOTINTERMEDIATE and .SECONDARY are mutually exclusive", .{});
            m.all_secondary = true;
            for (m.files.values()) |f| if (!f.not_intermediate) {
                f.intermediate = true;
                f.secondary = true;
            };
        }
    }
    if (depsOf(m, ".EXPORT_ALL_VARIABLES") != null) m.export_all = true;
    if (depsOf(m, ".IGNORE")) |x| {
        for (x.deps) |*d| each(d.target(), "ignore_errors");
        if (x.deps.len == 0) m.ignore_all = true;
    }
    if (depsOf(m, ".SILENT")) |x| {
        for (x.deps) |*d| each(d.target(), "silent");
        if (x.deps.len == 0) m.silent_all = true;
    }
    if (depsOf(m, ".NOTPARALLEL")) |x| {
        for (x.deps) |*d| each(d.target(), "not_parallel");
        if (x.deps.len == 0) m.not_parallel = true;
    }
    if (depsOf(m, ".DELETE_ON_ERROR") != null) m.delete_on_error = true;
    m.default_file = files.lookup(m, ".DEFAULT");
}

fn each(f: *File, comptime field: []const u8) void {
    var x: ?*File = f;
    while (x) |t| : (x = t.next) @field(t, field) = true;
}

/// Makes pattern rules of the suffix rules: `.c.o` is `%.o: %.c`.
pub fn convertSuffixes(m: *Make) Error!void {
    const a = m.arena();
    const s = files.lookup(m, ".SUFFIXES") orelse return;
    for (s.deps.items) |d| {
        // Says that files with a known suffix are not made by rules for any name.
        try converted(m, .{ .prefix = "", .suffix = d.name, .wild = true }, null, null);
        if (try suffixRule(m, d.name)) |c| try converted(m, .{ .prefix = "", .wild = true }, d.name, c);
        for (s.deps.items) |e| {
            const n = try std.mem.concat(a, u8, &.{ d.name, e.name });
            const c = try suffixRule(m, n) orelse continue;
            if (eql(e.name, ".a")) try converted(m, .{ .prefix = "(", .suffix = ".o)", .wild = true }, d.name, c);
            try converted(m, .{ .prefix = "", .suffix = e.name, .wild = true }, d.name, c);
        }
    }
}
fn suffixRule(m: *Make, name: []const u8) Error!?*files.Commands {
    const f = files.lookup(m, name) orelse return null;
    const c = f.cmds orelse return null;
    if (f.deps.items.len > 0) {
        if (m.posix) return null;
        if (name[0] == '.') m.warn(c.loc, "warning: ignoring prerequisites on suffix rule definition", .{});
    }
    return c;
}
fn converted(m: *Make, target: text.Pattern, source: ?[]const u8, cmds: ?*files.Commands) Error!void {
    const a = m.arena();
    const t = try a.alloc(text.Pattern, 1);
    t[0] = target;
    var deps: []files.RuleDep = &.{};
    if (source) |s| {
        deps = try a.alloc(files.RuleDep, 1);
        deps[0] = .{ .name = try std.mem.concat(a, u8, &.{ "%", s }) };
    }
    const r = try a.create(files.Rule);
    r.* = .{ .targets = t, .deps = deps, .cmds = cmds, .terminal = false, .builtin = cmds != null and eql(cmds.?.loc.file, Loc.builtin.file) };
    try addRule(m, r, false);
}
