//! When to renew: what the server suggests (RFC 9773 section 4.2), and without that, when a
//! third of the certificate's life is left.

const std = @import("std");
const tls = @import("zig_tls");
const x509 = @import("x509.zig");
const Client = @import("client.zig").Client;

/// Bounds on how often the server is asked, whatever Retry-After says (section 4.3.2).
pub const min_check_s = 60;
pub const max_check_s = 24 * 60 * 60;

pub const Decision = union(enum) {
    renew,
    /// Seconds until the question is worth asking again.
    wait: u64,
};

/// The rule for one certificate. Whatever the server suggests, no certificate gets into the
/// last tenth of its life. `next_look`: see `bySuggestion`.
pub fn decide(leaf: *const x509.Leaf, info: ?Client.RenewalInfo, now: i64, next_look: ?i64, entropy: tls.Entropy) Decision {
    const last = byAge(leaf, 10, now, next_look);
    const i = info orelse return byAge(leaf, 3, now, next_look);
    if (last == .renew) return .renew;
    return switch (bySuggestion(i, now, next_look, entropy)) {
        .renew => .renew,
        .wait => |s| .{ .wait = @min(s, last.wait) },
    };
}

/// Due when one part in `part` of its life is left.
fn byAge(leaf: *const x509.Leaf, part: i64, now: i64, next_look: ?i64) Decision {
    const due = leaf.not_after - @divTrunc(leaf.not_after - leaf.not_before, part);
    if (now >= due) return .renew;
    if (next_look) |next| if (due <= next) return .renew;
    return .{ .wait = clamp(@intCast(due - now)) };
}

/// A random time in the window is picked at each call, so many certificates do not all come at
/// once. `next_look` is when the caller would ask again by itself, for a caller that cannot
/// wake up at a time of its choosing; null for one that can.
fn bySuggestion(info: Client.RenewalInfo, now: i64, next_look: ?i64, entropy: tls.Entropy) Decision {
    const picked = info.start + @as(i64, @intCast(uniform(entropy, @intCast(info.end - info.start))));
    if (picked <= now) return .renew;
    if (next_look) |next| if (picked <= next) return .renew;
    return .{ .wait = @min(clamp(@intCast(picked - now)), clamp(info.ask_again)) };
}

fn clamp(s: u64) u64 {
    return std.math.clamp(s, min_check_s, max_check_s);
}

/// 0 to `n` - 1, `n` not zero. The bias of 64 bits against a window of seconds does not matter.
fn uniform(entropy: tls.Entropy, n: u64) u64 {
    var b: [8]u8 = undefined;
    entropy.fill(&b);
    return std.mem.readInt(u64, &b, .little) % n;
}

/// How long to leave a server alone after `failures` attempts in a row went wrong: an hour, two,
/// four, up to a day, or as long as the server asked for. Between nine and eleven tenths of it.
pub fn backoff(failures: u32, retry_after: ?u64, entropy: tls.Entropy) u64 {
    const base = @min(@as(u64, 3600) << @intCast(@min(failures -| 1, 5)), max_check_s);
    const s = @max(base, @min(retry_after orelse 0, 7 * max_check_s));
    return s - s / 10 + uniform(entropy, s / 5);
}

const testing = std.testing;

fn fixed(ctx: ?*anyopaque, out: []u8) void {
    const v: *const u64 = @ptrCast(@alignCast(ctx.?));
    std.mem.writeInt(u64, out[0..8], v.*, .little);
}

test byAge {
    const leaf: x509.Leaf = .{ .serial = "", .authority_key_id = "", .not_before = 1000, .not_after = 1000 + 900_000 };
    try testing.expectEqual(Decision{ .wait = 600_000 - 599_000 }, byAge(&leaf, 3, 600_000, null));
    try testing.expectEqual(Decision{ .wait = max_check_s }, byAge(&leaf, 3, 1000, null));
    try testing.expectEqual(Decision{ .wait = min_check_s }, byAge(&leaf, 3, 600_999, null));
    try testing.expectEqual(Decision.renew, byAge(&leaf, 3, 601_000, null));
    try testing.expectEqual(Decision.renew, byAge(&leaf, 3, 1000, 601_000));
}

test decide {
    var v: u64 = 0;
    const e: tls.Entropy = .{ .ctx = &v, .fillFn = fixed };
    const leaf: x509.Leaf = .{ .serial = "", .authority_key_id = "", .not_before = 0, .not_after = 1_000_000 };
    // The server wants it later than its last tenth, at 900,000.
    const info: Client.RenewalInfo = .{ .start = 990_000, .end = 999_000, .ask_again = 80_000, .explanation_url = null };
    try testing.expectEqual(Decision{ .wait = 80_000 }, decide(&leaf, info, 700_000, null, e));
    try testing.expectEqual(Decision{ .wait = 50_000 }, decide(&leaf, info, 850_000, null, e));
    try testing.expectEqual(Decision.renew, decide(&leaf, info, 900_000, null, e));
    try testing.expectEqual(Decision.renew, decide(&leaf, null, 700_000, null, e));
    // Or at once: the certificate may be about to be revoked.
    try testing.expectEqual(Decision.renew, decide(&leaf, .{ .start = 1, .end = 2, .ask_again = 1, .explanation_url = null }, 10, null, e));
}

test bySuggestion {
    var v: u64 = 50;
    const e: tls.Entropy = .{ .ctx = &v, .fillFn = fixed };
    const info: Client.RenewalInfo = .{ .start = 100_000, .end = 100_100, .ask_again = 21_600, .explanation_url = null };
    try testing.expectEqual(Decision.renew, bySuggestion(info, 100_050, null, e));
    try testing.expectEqual(Decision{ .wait = 100 }, bySuggestion(info, 99_950, null, e));
    try testing.expectEqual(Decision{ .wait = 21_600 }, bySuggestion(info, 0, null, e));
    // One that wakes up at noon every day must not sleep past the chosen moment.
    try testing.expectEqual(Decision.renew, bySuggestion(info, 99_000, 100_050, e));
    try testing.expectEqual(Decision{ .wait = 1050 }, bySuggestion(info, 99_000, 100_049, e));
    v = 100; // wraps to the start
    try testing.expectEqual(Decision.renew, bySuggestion(info, 100_000, null, e));
}

test backoff {
    var v: u64 = 0;
    const e: tls.Entropy = .{ .ctx = &v, .fillFn = fixed };
    try testing.expectEqual(3240, backoff(1, null, e));
    try testing.expectEqual(6480, backoff(2, null, e));
    try testing.expectEqual(77_760, backoff(4_000_000, null, e));
    try testing.expectEqual(90_000, backoff(1, 100_000, e));
    v = 719;
    try testing.expectEqual(3240 + 719, backoff(1, null, e));
}
