//! Which version of which package. A depth-first search with backtracking over the signed metadata:
//! the same question always has the same answer.

const std = @import("std");
const limits = @import("limits.zig");
const version = @import("version.zig");
const manifest = @import("manifest.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ Unsatisfiable, TooComplex, OutOfMemory };

pub const Candidate = struct {
    info: manifest.Info,
    version: version.Version,
    /// The caller's: which target this is. Null for what is installed.
    id: ?usize,
};

pub const Want = struct { name: []const u8, constraint: version.Constraint };

pub const Problem = struct {
    /// Packages asked for by name; everything else is there because one of these needs it.
    wants: []const Want,
    available: []const Candidate,
    installed: []const Candidate,
    /// Take the newest of everything rather than what is installed.
    upgrade: bool = false,
};

/// Why there is no solution: the last package for which nothing fitted.
pub const Report = struct { name: []const u8 = "", needed_by: []const u8 = "" };

const Need = struct { name: []const u8, constraint: version.Constraint, by: []const u8 };

const Search = struct {
    arena: Allocator,
    problem: Problem,
    steps: usize = 0,
    chosen: std.ArrayList(Candidate) = .empty,
    report: *Report,

    /// Settle `needs[at..]`. What it adds to `chosen` and `needs` is taken back on failure.
    fn solve(s: *Search, needs: *std.ArrayList(Need), at: usize) Error!bool {
        s.steps += 1;
        // Every level of the recursion settles one need, and each package's needs are bounded.
        if (s.steps > limits.max_resolver_steps or at > 8 * limits.max_installed) return error.TooComplex;
        var i = at;
        while (i < needs.items.len) : (i += 1) {
            const need = needs.items[i];
            const have = for (s.chosen.items) |c| {
                if (std.mem.eql(u8, c.info.name, need.name)) break c;
            } else return s.choose(needs, i);
            // A pre-release is only ever chosen because something names it or it is installed; then
            // it will do for whoever takes any version.
            if (need.constraint.len != 0 and !need.constraint.allows(have.version)) {
                s.report.* = .{ .name = need.name, .needed_by = need.by };
                return false;
            }
        }
        return true;
    }

    fn choose(s: *Search, needs: *std.ArrayList(Need), i: usize) Error!bool {
        const need = needs.items[i];
        if (s.chosen.items.len >= limits.max_installed) return error.TooComplex;
        const fitting = try s.options(need);
        for (fitting) |c| {
            const n_needs = needs.items.len;
            const n_chosen = s.chosen.items.len;
            try s.chosen.append(s.arena, c);
            for (c.info.depends) |d| try needs.append(s.arena, .{
                .name = d.name,
                .constraint = version.Constraint.parse(d.version) catch return error.Unsatisfiable,
                .by = c.info.name,
            });
            if (try s.solve(needs, i + 1)) return true;
            needs.shrinkRetainingCapacity(n_needs);
            s.chosen.shrinkRetainingCapacity(n_chosen);
        }
        if (fitting.len == 0) s.report.* = .{ .name = need.name, .needed_by = need.by };
        return false;
    }

    /// Best first: what is installed unless upgrading, then newest to oldest, never older than
    /// what is installed.
    fn options(s: *Search, need: Need) Error![]Candidate {
        var out: std.ArrayList(Candidate) = .empty;
        const installed: ?Candidate = for (s.problem.installed) |c| {
            if (std.mem.eql(u8, c.info.name, need.name)) break c;
        } else null;
        for (s.problem.available) |c| {
            if (!std.mem.eql(u8, c.info.name, need.name) or !need.constraint.allows(c.version)) continue;
            // The installed one stands for its own version: it is already here.
            if (installed) |have| if (version.order(c.version, have.version) != .gt) continue;
            try out.append(s.arena, c);
        }
        if (installed) |have| if (need.constraint.allows(have.version) or sameVersionNamed(need, have)) try out.append(s.arena, have);
        std.mem.sort(Candidate, out.items, s.problem.upgrade, struct {
            fn lt(upgrade: bool, a: Candidate, b: Candidate) bool {
                if (!upgrade and (a.id == null) != (b.id == null)) return a.id == null;
                return switch (version.order(a.version, b.version)) {
                    .gt => true,
                    .lt => false,
                    // Two builds of one version: any fixed order will do.
                    .eq => (a.id orelse return true) < (b.id orelse return false),
                };
            }
        }.lt);
        return out.items;
    }

    /// An installed pre-release stays acceptable to whoever takes any version.
    fn sameVersionNamed(need: Need, have: Candidate) bool {
        return need.constraint.len == 0 and have.version.pre != null;
    }
};

/// The whole set of packages that should be installed, in the order they were settled.
pub fn resolve(arena: Allocator, problem: Problem, report: *Report) Error![]const Candidate {
    var s: Search = .{ .arena = arena, .problem = problem, .report = report };
    var needs: std.ArrayList(Need) = .empty;
    for (problem.wants) |w| try needs.append(arena, .{ .name = w.name, .constraint = w.constraint, .by = "" });
    if (!try s.solve(&needs, 0)) return error.Unsatisfiable;
    return s.chosen.items;
}
