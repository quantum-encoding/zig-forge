//! The record in /zpkg/state.0 and state.1: which generation the machine runs, and what to go back to.
//! The client writes it, and so does the boot loader; both use this file. Fixed layout, no allocation.

const std = @import("std");
const slots = @import("slots.zig");

/// Both files are this long and never change size, so writing one touches no filesystem metadata.
pub const file_size = 4096;
pub const path = "zpkg/state";
pub const max_tries = 3;
pub const max_kernel_path = 160;

pub const Kernel = struct {
    /// From the root of the filesystem, without a leading slash; empty when the generation has none.
    path: []const u8 = "",
    size: u64 = 0,
    sha256: [32]u8 = @splat(0),
};

pub const Generation = struct {
    /// 0: none.
    number: u64 = 0,
    db_sha256: [32]u8 = @splat(0),
    kernel: Kernel = .{},
};

pub const Status = enum(u8) {
    /// `target` runs and is known good; `good` is the one before it.
    confirmed = 0,
    /// `target` is on trial; `good` is known good.
    trial = 1,
};

pub const State = struct {
    status: Status = .confirmed,
    /// Boots of `target` left before it is given up.
    tries: u8 = 0,
    target: Generation = .{},
    good: Generation = .{},
    /// The generation this boot started, as the loader wrote it down; 0 before the first boot.
    booted: u64 = 0,
    /// The last generation that was given up, for telling people.
    failed: u64 = 0,
    /// The generation whose configuration is in /etc.
    config: u64 = 0,
    /// A plan (/zpkg/plan/N.json) to be carried out, or 0.
    plan: u64 = 0,
    plan_sha256: [32]u8 = @splat(0),
    /// The highest number of any generation that was ever committed, or 0 when that is not known. It is in
    /// five bytes that programs older than it ignore and write as zero.
    highest: u64 = 0,
    /// There may have been a higher one: the other state file, perhaps the newer one, could not be read.
    or_higher: bool = false,

    /// The generation that should be running now.
    pub fn live(s: State) Generation {
        if (s.status == .trial and s.booted != s.target.number) return s.good;
        return s.target;
    }

    /// Whether a generation with this number is known never to have been committed.
    pub fn neverCommitted(s: State, number: u64) bool {
        return s.highest != 0 and !s.or_higher and number > s.highest;
    }

    const Highest = packed struct(u40) { number: u39, or_higher: bool };

    pub const version = 1;
    const generation_len = 8 + 32 + 8 + 32 + 2 + max_kernel_path;
    pub const encoded_len = 1 + 1 + 1 + 5 + 2 * generation_len + 4 * 8 + 32;
    comptime {
        std.debug.assert(slots.header_len + encoded_len <= file_size);
    }

    pub fn encode(s: State) [encoded_len]u8 {
        var out: [encoded_len]u8 = @splat(0);
        out[0] = version;
        out[1] = @intFromEnum(s.status);
        out[2] = s.tries;
        const highest: Highest = .{ .number = std.math.cast(u39, s.highest) orelse 0, .or_higher = s.or_higher };
        std.mem.writeInt(u40, out[3..8], @bitCast(highest), .little);
        var at: usize = 8;
        for ([_]Generation{ s.target, s.good }) |g| {
            std.mem.writeInt(u64, out[at..][0..8], g.number, .little);
            @memcpy(out[at + 8 ..][0..32], &g.db_sha256);
            std.mem.writeInt(u64, out[at + 40 ..][0..8], g.kernel.size, .little);
            @memcpy(out[at + 48 ..][0..32], &g.kernel.sha256);
            std.debug.assert(g.kernel.path.len <= max_kernel_path);
            std.mem.writeInt(u16, out[at + 80 ..][0..2], @intCast(g.kernel.path.len), .little);
            @memcpy(out[at + 82 ..][0..g.kernel.path.len], g.kernel.path);
            at += generation_len;
        }
        for ([_]u64{ s.booted, s.failed, s.config, s.plan }) |n| {
            std.mem.writeInt(u64, out[at..][0..8], n, .little);
            at += 8;
        }
        @memcpy(out[at..][0..32], &s.plan_sha256);
        return out;
    }

    /// Kernel paths borrow from `bytes`.
    pub fn decode(bytes: []const u8) ?State {
        if (bytes.len != encoded_len or bytes[0] != version or bytes[1] > 1 or bytes[2] > max_tries) return null;
        const highest: Highest = @bitCast(std.mem.readInt(u40, bytes[3..8], .little));
        var s: State = .{ .status = @enumFromInt(bytes[1]), .tries = bytes[2], .highest = highest.number, .or_higher = highest.or_higher };
        var at: usize = 8;
        for ([_]*Generation{ &s.target, &s.good }) |g| {
            g.number = std.mem.readInt(u64, bytes[at..][0..8], .little);
            g.db_sha256 = bytes[at + 8 ..][0..32].*;
            g.kernel.size = std.mem.readInt(u64, bytes[at + 40 ..][0..8], .little);
            g.kernel.sha256 = bytes[at + 48 ..][0..32].*;
            const n = std.mem.readInt(u16, bytes[at + 80 ..][0..2], .little);
            if (n > max_kernel_path) return null;
            g.kernel.path = bytes[at + 82 ..][0..n];
            at += generation_len;
        }
        for ([_]*u64{ &s.booted, &s.failed, &s.config, &s.plan }) |n| {
            n.* = std.mem.readInt(u64, bytes[at..][0..8], .little);
            at += 8;
        }
        s.plan_sha256 = bytes[at..][0..32].*;
        return s;
    }

    pub const Boot = struct { next: State, start: Generation };

    /// What the loader does before it starts a kernel: the state to write down, and which
    /// generation to start. A trial with no tries left ends here.
    pub fn boot(s: State) Boot {
        var n = s;
        if (s.status == .trial) {
            if (s.tries > 0) {
                n.tries -= 1;
                n.booted = s.target.number;
                return .{ .next = n, .start = s.target };
            }
            return s.giveUp();
        }
        n.booted = s.target.number;
        return .{ .next = n, .start = s.target };
    }

    /// The target is no good: go back, for this boot and all after it.
    pub fn giveUp(s: State) Boot {
        var n = s;
        n.status = .confirmed;
        n.tries = 0;
        n.failed = s.target.number;
        n.target = s.good;
        n.booted = s.good.number;
        return .{ .next = n, .start = s.good };
    }
};
