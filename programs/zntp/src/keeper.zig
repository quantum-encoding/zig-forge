//! The process that may set the clock, and what the network process may ask of it.
//!
//! It reads fixed-size requests from a pipe and applies `Guard` to each, so a network process
//! under an attacker's control can at worst set the clock once, if it has not been corrected yet,
//! and then move it by a bounded amount per hour. `Clock` is the real one (os.zig) or a test's.

const std = @import("std");
const time = @import("time.zig");
const discipline = @import("discipline.zig");
const clocks = @import("clock.zig");

pub const Op = enum(u64) { step = 1, slew = 2, frequency = 3, save_drift = 4, _ };

pub const Request = extern struct {
    op: u64,
    /// step: true time minus the raw clock, ns. slew: ns. frequency, save_drift: ppb.
    value: i64,
};

pub const Status = enum(i64) { done = 0, refused = 1, unsupported = 2, failed = 3, held_up = 4, _ };

pub const ClockError = error{ Unsupported, Failed };
const Error = ClockError || error{ Refused, HeldUp };

pub fn handle(guard: *discipline.Guard, clock: anytype, request: Request) Status {
    apply(guard, clock, request) catch |e| return switch (e) {
        error.Refused => .refused,
        error.Unsupported => .unsupported,
        error.Failed => .failed,
        error.HeldUp => .held_up,
    };
    return .done;
}

fn apply(guard: *discipline.Guard, clock: anytype, request: Request) Error!void {
    switch (@as(Op, @enumFromInt(request.op))) {
        .step => {
            const now = clocks.compare(clock) orelse return error.HeldUp;
            if (!guard.allowStep(now.raw, now.wall_minus_raw +| now.raw, request.value +| now.raw)) return error.Refused;
            try clocks.set(clock, request.value);
            clock.markSynchronized();
        },
        .slew => {
            if (!guard.allowSlew(request.value)) return error.Refused;
            try clock.slew(request.value);
            clock.markSynchronized();
        },
        .frequency => {
            if (!discipline.Guard.allowFrequency(request.value)) return error.Refused;
            try clock.setFrequency(request.value);
        },
        .save_drift => {
            if (!discipline.Guard.allowFrequency(request.value)) return error.Refused;
            try clock.saveDrift(request.value);
        },
        _ => return error.Refused,
    }
}
