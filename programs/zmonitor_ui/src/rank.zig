//! Programs in order: by a column, and those that have the most of something.

const std = @import("std");
const Process = @import("sample.zig").Process;

pub const Column = enum { name, pid, owner, cpu, memory, state };

/// Of what one wants to know the most of.
pub fn mostFirst(c: Column) bool {
    return c == .cpu or c == .memory;
}

pub const Order = struct {
    by: Column,
    up: bool,
    /// Whether this system counts memory that is really used.
    has_resident: bool,

    fn memory(o: Order, p: Process) u64 {
        return if (o.has_resident) p.resident else p.virtual;
    }

    pub fn less(self: Order, a: Process, b: Process) bool {
        const order: std.math.Order = switch (self.by) {
            .name => .eq,
            .pid => std.math.order(a.pid, b.pid),
            .owner => std.mem.order(u8, a.owner, b.owner),
            .cpu => std.math.order(a.share orelse 0, b.share orelse 0),
            .memory => std.math.order(self.memory(a), self.memory(b)),
            .state => std.math.order(@backingInt(a.state), @backingInt(b.state)),
        };
        // Equal ones by name and number, so that they do not change places by themselves.
        const o = if (order != .eq) order else switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
            .eq => std.math.order(a.pid, b.pid),
            else => |x| x,
        };
        return if (order != .eq and self.up or order == .eq and self.by == .name and self.up) o == .gt else o == .lt;
    }
};

pub const What = enum { share, memory };

/// The first `buf.len` in order, without sorting them all.
pub fn pick(buf: []Process, all: []const Process, what: What) []const Process {
    const reserved = reservedOnly(all);
    var n: usize = 0;
    for (all) |x| {
        if (what == .share and x.share == null) continue;
        var i = n;
        while (i > 0 and before(x, buf[i - 1], what, reserved)) : (i -= 1) if (i < buf.len) {
            buf[i] = buf[i - 1];
        };
        if (i < buf.len) {
            buf[i] = x;
            n = @min(n + 1, buf.len);
        }
    }
    return buf[0..n];
}

fn before(a: Process, b: Process, what: What, reserved: bool) bool {
    const x: u64, const y: u64 = if (what == .share) .{ a.share.?, b.share.? } else if (reserved) .{ a.virtual, b.virtual } else .{ a.resident, b.resident };
    return if (x != y) x > y else switch (std.mem.order(u8, a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => a.pid < b.pid,
    };
}

/// Whether this system tells only what programs have reserved, and not what they use.
pub fn reservedOnly(all: []const Process) bool {
    for (all) |x| if (x.resident > 0) return false;
    return true;
}
