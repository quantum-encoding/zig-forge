// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! One process-wide `std.Io.Threaded`, reference counted.
//!
//! `Threaded.init` installs SIGIO and SIGPIPE handlers and `Threaded.deinit`
//! puts back the ones it found. Two runtimes with overlapping lifetimes that
//! end in creation order therefore leave the survivor without its handlers:
//! its next write to a closed socket kills the process, and canceling one of
//! its blocked calls no longer interrupts it. Everything in this library that
//! is not handed an `std.Io` uses this runtime.

const std = @import("std");
const builtin = @import("builtin");

/// Lives as long as the process and is safe to call from any thread, unlike
/// an allocator belonging to whichever client happened to come first.
const allocator = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

var lock_state: std.atomic.Value(bool) = .init(false);
var references: usize = 0;
var threaded: std.Io.Threaded = undefined;

// There is no `std.Io` to park on before the first reference exists.
fn lock() void {
    while (lock_state.swap(true, .acquire)) {
        if (builtin.single_threaded) unreachable;
        std.Thread.yield() catch {};
    }
}

fn unlock() void {
    lock_state.store(false, .release);
}

/// Take a reference. The handle is valid until the matching `release`.
pub fn acquire() std.Io {
    lock();
    defer unlock();
    if (references == 0) threaded = .init(allocator, .{});
    references += 1;
    return threaded.io();
}

pub fn release() void {
    lock();
    defer unlock();
    references -= 1;
    if (references == 0) threaded.deinit();
}
