//! A token bucket per sender, in a table of fixed size. An entry costs one unit plus one per
//! KiB, so neither many small messages nor a few large ones let one sender push everybody else's
//! entries out of the size limit.
const std = @import("std");

pub const Options = struct {
    /// Units a sender may use at once.
    burst: u32 = 10_000,
    /// Units a sender gets back each second.
    per_second: u32 = 500,
};

/// Who is counted: a unit (hash of its name), a user, or the kernel.
pub const Key = struct {
    kind: enum(u8) { user, unit, kernel, other },
    id: u64,

    fn eql(a: Key, b: Key) bool {
        return a.kind == b.kind and a.id == b.id;
    }
};

pub fn cost(bytes: usize) u32 {
    return @intCast(1 + bytes / 1024);
}

pub const Suppressed = struct { key: Key, entries: u64 };

const milli = 1000;

pub const Limiter = struct {
    options: Options,
    count: usize = 0,
    slots: [table_len]Slot = undefined,
    /// Shared by the senders the table has no room for.
    overflow: Slot,

    pub const table_len = 256;
    /// How long suppressed entries are gathered before they are reported.
    pub const report_ns = 5 * std.time.ns_per_s;

    const Slot = struct {
        key: Key,
        /// Thousandths of a unit.
        level: u64,
        updated: u64,
        suppressed: u64 = 0,
        since: u64 = 0,
    };

    pub fn init(options: Options) Limiter {
        return .{
            .options = options,
            .overflow = .{ .key = .{ .kind = .other, .id = 0 }, .level = @as(u64, options.burst) * milli, .updated = 0 },
        };
    }

    /// Whether an entry costing `units` may be stored. `now` is monotonic, in nanoseconds.
    pub fn allow(l: *Limiter, key: Key, units: u32, now: u64) bool {
        const s = l.slot(key, now);
        l.refill(s, now);
        const price = @as(u64, units) * milli;
        if (s.level >= price) {
            s.level -= price;
            return true;
        }
        if (s.suppressed == 0) s.since = now;
        s.suppressed += 1;
        return false;
    }

    fn refill(l: *const Limiter, s: *Slot, now: u64) void {
        const full = @as(u64, l.options.burst) * milli;
        const elapsed = now -| s.updated;
        const gain = @as(u128, elapsed) * l.options.per_second * milli / std.time.ns_per_s;
        // Time too short for a thousandth of a unit is kept for the next call.
        if (gain == 0) return;
        s.level = @intCast(@min(full, s.level + gain));
        s.updated = now;
    }

    fn slot(l: *Limiter, key: Key, now: u64) *Slot {
        for (l.slots[0..l.count]) |*s| if (s.key.eql(key)) return s;
        const fresh: Slot = .{ .key = key, .level = @as(u64, l.options.burst) * milli, .updated = now };
        if (l.count < table_len) {
            l.slots[l.count] = fresh;
            l.count += 1;
            return &l.slots[l.count - 1];
        }
        // A sender whose bucket is full again and who has nothing to report loses nothing by
        // being forgotten.
        for (&l.slots) |*s| {
            l.refill(s, now);
            if (s.suppressed == 0 and s.level == @as(u64, l.options.burst) * milli) {
                s.* = fresh;
                return s;
            }
        }
        return &l.overflow;
    }

    /// The next sender with entries suppressed at least `report_ns` ago (any, with `all`), whose
    /// count is then reset.
    pub fn report(l: *Limiter, now: u64, all: bool) ?Suppressed {
        for (l.slots[0..l.count]) |*s| if (due(s, now, all)) |r| return r;
        return due(&l.overflow, now, all);
    }

    fn due(s: *Slot, now: u64, all: bool) ?Suppressed {
        if (s.suppressed == 0 or (!all and now -| s.since < report_ns)) return null;
        defer s.suppressed = 0;
        return .{ .key = s.key, .entries = s.suppressed };
    }

    pub fn pending(l: *const Limiter) bool {
        for (l.slots[0..l.count]) |s| if (s.suppressed != 0) return true;
        return l.overflow.suppressed != 0;
    }
};
