//! How often one account may try its password. An attempt is counted before the password is
//! looked at, so that many at once, or ones that are killed, count too, and only one can be under
//! way. The times are of a clock that runs from boot, through sleep, and that nobody can set.
//!
//! The same record says how much of what an account was refused has been written to the log, so
//! that being refused over and over fills no log and leaves no gap that is not owned up to.

const std = @import("std");
const s = std.time.ns_per_s;

/// Between two attempts.
pub const delay: u64 = 3 * s;
/// Attempts before the waits grow.
pub const free = 5;
pub const first_lock: u64 = 30 * s;
pub const longest_lock: u64 = 900 * s;
/// Attempts are forgotten after this long without another.
pub const memory: u64 = 3600 * s;

/// Refusals that are logged one by one in each `window`; after that only their number is.
pub const logged_refusals = 10;
pub const window: u64 = 3600 * s;
/// What the commands of one account may add to the log in each `window`.
pub const log_share = 1 << 20;

pub const size = 128;
const magic = "zsudo\x00\x00\x04".*;

pub const Say = union(enum) {
    /// Log it as it is.
    whole,
    /// Log only that there have been this many since the window began.
    number: u32,
    nothing,
};

/// A terminal session. The kernel uses the numbers again, but not with the same start.
pub const Session = struct {
    /// 0: none.
    id: u32 = 0,
    /// When its first process started, in the kernel's ticks since boot; 0 if that is not known.
    start: u64 = 0,

    fn same(a: Session, b: Session) bool {
        return a.id == b.id and (a.start == b.start or a.start == 0 or b.start == 0);
    }
};

pub const Record = struct {
    failures: u32 = 0,
    last: u64 = 0,
    until: u64 = 0,
    /// Attempts and refusals that no entry in the log tells of yet.
    untold: u32 = 0,
    /// Refusals since `since`.
    refusals: u32 = 0,
    since: u64 = 0,
    /// Bytes of log since `log_since`.
    logged: u32 = 0,
    log_since: u64 = 0,
    /// Password prompts that somebody else broke off since the last right password.
    broken: u32 = 0,
    /// The sessions in which that was.
    places: [4]Session = @splat(.{}),
    /// It was in more of them. Then nothing but a restart clears it.
    more: bool = false,

    /// Nanoseconds before the next attempt; 0: now.
    pub fn wait(r: Record, now: u64) u64 {
        return r.until -| now;
    }

    pub fn count(r: *Record, now: u64) void {
        if (now -| r.last >= memory) r.failures = 0;
        r.failures +|= 1;
        r.untold +|= 1;
        r.last = now;
        r.until = now + if (r.failures < free) delay else @min(longest_lock, first_lock << @intCast(@min(r.failures - free, 10)));
    }

    /// Somebody broke off a prompt in this session.
    pub fn breakOff(r: *Record, here: Session) void {
        r.broken +|= 1;
        for (&r.places) |*p| {
            if (p.id != 0 and p.same(here)) return;
            if (p.id == 0) {
                p.* = here;
                return;
            }
        }
        r.more = true;
    }

    /// The password was right. What the log has yet to tell stays, and so do prompts that were
    /// broken off, if it was in the session of one: whoever did that can have hidden the message.
    pub fn clear(r: *Record, here: Session) void {
        r.failures = 0;
        r.last = 0;
        r.until = 0;
        for (r.places) |p| if (p.id != 0 and p.same(here)) return;
        if (r.more or here.id == 0) return;
        r.broken = 0;
        r.places = @splat(.{});
    }

    /// Count a refusal, and say how to log it. `counted`: `count` has been called for it.
    pub fn refuse(r: *Record, now: u64, counted: bool) Say {
        if (now -| r.since >= window or r.since == 0) {
            r.since = @max(now, 1);
            r.refusals = 0;
        }
        r.refusals +|= 1;
        if (!counted) r.untold +|= 1;
        if (r.refusals <= logged_refusals) return .whole;
        var n: u32 = 100;
        while (n < r.refusals and n < 1_000_000_000) n *= 10;
        return if (n == r.refusals) .{ .number = n } else .nothing;
    }

    /// Whether an entry of `bytes` for a command still fits into the account's share, which it
    /// then takes from.
    pub fn spend(r: *Record, now: u64, bytes: usize) bool {
        if (now -| r.log_since >= window or r.log_since == 0) {
            r.log_since = @max(now, 1);
            r.logged = 0;
        }
        if (bytes > log_share - @min(r.logged, log_share)) return false;
        r.logged += @intCast(bytes);
        return true;
    }

    /// Everything so far is in the log.
    pub fn told(r: *Record) void {
        r.untold = 0;
    }

    pub fn encode(r: Record) [size]u8 {
        var b: [size]u8 = @splat(0);
        b[0..8].* = magic;
        std.mem.writeInt(u32, b[8..12], r.failures, .little);
        std.mem.writeInt(u32, b[12..16], r.broken, .little);
        std.mem.writeInt(u64, b[16..24], r.last, .little);
        std.mem.writeInt(u64, b[24..32], r.until, .little);
        std.mem.writeInt(u32, b[32..36], r.untold, .little);
        std.mem.writeInt(u32, b[36..40], r.refusals, .little);
        std.mem.writeInt(u64, b[40..48], r.since, .little);
        std.mem.writeInt(u64, b[48..56], r.log_since, .little);
        std.mem.writeInt(u32, b[56..60], r.logged, .little);
        b[60] = @intFromBool(r.more);
        for (r.places, 0..) |p, i| {
            std.mem.writeInt(u32, b[64 + 12 * i ..][0..4], p.id, .little);
            std.mem.writeInt(u64, b[68 + 12 * i ..][0..8], p.start, .little);
        }
        return b;
    }

    /// What is not a record locks as if the free attempts were used up. Times from a clock
    /// that was ahead are brought back to this one's.
    pub fn decode(b: []const u8, now: u64) Record {
        if (b.len != size or !std.mem.eql(u8, b[0..8], &magic) or b[60] > 1 or !std.mem.allEqual(u8, b[61..64], 0) or !std.mem.allEqual(u8, b[112..128], 0))
            return .{ .failures = free, .last = now, .until = now + first_lock };
        return .{
            .failures = std.mem.readInt(u32, b[8..12], .little),
            .broken = std.mem.readInt(u32, b[12..16], .little),
            .last = @min(std.mem.readInt(u64, b[16..24], .little), now),
            .until = @min(std.mem.readInt(u64, b[24..32], .little), now + longest_lock),
            .untold = std.mem.readInt(u32, b[32..36], .little),
            .refusals = std.mem.readInt(u32, b[36..40], .little),
            .since = @min(std.mem.readInt(u64, b[40..48], .little), now),
            .log_since = @min(std.mem.readInt(u64, b[48..56], .little), now),
            .logged = std.mem.readInt(u32, b[56..60], .little),
            .more = b[60] == 1,
            .places = places: {
                var p: [4]Session = undefined;
                for (&p, 0..) |*x, i| x.* = .{ .id = std.mem.readInt(u32, b[64 + 12 * i ..][0..4], .little), .start = std.mem.readInt(u64, b[68 + 12 * i ..][0..8], .little) };
                break :places p;
            },
        };
    }
};

const testing = std.testing;

test "three seconds, then thirty from the fifth, doubling to fifteen minutes" {
    var r: Record = .{};
    var now: u64 = 5 * s;
    for ([_]u64{ 3, 3, 3, 3, 30, 60, 120, 240, 480, 900, 900, 900 }) |w| {
        try testing.expectEqual(0, r.wait(now));
        r.count(now);
        try testing.expectEqual(w * s, r.wait(now));
        try testing.expectEqual(1, r.wait(now + w * s - 1));
        r = .decode(&r.encode(), now);
        now += w * s;
    }
    now += memory - 900 * s - 1;
    r.count(now);
    try testing.expectEqual(900 * s, r.wait(now));
    now += memory;
    r.count(now);
    try testing.expectEqual(3 * s, r.wait(now));
    r.failures = std.math.maxInt(u32);
    r.count(now);
    try testing.expectEqual(900 * s, r.wait(now));
}

test "damaged and foreign records" {
    const now = 1000 * s;
    var r: Record = .{};
    r.count(now);
    const good = r.encode();
    try testing.expectEqual(1, Record.decode(&good, now).failures);
    r.count(now);
    try testing.expectEqual(30 * s, Record.decode("", now).wait(now));
    try testing.expectEqual(30 * s, Record.decode(good[0..127], now).wait(now));
    for ([_]usize{ 0, 7, 61, 63, 112, 127 }) |i| {
        var b = good;
        b[i] ^= 1;
        try testing.expectEqual(30 * s, Record.decode(&b, now).wait(now));
    }
    // Written when the machine had been up for longer.
    const old: Record = .{ .failures = 2, .last = 1 << 60, .until = 1 << 60 };
    const d = Record.decode(&old.encode(), now);
    try testing.expectEqual(900 * s, d.wait(now));
    try testing.expectEqual(now, d.last);
}

test "refusals: ten in full, then at 100, 1000 and so on, for each hour" {
    var r: Record = .{};
    var now: u64 = 50 * s;
    var full: usize = 0;
    var numbers: usize = 0;
    for (1..100_001) |i| {
        switch (r.refuse(now, false)) {
            .whole => full += 1,
            .number => |n| {
                numbers += 1;
                try testing.expectEqual(i, n);
            },
            .nothing => {},
        }
        if (i % 1000 == 0) r = .decode(&r.encode(), now);
    }
    try testing.expectEqual(10, full);
    try testing.expectEqual(4, numbers); // 100, 1000, 10000, 100000
    try testing.expectEqual(100_000, r.untold);
    // Neither the right password nor an entry in the log starts the hour again.
    r.clear(.{ .id = 1 });
    r.told();
    try testing.expectEqual(Say.nothing, r.refuse(now, false));
    now += window - 1;
    try testing.expectEqual(Say.nothing, r.refuse(now, false));
    now += 1;
    try testing.expectEqual(Say.whole, r.refuse(now, false));
    r.refusals = std.math.maxInt(u32);
    try testing.expectEqual(Say.nothing, r.refuse(now, false));
}

test "what is counted and not logged is not forgotten" {
    var r: Record = .{};
    r.count(s);
    r.count(2 * s);
    try testing.expectEqual(2, r.untold);
    _ = r.refuse(2 * s, true);
    try testing.expectEqual(2, r.untold);
    _ = r.refuse(2 * s, false);
    r.clear(.{ .id = 1 });
    try testing.expectEqual(3, (Record.decode(&r.encode(), 3 * s)).untold);
    try testing.expectEqual(0, r.wait(3 * s));
    r.told();
    try testing.expectEqual(0, r.untold);
}

test "each hour's share of the log" {
    var r: Record = .{};
    var now: u64 = 9 * s;
    var n: usize = 0;
    while (r.spend(now, 60_000)) : (n += 1) r = .decode(&r.encode(), now);
    try testing.expectEqual(log_share / 60_000, n);
    // What still fits is still taken, to the last byte.
    try testing.expect(r.spend(now, log_share % 60_000));
    try testing.expect(!r.spend(now, 1));
    r.clear(.{ .id = 1 });
    r.told();
    now += window - 1;
    try testing.expect(!r.spend(now, 1));
    now += 1;
    try testing.expect(r.spend(now, 1));
    try testing.expect(!r.spend(now, log_share));
    r.logged = std.math.maxInt(u32);
    try testing.expect(!r.spend(now, 1));
}

test "prompts that were broken off are remembered until the right password in another session" {
    const a: Session = .{ .id = 100, .start = 5 };
    const b: Session = .{ .id = 200, .start = 6 };
    var r: Record = .{};
    r.breakOff(a);
    r.breakOff(b);
    r.breakOff(a);
    r = .decode(&r.encode(), s);
    try testing.expectEqual(3, r.broken);
    // Neither of the two, nor one that is not known well enough.
    for ([_]Session{ a, b, .{ .id = 100 }, .{} }) |x| {
        r.clear(x);
        try testing.expectEqual(3, r.broken);
    }
    // The same number, but a later session.
    r.clear(.{ .id = 100, .start = 7 });
    try testing.expectEqual(Record{}, r);
    // Too many to keep: none is forgotten.
    for (1..6) |i| r.breakOff(.{ .id = @intCast(i), .start = 1 });
    r = .decode(&r.encode(), s);
    try testing.expect(r.more);
    r.clear(.{ .id = 900, .start = 1 });
    try testing.expectEqual(5, r.broken);
    // It never keeps anybody from trying.
    try testing.expectEqual(0, r.wait(s));
}
