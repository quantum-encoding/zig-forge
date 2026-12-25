//! Finds the pattern rule for a target that has no recipe (GNU make manual, 10.8).
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const files = @import("files.zig");
const dirs = @import("dirs.zig");
const archive = @import("archive.zig");
const expand = @import("expand.zig");
const read = @import("read.zig");
const Make = make.Make;
const Error = make.Error;
const File = files.File;
const Rule = files.Rule;

const Try = struct {
    rule: *Rule,
    target: usize,
    stem: []const u8,
    /// The pattern has no slash, so the directory was taken from the name first and is put
    /// before the prerequisites.
    dir: []const u8,

    fn shorter(_: void, a: Try, b: Try) bool {
        return a.stem.len + a.dir.len < b.stem.len + b.dir.len;
    }
};

/// A prerequisite of the rule that is tried.
const Need = struct {
    name: []const u8,
    order_only: bool,
    wait: bool,
    /// Its pattern has no `%`: the rule names the file itself.
    explicit: bool,
    /// How to make it, when it is made by another rule.
    made: ?*File = null,
};

pub fn find(m: *Make, f: *File, depth: usize) Error!bool {
    m.trace(.implicit, depth, "Looking for an implicit rule for '{s}'.", .{f.name});
    if (try search(m, f, f.name, depth, 0)) {
        m.trace(.implicit, depth, "Found an implicit rule for '{s}'.", .{f.name});
        return true;
    }
    if (archive.split(f.name)) |x| {
        const name = try std.mem.concat(m.arena(), u8, &.{ "(", x.member, ")" });
        if (try search(m, f, name, depth, 0)) return true;
    }
    m.trace(.implicit, depth, "No implicit rule found for '{s}'.", .{f.name});
    return false;
}

fn search(m: *Make, f: *File, name: []const u8, depth: usize, chain: usize) Error!bool {
    var compat = false;
    if (try searchOnce(m, f, name, depth, chain, false, &compat)) return true;
    if (!compat) return false;
    return searchOnce(m, f, name, depth, chain, true, &compat);
}

fn searchOnce(m: *Make, f: *File, name: []const u8, depth: usize, chain: usize, compat: bool, saw_compat: *bool) Error!bool {
    try m.tick();
    try m.guard.check();
    if (name.len == 0) return false;
    var tmp = m.temporary();
    defer m.done(&tmp);
    const a = tmp.allocator();
    var list: std.ArrayList(Try) = .empty;
    const member = name[0] == '(';
    const dir = if (member) "" else text.dirPart(name);
    var specific = false;
    for (m.rules.items) |r| {
        if (r.in_use or (r.cmds == null and r.deps.len > 0)) continue;
        for (r.targets, 0..) |t, i| {
            const any = t.prefix.len == 0 and t.suffix.len == 0;
            if (any and chain > 0 and !r.terminal) continue;
            var used: []const u8 = "";
            const stem = t.match(name) orelse s: {
                if (dir.len == 0) continue;
                break :s null;
            };
            var st = stem;
            if (dir.len > 0 and std.mem.indexOfScalar(u8, t.prefix, '/') == null and std.mem.indexOfScalar(u8, t.suffix, '/') == null) {
                st = t.match(name[dir.len..]);
                used = dir;
            }
            const have = st orelse continue;
            if (have.len == 0) continue;
            if (!any) specific = true;
            try list.append(a, .{ .rule = r, .target = i, .stem = have, .dir = used });
        }
    }
    if (list.items.len == 0) return false;
    std.mem.sort(Try, list.items, {}, Try.shorter);
    for ([_]bool{ false, true }) |chaining| {
        for (list.items) |t| {
            const p = t.rule.targets[t.target];
            const any = p.prefix.len == 0 and p.suffix.len == 0;
            if (specific and any and !t.rule.terminal) continue;
            if (t.rule.cmds == null) continue;
            if (chaining and t.rule.terminal) continue;
            if (t.rule.in_use) continue;
            t.rule.in_use = true;
            defer t.rule.in_use = false;
            m.trace(.implicit, depth, "Trying pattern rule with stem '{s}'.", .{t.stem});
            var needs: std.ArrayList(Need) = .empty;
            var source: Source = .{ .m = m, .a = a, .f = f, .t = t };
            // One at a time: what stands behind an impossible one is not expanded.
            const ok = while (try source.next()) |x| {
                var n = x;
                if (!try possible(m, a, f, &n, depth, chain, chaining, compat, saw_compat)) break false;
                try needs.append(a, n);
            } else true;
            if (!ok) continue;
            try use(m, f, t, needs.items, chain);
            return true;
        }
    }
    return false;
}

fn possible(m: *Make, a: std.mem.Allocator, f: *File, n: *Need, depth: usize, chain: usize, chaining: bool, compat: bool, saw_compat: *bool) Error!bool {
    n.made = null;
    const known = files.lookup(m, n.name);
    if (known) |k| {
        const x = files.actual(k);
        if (x.is_target or x.mtime == files.Time.old or x.mtime == files.Time.new) return true;
    }
    for (f.deps.items) |d| if (!d.second and !d.hidden and text.eql(d.name, files.plain(n.name))) return true;
    if (known != null and known.?.explicit) {
        if (compat) return true;
        saw_compat.* = true;
    }
    m.trace(.implicit, depth, "Trying {s} prerequisite '{s}'.", .{ if (n.explicit) "rule" else "implicit", n.name });
    if (archive.split(n.name)) |x| {
        if (try archive.memberTime(m, x.archive, x.member) != files.Time.missing) return true;
    } else if (try dirs.exists(m, n.name)) return true;
    if (try dirs.search(m, a, n.name) != null) return true;
    if (std.mem.startsWith(u8, n.name, "-l") and try dirs.library(m, a, n.name) != null) return true;
    if (!chaining) return false;
    m.trace(.implicit, depth, "Looking for a rule with intermediate file '{s}'.", .{n.name});
    const x = try m.arena().create(File);
    x.* = .{ .name = try m.arena().dupe(u8, n.name), .found = "" };
    x.found = x.name;
    if (!try search(m, x, x.name, depth + 1, chain + 1)) return false;
    n.made = x;
    return true;
}

/// The prerequisites that a rule asks for, expanded as they are asked for.
const Source = struct {
    m: *Make,
    a: std.mem.Allocator,
    f: *File,
    t: Try,
    /// Prerequisites of the rule that are dealt with.
    done: usize = 0,
    /// Bytes of the text of a second expansion that are dealt with.
    at: usize = 0,
    order_only: bool = false,
    wait: bool = false,
    ready: std.ArrayList(Need) = .empty,
    given: usize = 0,

    fn next(s: *Source) Error!?Need {
        while (s.given == s.ready.items.len) if (!try s.more()) return null;
        s.given += 1;
        return s.ready.items[s.given - 1];
    }

    fn more(s: *Source) Error!bool {
        const deps = s.t.rule.deps;
        if (s.done == deps.len) return false;
        const d = deps[s.done];
        if (s.t.rule.second) {
            if (try s.word(d.name)) return true;
            s.done += 1;
            return true;
        }
        s.done += 1;
        const a = s.a;
        const p: text.Pattern = try .parse(a, d.name);
        const n = if (p.wild) try std.mem.concat(a, u8, &.{ s.t.dir, p.prefix, s.t.stem, p.suffix }) else p.prefix;
        if (p.wild and std.mem.indexOfAny(u8, d.name, "*?[") != null) {
            var found: std.ArrayList([]const u8) = .empty;
            try dirs.glob(s.m, a, n, &found, false);
            for (found.items) |x| try s.ready.append(a, .{ .name = x, .order_only = d.order_only, .wait = d.wait, .explicit = false });
            return true;
        }
        try s.ready.append(a, .{ .name = n, .order_only = d.order_only, .wait = d.wait, .explicit = !p.wild });
        return true;
    }

    /// The second expansion of the next word. False: there is none.
    fn word(s: *Source, all: []const u8) Error!bool {
        const a = s.a;
        const t = &s.t;
        while (s.at < all.len and text.isSpace(all[s.at])) s.at += 1;
        if (s.at == all.len) return false;
        const from = s.at;
        while (s.at < all.len and !text.isSpace(all[s.at])) s.at = if (all[s.at] == ':') s.at + 1 else read.wordEnd(all, s.at);
        const w = all[from..s.at];
        if (text.eql(w, "|")) {
            s.order_only = true;
            return true;
        }
        // The directory of the target goes before all that comes of a word with `%`.
        // A call has words of its own; the stem goes into each.
        const stem = try std.mem.replaceOwned(u8, a, t.stem, "$", "$$");
        var filled: text.List = .empty;
        var wild = false;
        var i: usize = 0;
        while (i < w.len) {
            const start = i;
            while (i < w.len and !text.isSpace(w[i])) i += 1;
            const p: text.Pattern = try .parse(a, w[start..i]);
            wild = wild or p.wild;
            try filled.appendSlice(a, p.prefix);
            if (p.wild) {
                try filled.appendSlice(a, stem);
                try filled.appendSlice(a, p.suffix);
            }
            while (i < w.len and text.isSpace(w[i])) : (i += 1) try filled.append(a, w[i]);
        }
        const x = filled.items;
        const made = try @import("update.zig").expandSecond(s.m, s.f, x, try std.mem.concat(a, u8, &.{ t.dir, t.stem }));
        defer s.m.gpa.free(made);
        for (try read.parseNames(s.m, a, made, true)) |n| {
            if (text.eql(n.name, ".WAIT")) {
                s.wait = true;
                continue;
            }
            s.order_only = s.order_only or n.order_only;
            const own = if (wild) try std.mem.concat(a, u8, &.{ t.dir, n.name }) else try a.dupe(u8, n.name);
            try s.ready.append(a, .{ .name = own, .order_only = s.order_only, .wait = s.wait, .explicit = !wild });
            s.wait = false;
        }
        return true;
    }
};

/// The rule fits: the target gets its recipe and prerequisites.
fn use(m: *Make, f: *File, t: Try, needs: []const Need, chain: usize) Error!void {
    const a = m.arena();
    const r = t.rule;
    var deps: std.ArrayList(files.Dep) = .empty;
    for (needs) |n| {
        if (chain > 0) {
            // Only planned: it is entered when the rule before this one is used.
            const own = if (n.made) |x| x else p: {
                const x = try a.create(File);
                x.* = .{ .name = try a.dupe(u8, files.plain(n.name)), .found = "" };
                break :p x;
            };
            try deps.append(a, .{ .name = own.name, .file = own, .order_only = n.order_only, .wait = n.wait, .explicit = n.explicit });
            continue;
        }
        const x = try enterMade(m, n.name, n.made, n.explicit);
        // A terminal rule is not chained: what it needs is there, or has its own recipe.
        if (r.terminal) x.tried_implicit = true;
        try deps.append(a, .{ .name = x.name, .file = x, .order_only = n.order_only, .wait = n.wait, .explicit = n.explicit });
    }
    try deps.appendSlice(a, f.deps.items);
    f.deps = deps;
    f.cmds = r.cmds;
    f.is_target = true;
    f.stem = try std.mem.concat(a, u8, &.{ t.dir, t.stem });
    try marks(m, f, r.targets[t.target]);
    if (r.targets.len > 1) {
        var others: std.ArrayList(*File) = .empty;
        for (r.targets, 0..) |p, i| {
            if (i == t.target) continue;
            const n = try std.mem.concat(a, u8, &.{ t.dir, p.prefix, t.stem, p.suffix });
            const x = if (chain > 0) x: {
                const y = try a.create(File);
                y.* = .{ .name = n, .found = n };
                break :x y;
            } else try enterPeer(m, n, p);
            try others.append(a, x);
        }
        f.also_make = others.items;
    }
    f.peers_by_pattern = r.targets.len > 1;
}
fn enterPeer(m: *Make, name: []const u8, p: text.Pattern) Error!*File {
    const x = try files.enter(m, name);
    x.is_target = true;
    try marks(m, x, p);
    if (!x.explicit and !x.not_intermediate and !m.no_intermediates) x.intermediate = true;
    return x;
}

/// Enters a file that the search planned, and those it is made of.
fn enterMade(m: *Make, name: []const u8, made: ?*File, explicit: bool) Error!*File {
    const f = try files.enter(m, name);
    if (explicit) f.explicit = true;
    const plan = made orelse return f;
    if (f.cmds != null) return f;
    try m.guard.check();
    const a = m.arena();
    var deps: std.ArrayList(files.Dep) = .empty;
    for (plan.deps.items) |d| {
        const x = d.file.?;
        var n = d;
        n.file = try enterMade(m, x.name, if (x.cmds != null) x else null, d.explicit);
        n.name = n.file.?.name;
        try deps.append(a, n);
    }
    try deps.appendSlice(a, f.deps.items);
    f.deps = deps;
    f.cmds = plan.cmds;
    f.stem = plan.stem;
    f.is_target = true;
    f.tried_implicit = true;
    f.peers_by_pattern = plan.peers_by_pattern;
    f.precious = f.precious or plan.precious;
    f.secondary = f.secondary or plan.secondary;
    f.not_intermediate = f.not_intermediate or plan.not_intermediate;
    var others: std.ArrayList(*File) = .empty;
    for (plan.also_make) |x| {
        const y = try files.enter(m, x.name);
        y.is_target = true;
        try others.append(a, y);
    }
    f.also_make = others.items;
    if (!f.explicit and !f.not_intermediate and !m.no_intermediates) f.intermediate = true;
    return f;
}

/// Special targets may name the pattern: `.PRECIOUS: %.o`.
fn marks(m: *Make, f: *File, p: text.Pattern) Error!void {
    const n = try std.mem.concat(m.gpa, u8, &.{ p.prefix, "%", p.suffix });
    defer m.gpa.free(n);
    const x = files.lookup(m, n) orelse return;
    if (x.precious) f.precious = true;
    if (x.secondary) f.secondary = true;
    if (x.not_intermediate) f.not_intermediate = true;
}
