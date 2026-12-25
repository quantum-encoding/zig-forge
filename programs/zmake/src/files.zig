//! Targets, prerequisites and rules.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const Make = make.Make;
const Error = make.Error;
const Loc = make.Loc;

pub const Line = struct {
    text: []const u8,
    /// Lines after the first of the recipe.
    offset: usize,
    /// Prefixes in the makefile, before expansion.
    recursive: bool,
    silent: bool,
    ignore: bool,
};

pub const Commands = struct {
    text: []const u8,
    loc: Loc,
    prefix: u8 = '\t',
    lines: ?[]Line = null,
    any_recursive: bool = false,
};

pub const Dep = struct {
    name: []const u8,
    file: ?*File = null,
    order_only: bool = false,
    changed: bool = false,
    /// It closed a circle.
    dropped: bool = false,
    /// A `.WAIT` stands before it.
    wait: bool = false,
    explicit: bool = false,
    /// Not in automatic variables: from .EXTRA_PREREQS.
    hidden: bool = false,
    /// Still to be expanded a second time; the name is then a list of names.
    second: bool = false,
    /// Of a static pattern rule, for the second expansion.
    stem: ?[]const u8 = null,

    pub fn target(d: *Dep) *File {
        d.file = actual(d.file.?);
        return d.file.?;
    }
};

pub const State = enum { idle, waiting, running, finished };
pub const Result = enum(u2) { none, success, question, failed };

pub const Time = struct {
    pub const unknown = std.math.minInt(i64);
    pub const missing = unknown + 1;
    pub const old = unknown + 2;
    pub const new = std.math.maxInt(i64);
};

pub const File = struct {
    /// Where it is now; differs from `name` when a vpath search found it.
    found: []const u8,
    name: []const u8,
    deps: std.ArrayList(Dep) = .empty,
    cmds: ?*Commands = null,
    stem: ?[]const u8 = null,
    also_make: []*File = &.{},
    /// A rule with `&:` names it.
    grouped: bool = false,
    /// Double-colon rules of one target, in order. The first is the one in the table.
    next: ?*File = null,
    first: ?*File = null,
    renamed: ?*File = null,
    scope: ?*vars.Scope = null,
    parent: ?*File = null,
    mtime: i64 = Time.unknown,
    mtime_before: i64 = Time.unknown,
    considered: u32 = 0,
    state: State = .idle,
    result: Result = .none,
    is_target: bool = false,
    /// Named on the command line.
    cmd_target: bool = false,
    /// Mentioned in a makefile, as a target or a prerequisite.
    explicit: bool = false,
    builtin: bool = false,
    phony: bool = false,
    precious: bool = false,
    intermediate: bool = false,
    secondary: bool = false,
    not_intermediate: bool = false,
    low_resolution: bool = false,
    not_parallel: bool = false,
    ignore_errors: bool = false,
    silent: bool = false,
    tried_implicit: bool = false,
    updating: bool = false,
    updated: bool = false,
    /// It may be missing: from `-include`.
    optional: bool = false,
    /// It failed without a message, because it was optional.
    unreported: bool = false,
    no_vpath: bool = false,
    pattern_vars_done: bool = false,
    second: bool = false,
    shuffled: bool = false,
    extra_added: bool = false,
    /// The recipe is that of .DEFAULT.
    by_default: bool = false,
    /// `also_make` comes from a pattern rule.
    peers_by_pattern: bool = false,
    /// Lines of the recipe were passed over, for -n, -q or -t.
    pretended: bool = false,

    pub fn isDouble(f: *const File) bool {
        return f.first != null;
    }
};

pub const Table = std.StringArrayHashMapUnmanaged(*File);

pub const Goal = struct {
    file: *File,
    optional: bool = false,
    loc: Loc = .{},
    /// Why it could not be read.
    failure: ?anyerror = null,
    changed: bool = false,
    /// Its time when it was read.
    before: i64 = Time.missing,
};

pub const PatternVar = struct {
    pattern: text.Pattern,
    name: []const u8,
    value: []const u8,
    op: vars.Op,
    origin: vars.Origin,
    loc: Loc,
    exported: vars.Export,
    private: bool,
};

pub const RuleDep = struct {
    name: []const u8,
    order_only: bool = false,
    wait: bool = false,
};

pub const Rule = struct {
    targets: []const text.Pattern,
    deps: []const RuleDep,
    cmds: ?*Commands,
    terminal: bool,
    second: bool = false,
    builtin: bool = false,
    in_use: bool = false,
    loc: Loc = .{},

    pub fn same(a: *const Rule, b: *const Rule) bool {
        if (a.targets.len != b.targets.len) return false;
        for (a.targets, b.targets) |x, y|
            if (!text.eql(x.prefix, y.prefix) or !text.eql(x.suffix, y.suffix)) return false;
        return sameDeps(a, b);
    }
    pub fn sameDeps(a: *const Rule, b: *const Rule) bool {
        if (a.deps.len != b.deps.len) return false;
        for (a.deps, b.deps) |x, y| if (!text.eql(x.name, y.name)) return false;
        return true;
    }
};

pub fn actual(f: *File) *File {
    var x = f;
    while (x.renamed) |r| x = r;
    return x;
}

/// `./` in front says nothing, and `a` and `./a` are one file.
pub fn plain(name: []const u8) []const u8 {
    var s = name;
    while (s.len > 1 and s[0] == '.' and s[1] == '/') {
        var i: usize = 1;
        while (i < s.len and s[i] == '/') i += 1;
        if (i == s.len) return "./";
        s = s[i..];
    }
    return s;
}

pub fn lookup(m: *Make, name: []const u8) ?*File {
    const f = m.files.get(plain(name)) orelse return null;
    return f;
}

pub fn enter(m: *Make, name: []const u8) Error!*File {
    if (lookup(m, name)) |f| return actual(f);
    const a = m.arena();
    const own = try a.dupe(u8, plain(name));
    const f = try a.create(File);
    f.* = .{ .name = own, .found = own };
    try m.files.put(m.gpa, own, f);
    return f;
}

/// One more double-colon rule for the target.
pub fn enterDouble(m: *Make, head: *File) Error!*File {
    if (head.first == null) {
        head.first = head;
        return head;
    }
    const f = try m.arena().create(File);
    f.* = .{ .name = head.name, .found = head.found, .first = head, .is_target = true, .phony = head.phony, .precious = head.precious };
    var last = head;
    while (last.next) |n| last = n;
    last.next = f;
    return f;
}

pub fn enterMentioned(m: *Make, name: []const u8) Error!*File {
    const f = try enter(m, name);
    f.explicit = true;
    return f;
}

/// The search found the file under another name, `to`. Rules and prerequisites of both
/// names come together.
pub fn rename(m: *Make, from: *File, to: []const u8) Error!void {
    if (text.eql(from.found, to)) return;
    const own = try m.arena().dupe(u8, to);
    if (m.files.get(plain(from.found)) == from) _ = m.files.swapRemove(plain(from.found));
    from.found = own;
    const other = m.files.get(plain(own)) orelse {
        try m.files.put(m.gpa, plain(own), from);
        var f: ?*File = from.next;
        while (f) |x| : (f = x.next) x.found = own;
        return;
    };
    const into = actual(other);
    if (into == from) return;
    if (!into.explicit and !into.is_target) {
        // Known only from an option: the search has the last word on how it is written.
        into.name = own;
        into.found = own;
    }
    if (from.cmds) |c| {
        if (into.cmds == null) into.cmds = c else if (into.cmds != c) {
            if (c.loc.known())
                m.warn(c.loc, "Recipe was specified for file '{s}' at {s}:{d},", .{ from.name, c.loc.file, c.loc.line })
            else
                m.warn(c.loc, "Recipe for file '{s}' was found by implicit rule search,", .{from.name});
            m.warn(c.loc, "but '{s}' is now considered the same file as '{s}'.", .{ from.name, own });
            m.warn(c.loc, "Recipe for '{s}' will be ignored in favor of the one for '{s}'.", .{ from.name, own });
        }
    }
    try into.deps.appendSlice(m.arena(), from.deps.items);
    from.deps = .empty;
    if (into.scope == null) into.scope = from.scope else if (from.scope) |s| {
        for (s.set.values()) |v| if (into.scope.?.set.get(v.name) == null) {
            const n = try vars.create(m, &into.scope.?.set, v.name, v.origin, v.recursive);
            try n.value.appendSlice(m.gpa, v.value.items);
            n.append = v.append;
            n.exported = v.exported;
            n.private = v.private;
        };
    }
    if (into.isDouble() and from.is_target and !from.isDouble())
        return m.fatal(.{}, "can't rename single-colon '{s}' to double-colon '{s}'", .{ from.name, own });
    if (from.mtime > into.mtime) into.mtime = from.mtime;
    into.mtime_before = from.mtime_before;
    inline for (.{ "is_target", "cmd_target", "explicit", "phony", "precious", "secondary", "not_intermediate", "tried_implicit", "updating", "updated", "ignore_errors", "silent", "second" }) |n|
        @field(into, n) = @field(into, n) or @field(from, n);
    from.renamed = into;
}

/// The scope of the target's own variables, made when there is none.
pub fn scopeOf(m: *Make, f: *File) Error!*vars.Scope {
    if (f.first) |head| if (head != f) {
        const outer = try scopeOf(m, head);
        if (f.scope == null) {
            f.scope = try m.arena().create(vars.Scope);
            f.scope.?.* = .{ .next = outer };
        }
        return f.scope.?;
    };
    if (f.scope == null) {
        f.scope = try m.arena().create(vars.Scope);
        f.scope.?.* = .{ .next = &m.global, .next_is_parent = true };
    }
    return f.scope.?;
}

/// Connects the scope to those of the pattern-specific variables and of the target that
/// this one is made for.
pub fn linkScope(m: *Make, f: *File) Error!*vars.Scope {
    if (f.first) |head| if (head != f) {
        _ = try linkScope(m, head);
        return scopeOf(m, f);
    };
    const s = try scopeOf(m, f);
    if (!f.pattern_vars_done and m.reader == null) {
        f.pattern_vars_done = true;
        try addPatternVars(m, f, s);
    }
    var last = s;
    while (last.next) |n| {
        if (last.next_is_parent) break;
        last = n;
    }
    if (f.parent) |p| {
        const outer = try linkScope(m, p);
        last.next = outer;
        last.next_is_parent = true;
    } else {
        last.next = &m.global;
        last.next_is_parent = true;
    }
    return s;
}

/// Shorter stems are more specific and count more; among equals, the later definition.
fn addPatternVars(m: *Make, f: *File, own: *vars.Scope) Error!void {
    if (m.pattern_vars.items.len == 0) return;
    const Hit = struct { stem: usize, v: *const PatternVar };
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(m.gpa);
    for (m.pattern_vars.items) |*v| {
        const stem = v.pattern.match(f.name) orelse continue;
        try hits.append(m.gpa, .{ .stem = stem.len, .v = v });
    }
    if (hits.items.len == 0) return;
    std.mem.sort(Hit, hits.items, {}, struct {
        fn less(_: void, a: Hit, b: Hit) bool {
            return a.stem > b.stem;
        }
    }.less);
    const s = try m.arena().create(vars.Scope);
    s.* = .{ .next = own.next, .next_is_parent = true };
    own.next = s;
    own.next_is_parent = false;
    const old = m.scope;
    defer m.scope = old;
    if (f.parent) |p| {
        s.next = try linkScope(m, p);
        s.next_is_parent = true;
    }
    m.scope = s;
    for (hits.items) |h| {
        // Values of the immediate kinds were expanded where they stand in the makefile.
        const v = switch (h.v.op) {
            .simple => try vars.define(m, &s.set, h.v.name, h.v.value, h.v.origin, false, h.v.loc),
            .posix_simple, .shell => try vars.define(m, &s.set, h.v.name, h.v.value, h.v.origin, true, h.v.loc),
            else => try vars.assign(m, &s.set, h.v.name, h.v.value, h.v.op, h.v.origin, .target, h.v.loc),
        };
        if (h.v.exported != .unset) v.exported = h.v.exported;
        if (h.v.private) v.private = true;
        try @import("read.zig").fromCommandLine(m, v);
    }
    s.next = &m.global;
    s.next_is_parent = true;
}

test plain {
    try std.testing.expectEqualStrings("a", plain(".//./a"));
    try std.testing.expectEqualStrings("./", plain("./"));
    try std.testing.expectEqualStrings("../a", plain("../a"));
}
