//! Command-line options with getopt_long's rules and messages: clustered short
//! options, attached and separate values, abbreviated long options, `--`, and
//! options after operands unless `posix` or POSIXLY_CORRECT stops that.

const std = @import("std");
const core = @import("core.zig");

pub const Arg = enum { none, required, optional };

/// Parser for options identified by the enum `E`.
pub fn Parser(comptime E: type) type {
    return struct {
        const Self = @This();

        /// One option. `s` is the short letter (0 for none), `l` the long name.
        pub const Opt = struct { id: E, s: u8 = 0, l: []const u8 = "", arg: Arg = .none };
        pub const Item = struct {
            id: E,
            value: ?[]const u8 = null,
            /// The option as typed, for messages: "-x" or "--long".
            short: bool = true,
        };

        opts: []const Opt,
        args: []const []const u8,
        /// Stop at the first operand, as commands that run other commands do.
        posix: bool = false,
        usage_status: u8 = 1,
        /// Called between a usage error and the pointer to --help.
        hint: ?*const fn (args: []const []const u8) void = null,
        operands: std.ArrayListUnmanaged([]const u8) = .empty,
        i: usize = 0,
        cluster: []const u8 = "",
        done: bool = false,

        pub fn init(args: []const []const u8, opts: []const Opt) Self {
            return .{ .opts = opts, .args = args, .posix = core.getenv("POSIXLY_CORRECT") != null };
        }

        /// The next option; null when only operands remain, which are then in
        /// `operands`. A usage error prints getopt's message and exits.
        pub fn next(p: *Self) ?Item {
            if (p.cluster.len > 0) return p.short();
            while (p.i < p.args.len) {
                const a = p.args[p.i];
                if (p.done or a.len < 2 or a[0] != '-') {
                    if (p.posix) p.done = true;
                    p.operands.append(core.arena, a) catch core.oom();
                    p.i += 1;
                    continue;
                }
                p.i += 1;
                if (a[1] != '-') {
                    p.cluster = a[1..];
                    return p.short();
                }
                if (a.len == 2) {
                    p.done = true;
                    continue;
                }
                return p.long(a[2..]);
            }
            return null;
        }

        fn short(p: *Self) Item {
            const c = p.cluster[0];
            p.cluster = p.cluster[1..];
            for (p.opts) |o| {
                if (o.s != c or c == 0) continue;
                switch (o.arg) {
                    .none => return .{ .id = o.id },
                    .optional => {
                        const v = p.cluster;
                        p.cluster = "";
                        return .{ .id = o.id, .value = if (v.len > 0) v else null };
                    },
                    .required => {
                        const v = p.cluster;
                        p.cluster = "";
                        if (v.len > 0) return .{ .id = o.id, .value = v };
                        if (p.i < p.args.len) {
                            p.i += 1;
                            return .{ .id = o.id, .value = p.args[p.i - 1] };
                        }
                        core.warn("option requires an argument -- '{c}'", .{c});
                        p.usage();
                    },
                }
            }
            core.errOut().print("{s}: invalid option -- '", .{core.name});
            core.errOut().byte(c);
            core.errOut().write("'\n");
            p.usage();
        }

        fn long(p: *Self, a: []const u8) Item {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const n = a[0 .. eq orelse a.len];
            var hit: ?Opt = null;
            var clash = false;
            for (p.opts) |o| {
                if (o.l.len == 0 or !std.mem.startsWith(u8, o.l, n)) continue;
                if (o.l.len == n.len) {
                    hit = o;
                    clash = false;
                    break;
                }
                if (hit) |h| {
                    if (h.id != o.id) clash = true;
                } else hit = o;
            }
            if (clash) {
                const e = core.errOut();
                e.print("{s}: option '--{s}' is ambiguous; possibilities:", .{ core.name, a });
                for (p.opts) |o| if (o.l.len > 0 and std.mem.startsWith(u8, o.l, n)) e.print(" '--{s}'", .{o.l});
                e.byte('\n');
                p.usage();
            }
            const o = hit orelse {
                core.warn("unrecognized option '--{s}'", .{a});
                p.usage();
            };
            if (eq) |k| {
                if (o.arg == .none) {
                    core.warn("option '--{s}' doesn't allow an argument", .{o.l});
                    p.usage();
                }
                return .{ .id = o.id, .value = a[k + 1 ..], .short = false };
            }
            if (o.arg == .required) {
                if (p.i >= p.args.len) {
                    core.warn("option '--{s}' requires an argument", .{o.l});
                    p.usage();
                }
                p.i += 1;
                return .{ .id = o.id, .value = p.args[p.i - 1], .short = false };
            }
            return .{ .id = o.id, .short = false };
        }

        pub fn usage(p: *Self) noreturn {
            if (p.hint) |h| h(p.args);
            core.usage(p.usage_status);
        }
    };
}

/// Match `v` against a fixed list the way GNU's argmatch does: exactly, or by an
/// unambiguous prefix. An empty value is a prefix of all of them. On failure prints the valid choices and exits.
pub fn choice(comptime E: type, opt: []const u8, v: []const u8, table: []const struct { []const u8, E }, status: u8) E {
    const m = match(E, v, table);
    if (m == .one) return m.one;
    core.warn("{s} argument {f} for {f}", .{ if (m == .several) "ambiguous" else "invalid", core.q(v), core.q(opt) });
    const e = core.errOut();
    e.write("Valid arguments are:");
    var last: ?E = null;
    for (table) |t| {
        const again = if (last) |l| std.meta.eql(l, t[1]) else false;
        e.print("{s} {f}", .{ if (again) "," else "\n  -", core.q(t[0]) });
        last = t[1];
    }
    e.byte('\n');
    core.usage(status);
}

fn Match(comptime E: type) type {
    return union(enum) { one: E, none, several };
}

fn match(comptime E: type, v: []const u8, table: []const struct { []const u8, E }) Match(E) {
    var hit: ?E = null;
    var clash = false;
    for (table) |t| {
        if (std.mem.eql(u8, t[0], v)) return .{ .one = t[1] };
        if (std.mem.startsWith(u8, t[0], v)) {
            if (hit) |h| {
                if (!std.meta.eql(h, t[1])) clash = true;
            } else hit = t[1];
        }
    }
    if (clash) return .several;
    return if (hit) |h| .{ .one = h } else .none;
}

test "values are matched exactly, by a prefix with one meaning, or not at all" {
    const T = []const struct { []const u8, u8 };
    const t: T = &.{ .{ "always", 1 }, .{ "all", 1 }, .{ "auto", 2 }, .{ "never", 3 } };
    const M = Match(u8);
    try std.testing.expectEqual(M{ .one = 1 }, match(u8, "all", t));
    try std.testing.expectEqual(M{ .one = 1 }, match(u8, "al", t));
    try std.testing.expectEqual(M{ .one = 3 }, match(u8, "n", t));
    try std.testing.expectEqual(M.several, match(u8, "a", t));
    try std.testing.expectEqual(M.several, match(u8, "", t));
    try std.testing.expectEqual(M.none, match(u8, "x", t));
    // An empty value means what all entries mean, if that is one thing.
    try std.testing.expectEqual(M{ .one = 1 }, match(u8, "", @as(T, &.{ .{ "a", 1 }, .{ "b", 1 } })));
}
