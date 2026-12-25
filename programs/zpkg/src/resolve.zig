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

    /// One need, the packages that would settle it, and how to take the present one back.
    const Choice = struct { need: usize, fitting: []const Candidate, next: usize = 0, needs: usize, chosen: usize };

    /// Settle all needs, those included that the packages chosen bring with them. No recursion: a chain
    /// of dependencies may be as long as a system is large, and a stack is not.
    fn solve(s: *Search, needs: *std.ArrayList(Need)) Error!bool {
        var made: std.ArrayList(Choice) = .empty;
        var at: usize = 0;
        while (true) {
            s.steps += 1;
            if (s.steps > limits.max_resolver_steps or at > 8 * limits.max_installed) return error.TooComplex;
            switch (s.unsettled(needs.items, at)) {
                .none => return true,
                .clash => {},
                .need => |i| {
                    if (s.chosen.items.len >= limits.max_installed) return error.TooComplex;
                    const fitting = try s.options(needs.items[i]);
                    if (fitting.len == 0) s.report.* = .{ .name = needs.items[i].name, .needed_by = needs.items[i].by };
                    try made.append(s.arena, .{ .need = i, .fitting = fitting, .needs = needs.items.len, .chosen = s.chosen.items.len });
                },
            }
            // The next package for the latest choice that has one left.
            while (true) {
                if (made.items.len == 0) return false;
                const last = &made.items[made.items.len - 1];
                needs.shrinkRetainingCapacity(last.needs);
                s.chosen.shrinkRetainingCapacity(last.chosen);
                if (last.next == last.fitting.len) {
                    _ = made.pop();
                    continue;
                }
                const c = last.fitting[last.next];
                last.next += 1;
                at = last.need + 1;
                try s.chosen.append(s.arena, c);
                for (c.info.depends) |d| try needs.append(s.arena, .{
                    .name = d.name,
                    .constraint = version.Constraint.parse(d.version) catch return error.Unsatisfiable,
                    .by = c.info.name,
                });
                break;
            }
        }
    }

    /// The first need from `at` on for which no package is chosen, unless one before it clashes with
    /// what is chosen.
    fn unsettled(s: *Search, needs: []const Need, at: usize) union(enum) { none, clash, need: usize } {
        for (needs[@min(at, needs.len)..], at..) |need, i| {
            const have = for (s.chosen.items) |c| {
                if (std.mem.eql(u8, c.info.name, need.name)) break c;
            } else return .{ .need = i };
            // A pre-release is only ever chosen because something names it or it is installed; then
            // it will do for whoever takes any version.
            if (need.constraint.len != 0 and !need.constraint.allows(have.version)) {
                s.report.* = .{ .name = need.name, .needed_by = need.by };
                return .clash;
            }
        }
        return .none;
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
    if (!try s.solve(&needs)) return error.Unsatisfiable;
    return s.chosen.items;
}
