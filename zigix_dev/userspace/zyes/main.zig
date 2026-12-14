/// Zigix zyes — CPU-bound worker for SMP scheduling tests.
/// Architecture-portable: compiles for both x86_64 and aarch64.
/// Spins forever on arithmetic; parent (zinit smp-test) kills and reaps it.
/// The busy loop exercises preemption, timeslice expiry, and work-stealing.

const std = @import("std");
const sys = @import("sys");

// ---- Panic handler (required for freestanding) ----

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    _ = msg;
    sys.exit(99);
}

// ---- Entry point ----

export fn _start() callconv(.naked) noreturn {
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        asm volatile (
            \\mov x29, #0
            \\bl main
            \\1: wfi
            \\b 1b
        );
    } else {
        asm volatile (
            "and $-16, %%rsp\n" ++
                "call main"
            ::: .{ .memory = true }
        );
    }
}

// ---- Main busy loop ----

/// Volatile sink so the optimizer cannot reduce the loop to nothing.
var sink: u64 = 0;

export fn main() noreturn {
    while (true) {
        var acc: u64 = @as(*volatile u64, &sink).*;
        var i: u64 = 0;
        while (i < 1_000_000) : (i += 1) {
            acc = acc *% 6364136223846793005 +% 1442695040888963407;
        }
        @as(*volatile u64, &sink).* = acc;
    }
}
