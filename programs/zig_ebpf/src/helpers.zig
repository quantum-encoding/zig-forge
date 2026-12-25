//! The kernel's helper functions: number, name and what the checker needs to know. The list
//! is closed; new kernel functions are kfuncs, which have no numbers. `helpers.tsv` was
//! extracted from the kernel's header by tools/helpers.py.

const std = @import("std");

pub const Info = struct {
    name: []const u8,
    /// Arguments it always has, in r1 and up.
    args: u3,
    /// The call may move the packet: every pointer into it is void afterwards.
    moves_packet: bool,
};

pub const count = 211;

const table: [count + 1]?Info = t: {
    @setEvalBranchQuota(400_000);
    var out: [count + 1]?Info = @splat(null);
    var lines = std.mem.tokenizeScalar(u8, @embedFile("helpers.tsv"), '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const n = std.fmt.parseInt(u8, f.next().?, 10) catch @compileError("helpers.tsv");
        const name = f.next().?;
        out[n] = .{ .name = name, .args = std.fmt.parseInt(u3, f.next().?, 10) catch @compileError("helpers.tsv"), .moves_packet = f.next().?.len > 1 };
    }
    break :t out;
};

pub fn get(id: i32) ?Info {
    return if (id < 1 or id > count) null else table[@intCast(id)];
}
