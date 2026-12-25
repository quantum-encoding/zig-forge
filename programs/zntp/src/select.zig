//! Which servers to believe (RFC 5905 §11.2): the intersection algorithm finds a majority whose
//! error intervals agree, clustering drops the outliers among them, and the rest are averaged.

const std = @import("std");

pub const max_candidates = 16;
/// Clustering stops at this many survivors.
pub const min_clustered = 3;
/// Weight of one stratum against root distance when ranking, seconds.
const max_distance: f64 = 1;

pub const Candidate = struct {
    id: usize,
    /// Offset from any reference common to all candidates, seconds.
    offset: f64,
    /// Root synchronization distance: the most this server can be wrong by, seconds.
    distance: f64,
    jitter: f64,
    stratum: u8,
};

pub const Selection = struct {
    offset: f64,
    jitter: f64,
    /// Distance of the best survivor.
    distance: f64,
    /// Bit per candidate id: in the majority.
    truechimers: u16,
    /// Bit per candidate id: averaged into the result.
    survivors: u16,
};

const Edge = struct {
    at: f64,
    kind: enum(u2) { low, mid, high },

    /// Lows first at equal positions, so intervals that only touch still intersect.
    fn before(_: void, a: Edge, b: Edge) bool {
        if (a.at != b.at) return a.at < b.at;
        return @intFromEnum(a.kind) < @intFromEnum(b.kind);
    }
};

/// The interval a strict majority of candidates agrees on.
pub fn intersect(list: []const Candidate) ?[2]f64 {
    const m = list.len;
    std.debug.assert(m <= max_candidates);
    var buf: [max_candidates * 3]Edge = undefined;
    for (list, 0..) |c, i| {
        buf[i * 3] = .{ .at = c.offset - c.distance, .kind = .low };
        buf[i * 3 + 1] = .{ .at = c.offset, .kind = .mid };
        buf[i * 3 + 2] = .{ .at = c.offset + c.distance, .kind = .high };
    }
    const edges = buf[0 .. m * 3];
    std.sort.insertion(Edge, edges, {}, Edge.before);

    var falsetickers: usize = 0;
    while (2 * falsetickers < m) : (falsetickers += 1) {
        const need = m - falsetickers;
        var outside: usize = 0;
        var low: ?f64 = null;
        var high: ?f64 = null;

        var depth: usize = 0;
        for (edges) |e| switch (e.kind) {
            .low => {
                depth += 1;
                if (depth >= need) {
                    low = e.at;
                    break;
                }
            },
            .mid => outside += 1,
            .high => depth -= 1,
        };
        depth = 0;
        var i = edges.len;
        while (i > 0) {
            i -= 1;
            switch (edges[i].kind) {
                .high => {
                    depth += 1;
                    if (depth >= need) {
                        high = edges[i].at;
                        break;
                    }
                },
                .mid => outside += 1,
                .low => depth -= 1,
            }
        }
        const l = low orelse continue;
        const h = high orelse continue;
        if (outside <= falsetickers and l <= h) return .{ l, h };
    }
    return null;
}

/// Null when no majority agrees, or fewer than `min_agree` servers are in it.
pub fn select(list: []const Candidate, min_agree: usize) ?Selection {
    if (list.len == 0) return null;
    const range = intersect(list) orelse return null;

    var v: [max_candidates]Candidate = undefined;
    var n: usize = 0;
    var truechimers: u16 = 0;
    for (list) |c| {
        if (c.offset < range[0] or c.offset > range[1]) continue;
        var i = n;
        while (i > 0 and rank(v[i - 1]) > rank(c)) : (i -= 1) v[i] = v[i - 1];
        v[i] = c;
        n += 1;
        truechimers |= bit(c.id);
    }
    if (n == 0 or n < min_agree) return null;

    while (n > min_clustered) {
        var worst: usize = 0;
        var worst_jitter: f64 = -1;
        var least_jitter = std.math.inf(f64);
        for (v[0..n], 0..) |a, i| {
            var sum: f64 = 0;
            for (v[0..n]) |b| sum += (a.offset - b.offset) * (a.offset - b.offset);
            const s = @sqrt(sum / @as(f64, @floatFromInt(n - 1)));
            if (s >= worst_jitter) {
                worst_jitter = s;
                worst = i;
            }
            least_jitter = @min(least_jitter, a.jitter);
        }
        if (worst_jitter < least_jitter) break;
        for (worst..n - 1) |i| v[i] = v[i + 1];
        n -= 1;
    }

    var sum: f64 = 0;
    var weights: f64 = 0;
    var spread: f64 = 0;
    var survivors: u16 = 0;
    for (v[0..n]) |c| {
        const w = 1 / @max(c.distance, 1e-9);
        weights += w;
        sum += w * (c.offset - v[0].offset);
        spread += w * (c.offset - v[0].offset) * (c.offset - v[0].offset);
        survivors |= bit(c.id);
    }
    return .{
        .offset = v[0].offset + sum / weights,
        .jitter = @sqrt(spread / weights + v[0].jitter * v[0].jitter),
        .distance = v[0].distance,
        .truechimers = truechimers,
        .survivors = survivors,
    };
}

fn rank(c: Candidate) f64 {
    return max_distance * @as(f64, @floatFromInt(c.stratum)) + c.distance;
}

fn bit(id: usize) u16 {
    return @as(u16, 1) << @intCast(id);
}
