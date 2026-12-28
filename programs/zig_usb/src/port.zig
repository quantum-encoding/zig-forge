//! One port, root or hub: from "something is plugged in" to "enumerate it", as a pure function
//! of the status read from the port, the time, and whether the bus is free. Root ports and hub
//! ports run the same machine; only the way status is read and a reset is sent differs.

const std = @import("std");
const hcd = @import("hcd.zig");
const ms = @import("platform.zig").ns_per_ms;

/// USB 2.0 §7.1.7.3: a connection must be stable for 100 ms.
pub const debounce_ns = 100 * ms;
/// A reset that has not ended by now never will.
pub const reset_timeout_ns = 1000 * ms;
const disable_timeout_ns = 500 * ms;
/// USB 2.0 §7.1.7.5 asks for 10 ms of recovery after a reset; slow devices need more.
pub const recovery_ns = 20 * ms;
/// Attempts before the port is left alone until something is plugged in again.
pub const max_tries = 3;
/// A device that worked this long gets its attempts back.
const forgiven_after_ns = 60_000 * ms;

pub const Port = struct {
    state: State = .empty,
    deadline: u64 = 0,
    tries: u8 = 0,
    /// The core's device index, while one is enumerating or active here.
    device: ?u8 = null,

    pub const State = enum {
        empty,
        debounce,
        /// Stable; waiting for its turn, since only one device may be at the default address.
        waiting,
        resetting,
        recovering,
        enumerating,
        /// Being switched off, so that a device left at the default address does not answer in
        /// the next one's place.
        disabling,
        active,
        /// Gave up until the next connection.
        failed,
    };

    pub const Action = enum {
        none,
        /// The device in `device` is no longer there. The caller tears it down, clears
        /// `device`, and steps again.
        detach,
        reset,
        disable,
        /// Create a device here and set `device`.
        enumerate,
    };

    /// True while this port has the bus to itself.
    pub fn holdsBus(self: *const Port) bool {
        return switch (self.state) {
            .resetting, .recovering, .enumerating, .disabling => true,
            else => false,
        };
    }

    /// When the machine wants to be stepped again although nothing changed.
    pub fn wants(self: *const Port, now: u64, bus_free: bool) bool {
        return switch (self.state) {
            .debounce, .recovering => now >= self.deadline,
            .waiting => bus_free,
            .resetting, .disabling => true,
            else => false,
        };
    }

    pub fn timed(self: *const Port) bool {
        return switch (self.state) {
            .debounce, .recovering, .waiting, .resetting, .disabling => true,
            else => false,
        };
    }

    pub fn step(self: *Port, s: hcd.PortStatus, now: u64, bus_free: bool) Action {
        const replaced = s.changed.connect and self.state != .empty and self.state != .debounce;
        if (!s.connected or replaced) {
            self.state = .empty;
            self.tries = 0;
            if (self.device != null) return .detach;
            if (!s.connected) return .none;
        }
        switch (self.state) {
            .empty => {
                self.state = .debounce;
                self.deadline = now + debounce_ns;
            },
            .debounce => {
                if (s.changed.connect) {
                    self.deadline = now + debounce_ns;
                } else if (now >= self.deadline) {
                    self.state = .waiting;
                    return self.step(s, now, bus_free); // one level: .waiting does not recurse
                }
            },
            .waiting => if (bus_free) {
                if (s.superspeed_port and s.enabled and self.tries == 0) {
                    self.state = .recovering;
                    self.deadline = now + recovery_ns;
                } else {
                    self.state = .resetting;
                    self.deadline = now + reset_timeout_ns;
                    return .reset;
                }
            },
            .resetting => {
                if (s.changed.reset and !s.resetting) {
                    if (s.enabled) {
                        self.state = .recovering;
                        self.deadline = now + recovery_ns;
                    } else self.retry(now);
                } else if (now >= self.deadline) self.retry(now);
            },
            .recovering => if (now >= self.deadline) {
                if (s.enabled) {
                    self.state = .enumerating;
                    return .enumerate;
                }
                self.retry(now);
            },
            .enumerating => if (!s.enabled) {
                self.retry(now);
                return .detach;
            },
            // A SuperSpeed link is its device's own; nobody else hears what goes over it.
            .disabling => if (!s.enabled or s.superspeed_port or now >= self.deadline) {
                self.retry(now);
            } else return .disable,
            .active => if (!s.enabled) {
                // The hub or controller shut the port off (babble, link failure).
                self.lost(now);
                return .detach;
            },
            .failed => {},
        }
        return .none;
    }

    /// Enumeration here ended.
    pub fn enumerated(self: *Port, ok: bool, now: u64) void {
        if (self.state != .enumerating) return;
        if (ok) {
            self.state = .active;
            self.deadline = now + forgiven_after_ns;
        } else {
            self.state = .disabling;
            self.deadline = now + disable_timeout_ns;
        }
    }

    /// The device stopped answering; try it again from the reset on.
    pub fn lost(self: *Port, now: u64) void {
        if (now >= self.deadline) self.tries = 0;
        self.retry(now);
    }

    fn retry(self: *Port, now: u64) void {
        self.tries += 1;
        if (self.tries >= max_tries) {
            self.state = .failed;
        } else {
            self.state = .debounce;
            // Longer each time: some devices are not awake yet when they are first asked.
            self.deadline = now + debounce_ns * (@as(u64, 1) << @intCast(self.tries));
        }
    }
};
