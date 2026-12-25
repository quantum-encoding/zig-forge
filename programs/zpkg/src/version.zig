//! Package versions (Semantic Versioning 2.0.0) and what a dependency may ask of them.

const std = @import("std");
const limits = @import("limits.zig");

pub const Version = std.SemanticVersion;

pub fn parse(text: []const u8) error{InvalidVersion}!Version {
    if (text.len > limits.max_version_text) return error.InvalidVersion;
    return Version.parse(text) catch error.InvalidVersion;
}

pub fn order(a: Version, b: Version) std.math.Order {
    return Version.order(a, b);
}

const Op = enum { eq, ge, gt, le, lt };
const Comparator = struct { op: Op, v: Version };

/// "*", or comparators that must all hold: ">=1.2.0,<2.0.0". A bare version means "=".
pub const Constraint = struct {
    list: [4]Comparator = undefined,
    len: usize = 0,

    pub const any: Constraint = .{};

    pub fn parse(text: []const u8) error{InvalidVersion}!Constraint {
        var c: Constraint = .{};
        if (std.mem.eql(u8, text, "*")) return c;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            if (c.len == c.list.len) return error.InvalidVersion;
            const op: Op, const skip: usize = if (std.mem.startsWith(u8, part, ">=")) .{ .ge, 2 } //
                else if (std.mem.startsWith(u8, part, "<=")) .{ .le, 2 } //
                else if (std.mem.startsWith(u8, part, ">")) .{ .gt, 1 } //
                else if (std.mem.startsWith(u8, part, "<")) .{ .lt, 1 } //
                else if (std.mem.startsWith(u8, part, "=")) .{ .eq, 1 } else .{ .eq, 0 };
            c.list[c.len] = .{ .op = op, .v = try @This().version(part[skip..]) };
            c.len += 1;
        }
        return c;
    }

    fn version(text: []const u8) error{InvalidVersion}!Version {
        return @import("version.zig").parse(text);
    }

    /// A pre-release only counts when a comparator names one of the same version, so that
    /// nobody gets 2.0.0-beta by asking for ">=1.0.0".
    pub fn allows(c: Constraint, v: Version) bool {
        var named = v.pre == null;
        for (c.list[0..c.len]) |cmp| {
            const o = order(v, cmp.v);
            const ok = switch (cmp.op) {
                .eq => o == .eq,
                .ge => o != .lt,
                .gt => o == .gt,
                .le => o != .gt,
                .lt => o == .lt,
            };
            if (!ok) return false;
            if (cmp.v.pre != null and cmp.v.major == v.major and cmp.v.minor == v.minor and cmp.v.patch == v.patch) named = true;
        }
        return named;
    }
};
