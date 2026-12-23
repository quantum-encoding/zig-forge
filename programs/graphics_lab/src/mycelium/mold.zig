//! Slime mould on the CPU (after Jeff Jones, 2010). Each agent smells the trail ahead, left and
//! right, turns toward the strongest, takes a step and leaves a drop. The trail spreads and
//! fades. Three kinds follow their own trail and avoid the others'. `mycelium.metal` does the
//! same on the GPU.

const std = @import("std");
const Pool = @import("../stage.zig").Pool;

pub const V4 = @Vector(4, f32);

pub const Agent = extern struct { x: f32, y: f32, heading: f32, kind: u32 };

pub const Rules = extern struct {
    look: [3][4]f32,
    light: [3][4]f32,
    ground: [4]f32,
    pointer: [2]f32 = .{ 0, 0 },
    pull: f32 = 0,
    reach: f32 = 1,
    keep: f32,
    spread: f32,
    width: u32,
    height: u32,
    agents: u32,
    frame: u32 = 0,
};

/// The memory both processors use. The trail is read from one buffer and written to the other.
pub const Field = struct {
    agents: []Agent,
    trail: [][4]f32,
    next: [][4]f32,
    drops: []u32,
};

fn scramble(x: u32) u32 {
    var h = x;
    h = (h ^ (h >> 16)) *% 0x45d9f3b;
    h = (h ^ (h >> 16)) *% 0x45d9f3b;
    return h ^ (h >> 16);
}

inline fn wrap(x: f32, size: f32) f32 {
    return x - @floor(x / size) * size;
}

const Job = struct { f: *const Field, r: *const Rules };
const chunk = 4096;

pub fn step(pool: *Pool, f: *const Field, r: *const Rules) void {
    const j = Job{ .f = f, .r = r };
    pool.run((r.agents + chunk - 1) / chunk, j, crawl);
    pool.run(r.height, j, settle);
}

fn crawl(j: Job, part: usize) void {
    @setFloatMode(.optimized);
    const r = j.r;
    const w: f32 = @floatFromInt(r.width);
    const h: f32 = @floatFromInt(r.height);
    const first = part * chunk;
    for (j.f.agents[first..@min(first + chunk, r.agents)], first..) |*a, i| {
        const l = r.look[a.kind];
        const ahead = smell(j, a, a.heading, l[1]);
        const left = smell(j, a, a.heading - l[0], l[1]);
        const right = smell(j, a, a.heading + l[0], l[1]);
        const chance = @as(f32, @floatFromInt(scramble(@as(u32, @intCast(i)) +% r.frame *% 0x9e3779b1) >> 8)) / 16777216.0;
        if (ahead < left and ahead < right) {
            a.heading += if (chance < 0.5) -l[2] else l[2];
        } else if (left > right) {
            a.heading -= l[2] * (0.4 + 0.6 * chance);
        } else if (right > left) {
            a.heading += l[2] * (0.4 + 0.6 * chance);
        }
        const tx = r.pointer[0] - a.x;
        const ty = r.pointer[1] - a.y;
        const d = @sqrt(tx * tx + ty * ty);
        if (r.pull != 0 and d < r.reach and d > 1) {
            var turn = std.math.atan2(ty, tx) - a.heading;
            turn -= std.math.tau * @round(turn / std.math.tau);
            a.heading += turn * r.pull * (1 - d / r.reach);
        }
        a.x = @min(wrap(a.x + l[3] * @cos(a.heading), w), w - 0.001);
        a.y = @min(wrap(a.y + l[3] * @sin(a.heading), h), h - 0.001);
        const at = @as(usize, @intFromFloat(a.y)) * r.width + @as(usize, @intFromFloat(a.x));
        // Agents on other threads may drop here at the same moment.
        _ = @atomicRmw(u32, &j.f.drops[at * 3 + a.kind], .Add, 1, .monotonic);
    }
}

/// What an agent smells: its own kind's trail, less the others'.
inline fn smell(j: Job, a: *const Agent, heading: f32, reach: f32) f32 {
    const r = j.r;
    const x = wrap(a.x + reach * @cos(heading), @floatFromInt(r.width));
    const y = wrap(a.y + reach * @sin(heading), @floatFromInt(r.height));
    const i = @min(@as(usize, @intFromFloat(y)), r.height - 1) * r.width + @min(@as(usize, @intFromFloat(x)), r.width - 1);
    const t = j.f.trail[i];
    return t[a.kind] * 1.7 - (t[0] + t[1] + t[2]) * 0.7;
}

fn settle(j: Job, y: usize) void {
    @setFloatMode(.optimized);
    const r = j.r;
    const w: usize = r.width;
    const up = j.f.trail[((y + r.height - 1) % r.height) * w ..][0..w];
    const mid = j.f.trail[y * w ..][0..w];
    const down = j.f.trail[((y + 1) % r.height) * w ..][0..w];
    const out = j.f.next[y * w ..][0..w];
    const drops = j.f.drops[y * w * 3 ..][0 .. w * 3];
    // Each column's sum is used three times on the way across.
    var before = column(up, mid, down, w - 1);
    var here = column(up, mid, down, 0);
    for (out, 0..) |*o, x| {
        const after = column(up, mid, down, if (x + 1 == w) 0 else x + 1);
        const mine: V4 = mid[x];
        const blur = (before + here + after) * @as(V4, @splat(1.0 / 9.0));
        const d = drops[x * 3 ..][0..3];
        const fresh = V4{ @floatFromInt(d[0]), @floatFromInt(d[1]), @floatFromInt(d[2]), 0 };
        d.* = @splat(0);
        o.* = @min((mine + (blur - mine) * @as(V4, @splat(r.spread)) + fresh * @as(V4, @splat(0.22))) * @as(V4, @splat(r.keep)), @as(V4, @splat(24)));
        before = here;
        here = after;
    }
}

inline fn column(a: []const [4]f32, b: []const [4]f32, c: []const [4]f32, x: usize) V4 {
    return @as(V4, a[x]) + @as(V4, b[x]) + @as(V4, c[x]);
}

pub fn develop(f: *const Field, r: *const Rules, y: usize, out: []u32) void {
    @setFloatMode(.optimized);
    const w: usize = r.width;
    const h: usize = r.height;
    const one: V4 = @splat(1);
    const up = f.trail[((y + h - 1) % h) * w ..][0..w];
    const mid = f.trail[y * w ..][0..w];
    const down = f.trail[((y + 1) % h) * w ..][0..w];
    const vy = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h)) - 0.5;
    for (out, 0..) |*o, x| {
        const t: V4 = mid[x];
        const e = @as(V4, mid[(x + 1) % w]) - @as(V4, mid[(x + w - 1) % w]);
        const s = @as(V4, down[x]) - @as(V4, up[x]);
        const a = one - one / (one + t * @as(V4, @splat(0.32)) + t * t * @as(V4, @splat(0.05)));
        const lit = std.math.clamp(1 - 0.16 * @reduce(.Add, e + s), 0.45, 1.9);
        var c = @as(V4, r.ground) * @as(V4, @splat(1 - 0.5 * @reduce(.Max, a)));
        inline for (0..3) |k| {
            const a2 = a[k] * a[k];
            const core = a2 * a2 * a2 * a[k];
            c += @as(V4, r.light[k]) * @as(V4, @splat(a[k] * lit)) + V4{ 1, 0.95, 0.9, 0 } * @as(V4, @splat(core * 0.45));
        }
        const vx = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)) - 0.5;
        c *= @splat(1 - (vx * vx + vy * vy) * 0.7);
        const q: @Vector(4, u32) = @intFromFloat(@sqrt(@min(@max(c, @as(V4, @splat(0))), one)) * @as(V4, @splat(255)) + @as(V4, @splat(0.5)));
        o.* = 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
    }
}
