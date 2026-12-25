//! A token bucket per sender, in a table of fixed size. An entry costs one unit plus one per
//! KiB, so the space a sender can fill per second is bounded for small messages and large ones.
//! A second bucket, filled over a day, bounds how much of the log a sender can hold.
const std = @import("std");

pub const Options = struct {
    /// Units a sender may use at once.
    burst: u32 = 10_000,
    /// Units a sender gets back each second.
    per_second: u32 = 500,
    /// Bytes of the log a sender may fill per day, and at once. 0: no such limit.
    per_day: u64 = 0,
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

pub const Suppressed = struct { key: Key, entries: u64, limit: enum { rate, day } };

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
    /// The same for a sender that has used up its day's space.
    pub const day_report_ns = std.time.ns_per_hour;
    /// Space kept for the reports themselves, which count as the sender's.
    pub const report_cost = 1024;

    const Slot = struct {
        key: Key,
        /// Thousandths of a unit.
        level: u64,
        updated: u64,
        /// Thousandths of a byte.
        space: u64,
        space_updated: u64,
        /// Entries refused by either limit, and when the first was.
        suppressed: u64 = 0,
        since: u64 = 0,
        refused: u64 = 0,
        refused_since: u64 = 0,
    };

    fn fresh(options: Options, key: Key, now: u64) Slot {
        return .{
            .key = key,
            .level = @as(u64, options.burst) * milli,
            .updated = now,
            .space = options.per_day *| milli,
            .space_updated = now,
        };
    }

    pub fn init(options: Options) Limiter {
        return .{
            .options = options,
            .overflow = fresh(options, .{ .kind = .other, .id = 0 }, 0),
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

    /// Whether an entry may take `bytes` of the log, of the sender's space for a day.
    pub fn take(l: *Limiter, key: Key, bytes: u64, now: u64) bool {
        if (l.options.per_day == 0) return true;
        const s = l.slot(key, now);
        l.refill(s, now);
        const price = bytes *| milli;
        if (s.space >= price +| report_cost * milli) {
            s.space -= price;
            return true;
        }
        if (s.refused == 0) s.refused_since = now;
        s.refused += 1;
        return false;
    }

    fn refill(l: *const Limiter, s: *Slot, now: u64) void {
        const space = @as(u128, now -| s.space_updated) * l.options.per_day * milli / std.time.ns_per_day;
        if (space != 0) {
            s.space = @intCast(@min(l.options.per_day *| milli, s.space + space));
            s.space_updated = now;
        }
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
        if (l.count < table_len) {
            l.slots[l.count] = fresh(l.options, key, now);
            l.count += 1;
            return &l.slots[l.count - 1];
        }
        // A sender whose buckets are full again and who has nothing to report loses nothing by
        // being forgotten.
        for (&l.slots) |*s| {
            l.refill(s, now);
            if (s.suppressed == 0 and s.refused == 0 and s.level == @as(u64, l.options.burst) * milli and s.space == l.options.per_day *| milli) {
                s.* = fresh(l.options, key, now);
                return s;
            }
        }
        return &l.overflow;
    }

    /// The next sender with entries suppressed at least `report_ns` ago (any, with `all`), whose
    /// count is then reset.
    pub fn report(l: *Limiter, now: u64, all: bool) ?Suppressed {
        for (l.slots[0..l.count]) |*s| if (l.due(s, now, all)) |r| return r;
        return l.due(&l.overflow, now, all);
    }

    fn due(l: *const Limiter, s: *Slot, now: u64, all: bool) ?Suppressed {
        const rate = s.suppressed != 0 and (all or now -| s.since >= report_ns);
        const day = s.refused != 0 and (all or now -| s.refused_since >= day_report_ns);
        if (!rate and !day) return null;
        if (l.options.per_day != 0) {
            l.refill(s, now);
            if (!all and s.space < report_cost * milli) return null;
            s.space -|= report_cost * milli;
        }
        const count = if (rate) &s.suppressed else &s.refused;
        defer count.* = 0;
        return .{ .key = s.key, .entries = count.*, .limit = if (rate) .rate else .day };
    }

    pub fn pending(l: *const Limiter) bool {
        for (l.slots[0..l.count]) |s| if (s.suppressed != 0 or s.refused != 0) return true;
        return l.overflow.suppressed != 0 or l.overflow.refused != 0;
    }
};
