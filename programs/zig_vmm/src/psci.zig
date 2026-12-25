//! ARM's Power State Coordination Interface 1.1 (DEN0022), as far as a virtual machine needs
//! it: starting and stopping processors, and the end of the machine.

const std = @import("std");
const layout = @import("layout_arm64.zig");

pub const Start = struct { pc: u64, context: u64 };

/// What the caller has to do.
pub const Action = union(enum) {
    /// Put this in X0 and go on.
    answer: i64,
    /// As `answer` 0, and wake processor `cpu`, which finds its orders with `take`.
    start: u8,
    /// This processor stops until it is started again.
    stop,
    off,
    reset,
};

const success = 0;
const not_supported = -1;
const invalid_parameters = -2;
const denied = -3;
const already_on = -4;
const on_pending = -5;
const invalid_address = -9;

const State = union(enum) { off, pending: Start, on };

/// The caller's lock protects it.
pub const Psci = struct {
    cpus: u8,
    ram_end: u64,
    states: [layout.max_cpus]State = @splat(.off),

    pub fn call(p: *Psci, me: u8, x: [4]u64) Action {
        // Functions with bit 30 set take 64-bit arguments, the others 32-bit ones.
        const function: u32 = @truncate(x[0]);
        const wide = function & 0x4000_0000 != 0;
        const a: [3]u64 = if (wide) x[1..4].* else .{ x[1] & 0xffff_ffff, x[2] & 0xffff_ffff, x[3] & 0xffff_ffff };
        return switch (function) {
            0x8400_0000 => .{ .answer = 0x1_0001 },
            // A suspended processor may wake at any time, so at once is right too.
            0x8400_0001, 0xc400_0001 => .{ .answer = success },
            0x8400_0002 => stop: {
                p.states[me] = .off;
                break :stop .stop;
            },
            0x8400_0003, 0xc400_0003 => p.start(a),
            0x8400_0004, 0xc400_0004 => .{ .answer = if (a[1] != 0) invalid_parameters else if (p.target(a[0])) |cpu| switch (p.states[cpu]) {
                .on => 0,
                .off => 1,
                .pending => 2,
            } else invalid_parameters },
            0x8400_0006 => .{ .answer = 2 }, // no trusted system that would have to migrate
            0x8400_0008 => .off,
            0x8400_0009 => .reset,
            0x8400_000a => .{ .answer = switch (@as(u32, @truncate(a[0]))) {
                0x8400_0000...0x8400_0004, 0x8400_0006, 0x8400_0008...0x8400_000a, 0xc400_0001, 0xc400_0003, 0xc400_0004 => success,
                else => not_supported,
            } },
            else => .{ .answer = not_supported },
        };
    }

    /// MPIDR_EL1's affinity fields: one cluster, so only the lowest is not zero.
    fn target(p: *const Psci, affinity: u64) ?u8 {
        return if (affinity < p.cpus) @intCast(affinity) else null;
    }

    fn start(p: *Psci, a: [3]u64) Action {
        const cpu = p.target(a[0]) orelse return .{ .answer = invalid_parameters };
        if (a[1] < layout.ram or a[1] >= p.ram_end or a[1] % 4 != 0) return .{ .answer = invalid_address };
        switch (p.states[cpu]) {
            .on => return .{ .answer = already_on },
            .pending => return .{ .answer = on_pending },
            .off => {},
        }
        p.states[cpu] = .{ .pending = .{ .pc = a[1], .context = a[2] } };
        return .{ .start = cpu };
    }

    /// The orders for `me`, if it was started; it is on from now.
    pub fn take(p: *Psci, me: u8) ?Start {
        switch (p.states[me]) {
            .pending => |s| {
                p.states[me] = .on;
                return s;
            },
            else => return null,
        }
    }
};

const testing = std.testing;

test "psci: a processor's life (DEN0022, section 5)" {
    var p: Psci = .{ .cpus = 2, .ram_end = layout.ram + (64 << 20) };
    p.states[0] = .on;
    const entry = layout.ram + 0x1000;
    const on = 0xc400_0003;
    const info = 0xc400_0004;
    try testing.expectEqual(Action{ .answer = 0x10001 }, p.call(0, .{ 0x8400_0000, 0, 0, 0 }));
    try testing.expectEqual(Action{ .answer = 1 }, p.call(0, .{ info, 1, 0, 0 }));
    try testing.expectEqual(Action{ .answer = -2 }, p.call(0, .{ on, 2, entry, 0 }));
    try testing.expectEqual(Action{ .answer = -2 }, p.call(0, .{ on, 0x100, entry, 0 })); // another cluster
    try testing.expectEqual(Action{ .answer = -9 }, p.call(0, .{ on, 1, layout.uart, 0 }));
    try testing.expectEqual(Action{ .answer = -9 }, p.call(0, .{ on, 1, p.ram_end, 0 }));
    try testing.expectEqual(Action{ .answer = -9 }, p.call(0, .{ on, 1, entry + 2, 0 }));
    try testing.expectEqual(@as(?Start, null), p.take(1));
    try testing.expectEqual(Action{ .start = 1 }, p.call(0, .{ on, 1, entry, 0x77 }));
    try testing.expectEqual(Action{ .answer = -5 }, p.call(0, .{ on, 1, entry, 0 }));
    try testing.expectEqual(Action{ .answer = 2 }, p.call(0, .{ info, 1, 0, 0 }));
    try testing.expectEqual(Start{ .pc = entry, .context = 0x77 }, p.take(1).?);
    try testing.expectEqual(Action{ .answer = -4 }, p.call(0, .{ on, 1, entry, 0 }));
    try testing.expectEqual(Action{ .answer = 0 }, p.call(0, .{ info, 1, 0, 0 }));
    try testing.expectEqual(Action.stop, p.call(1, .{ 0x8400_0002, 0, 0, 0 }));
    // With 32-bit arguments, what is in the upper halves does not count.
    try testing.expectEqual(Action{ .start = 1 }, p.call(0, .{ 0x8400_0003, 0xffff_ffff_0000_0001, entry, 0 }));
    try testing.expectEqual(Action{ .answer = -1 }, p.call(0, .{ 0x8400_000a, 0x8000_0000, 0, 0 }));
    try testing.expectEqual(Action{ .answer = 0 }, p.call(0, .{ 0x8400_000a, on, 0, 0 }));
    try testing.expectEqual(Action{ .answer = -1 }, p.call(0, .{ 0x8600_ff01, 0, 0, 0 }));
    try testing.expectEqual(Action.off, p.call(0, .{ 0x8400_0008, 0, 0, 0 }));
    try testing.expectEqual(Action.reset, p.call(0, .{ 0x8400_0009, 0, 0, 0 }));
}
