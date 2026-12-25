//! A lock for the threads of a machine, asleep in the kernel when contended. On Linux it
//! needs nothing but futex(2), which the sandbox allows.

const std = @import("std");
const linux = std.os.linux;

/// First come, first served: whoever lets go and asks again waits behind those who wait
/// already, so a guest that keeps one device busy cannot keep the others from theirs.
pub const Lock = struct {
    next: std.atomic.Value(u32) = .init(0),
    serving: std.atomic.Value(u32) = .init(0),

    pub fn acquire(l: *Lock) void {
        const ticket = l.next.fetchAdd(1, .seq_cst);
        while (true) {
            const now = l.serving.load(.seq_cst);
            if (now == ticket) return;
            wait(&l.serving, now);
        }
    }

    pub fn release(l: *Lock) void {
        const after = l.serving.load(.monotonic) +% 1;
        // In one order with the two steps of acquire(): either it sees this, or this sees it.
        l.serving.store(after, .seq_cst);
        if (l.next.load(.seq_cst) != after) wake(&l.serving, std.math.maxInt(i32));
    }
};

/// Something that happens once, and that threads wait for.
pub const Gate = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn pass(g: *Gate) void {
        while (g.state.load(.acquire) == 0) wait(&g.state, 0);
    }

    pub fn open(g: *Gate) void {
        g.state.store(1, .release);
        wake(&g.state, std.math.maxInt(i32));
    }
};

const on_macos = @import("builtin").os.tag == .macos;
const darwin = struct {
    // os/os_sync_wait_on_address.h, macOS 14.4.
    extern "c" fn os_sync_wait_on_address(address: *anyopaque, value: u64, size: usize, flags: u32) c_int;
    extern "c" fn os_sync_wake_by_address_all(address: *anyopaque, size: usize, flags: u32) c_int;
};

fn wait(word: *std.atomic.Value(u32), seen: u32) void {
    if (on_macos) {
        _ = darwin.os_sync_wait_on_address(&word.raw, seen, 4, 0);
        return;
    }
    _ = linux.futex_4arg(&word.raw, .{ .cmd = .WAIT, .private = true }, seen, null);
}

fn wake(word: *std.atomic.Value(u32), count: u32) void {
    if (on_macos) {
        _ = darwin.os_sync_wake_by_address_all(&word.raw, 4, 0);
        return;
    }
    _ = linux.futex_3arg(&word.raw, .{ .cmd = .WAKE, .private = true }, count);
}

const testing = std.testing;

test "one at a time, and nobody is passed over" {
    const Shared = struct {
        lock: Lock = .{},
        inside: u32 = 0,
        count: u64 = 0,
        stop: std.atomic.Value(bool) = .init(false),

        fn enter(s: *@This()) void {
            s.lock.acquire();
            std.debug.assert(s.inside == 0);
            s.inside = 1;
            s.count += 1;
            s.inside = 0;
            s.lock.release();
        }
        fn greedy(s: *@This()) void {
            while (!s.stop.load(.monotonic)) s.enter();
        }
    };
    var s: Shared = .{};
    var threads: [3]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.greedy, .{&s});
    // Each of these gets its turn although the others never pause.
    for (0..2000) |_| s.enter();
    s.stop.store(true, .monotonic);
    for (threads) |t| t.join();
    try testing.expect(s.count >= 2000);
    try testing.expectEqual(s.lock.next.raw, s.lock.serving.raw);

    // A ticket is behind those drawn before it.
    s.lock.acquire();
    const waiting = try std.Thread.spawn(.{}, Shared.enter, .{&s});
    var tries: usize = 0;
    while (s.lock.next.load(.seq_cst) == s.lock.serving.load(.seq_cst) +% 1) : (tries += 1) {
        if (tries == 10_000_000) return error.NobodyWaits;
        std.Thread.yield() catch {};
    }
    const before = s.count;
    s.lock.release();
    s.lock.acquire();
    try testing.expectEqual(before + 1, s.count);
    s.lock.release();
    waiting.join();
}
