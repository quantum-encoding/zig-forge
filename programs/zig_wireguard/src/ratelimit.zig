//! Handshake rate limit per source address, used once a source has proved its address with a
//! cookie: 20 per second with bursts of 5, as the kernel and wireguard-go do. The table is
//! fixed in size, so a flood cannot make it grow.

const std = @import("std");
const wire = @import("wire.zig");

pub const RateLimiter = struct {
    entries: []Entry,
    /// Keeps an attacker from choosing addresses that share a slot with someone else's.
    key: [16]u8,

    const cost = wire.second / 20;
    const max_tokens = cost * 5;
    /// An address silent this long has all its tokens back, so its slot can be reused.
    const idle = wire.second;

    const Entry = struct { source: [8]u8 = @splat(0), v6: bool = false, tokens: u64 = 0, last: ?u64 = null };

    pub fn init(gpa: std.mem.Allocator, size: usize, key: [16]u8) error{OutOfMemory}!RateLimiter {
        const entries = try gpa.alloc(Entry, @max(size, 1));
        @memset(entries, .{});
        return .{ .entries = entries, .key = key };
    }

    pub fn deinit(r: *RateLimiter, gpa: std.mem.Allocator) void {
        gpa.free(r.entries);
        r.* = undefined;
    }

    pub fn allow(r: *RateLimiter, now: u64, from: wire.Endpoint) bool {
        // An IPv6 host usually controls its whole /64, so that is what is counted.
        var source: [8]u8 = @splat(0);
        switch (from) {
            .v4 => |v| source[0..4].* = v.addr,
            .v6 => |v| source = v.addr[0..8].*,
        }
        const v6 = from == .v6;
        const Sip = std.crypto.auth.siphash.SipHash64(2, 4);
        const slot: usize = @intCast(Sip.toInt(&(source ++ [_]u8{@intFromBool(v6)}), &r.key) % r.entries.len);
        const e = &r.entries[slot];
        const same = e.last != null and e.v6 == v6 and std.mem.eql(u8, &e.source, &source);
        if (!same) {
            // Someone else's live slot: refuse, or alternating sources would reset each other.
            if (e.last) |last| if (now -| last < idle) return false;
            e.* = .{ .source = source, .v6 = v6, .tokens = max_tokens - cost, .last = now };
            return true;
        }
        e.tokens = @min(e.tokens + @min(now -| e.last.?, max_tokens), max_tokens);
        e.last = now;
        if (e.tokens < cost) return false;
        e.tokens -= cost;
        return true;
    }
};
