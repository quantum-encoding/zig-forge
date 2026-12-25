//! Cryptokey routing: longest-prefix match from an address to a peer, one path-compressed
//! binary trie per address family. No recursion; a lookup visits at most 33 or 129 nodes.

const std = @import("std");
const Ip = @import("wire.zig").Ip;

pub const PeerId = enum(u32) { _ };

pub const Prefix = struct {
    ip: Ip,
    cidr: u8,

    pub fn maxBits(ip: Ip) u8 {
        return switch (ip) {
            .v4 => 32,
            .v6 => 128,
        };
    }
};

const none = std.math.maxInt(u32);

const Node = struct {
    bits: [16]u8,
    cidr: u8,
    /// Null in a node that only joins two branches.
    peer: ?PeerId,
    child: [2]u32 = .{ none, none },
};

fn keyOf(ip: Ip) [16]u8 {
    switch (ip) {
        .v4 => |a| {
            var out: [16]u8 = @splat(0);
            out[0..4].* = a;
            return out;
        },
        .v6 => |a| return a,
    }
}

fn masked(key: [16]u8, cidr: u8) [16]u8 {
    const v = std.mem.readInt(u128, &key, .big);
    const mask: u128 = if (cidr == 0) 0 else ~@as(u128, 0) << @intCast(128 - @as(u32, cidr));
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, v & mask, .big);
    return out;
}

fn commonBits(a: *const [16]u8, b: *const [16]u8) u8 {
    return @clz(std.mem.readInt(u128, a, .big) ^ std.mem.readInt(u128, b, .big));
}

fn bitAt(key: *const [16]u8, i: u8) u1 {
    return @truncate(key[i >> 3] >> @intCast(7 - (i & 7)));
}

pub const AllowedIps = struct {
    nodes: std.ArrayList(Node) = .empty,
    free: std.ArrayList(u32) = .empty,
    root4: u32 = none,
    root6: u32 = none,
    /// Prefixes held, for the caller's limit.
    count: usize = 0,

    pub fn deinit(t: *AllowedIps, gpa: std.mem.Allocator) void {
        t.nodes.deinit(gpa);
        t.free.deinit(gpa);
        t.* = undefined;
    }

    fn rootOf(t: *AllowedIps, ip: Ip) *u32 {
        return switch (ip) {
            .v4 => &t.root4,
            .v6 => &t.root6,
        };
    }

    /// Storage was reserved by `insert`, so this neither fails nor moves `nodes`.
    fn create(t: *AllowedIps, gpa: std.mem.Allocator, node: Node) error{OutOfMemory}!u32 {
        if (t.free.pop()) |i| {
            t.nodes.items[i] = node;
            return i;
        }
        try t.nodes.append(gpa, node);
        return @intCast(t.nodes.items.len - 1);
    }

    fn release(t: *AllowedIps, gpa: std.mem.Allocator, i: u32) void {
        // `insert` keeps the free list's capacity at the node count, so this cannot fail; if it
        // did, the node would only be left unused.
        t.free.append(gpa, i) catch {};
    }

    /// Host bits are ignored. A prefix belongs to one peer: inserting it again moves it.
    pub fn insert(t: *AllowedIps, gpa: std.mem.Allocator, prefix: Prefix, peer: PeerId) error{ OutOfMemory, InvalidPrefix }!void {
        const cidr = prefix.cidr;
        if (cidr > Prefix.maxBits(prefix.ip)) return error.InvalidPrefix;
        const key = masked(keyOf(prefix.ip), cidr);
        try t.nodes.ensureUnusedCapacity(gpa, 2);
        try t.free.ensureTotalCapacity(gpa, t.nodes.items.len + 2);

        var slot = t.rootOf(prefix.ip);
        while (slot.* != none) {
            const n = &t.nodes.items[slot.*];
            const common = @min(commonBits(&n.bits, &key), n.cidr, cidr);
            if (common == n.cidr) {
                if (cidr == n.cidr) {
                    if (n.peer == null) t.count += 1;
                    n.peer = peer;
                    return;
                }
                slot = &n.child[bitAt(&key, n.cidr)];
                continue;
            }
            const old = slot.*;
            const old_bits = n.bits;
            const leaf = try t.create(gpa, .{ .bits = key, .cidr = cidr, .peer = peer });
            if (common == cidr) {
                t.nodes.items[leaf].child[bitAt(&old_bits, cidr)] = old;
                slot.* = leaf;
            } else {
                var join: Node = .{ .bits = masked(key, common), .cidr = common, .peer = null };
                join.child[bitAt(&key, common)] = leaf;
                join.child[bitAt(&old_bits, common)] = old;
                slot.* = try t.create(gpa, join);
            }
            t.count += 1;
            return;
        }
        slot.* = try t.create(gpa, .{ .bits = key, .cidr = cidr, .peer = peer });
        t.count += 1;
    }

    pub fn lookup(t: *const AllowedIps, ip: Ip) ?PeerId {
        const key = keyOf(ip);
        const max = Prefix.maxBits(ip);
        var i = switch (ip) {
            .v4 => t.root4,
            .v6 => t.root6,
        };
        var best: ?PeerId = null;
        while (i != none) {
            const n = &t.nodes.items[i];
            if (commonBits(&n.bits, &key) < n.cidr) break;
            if (n.peer) |p| best = p;
            if (n.cidr == max) break;
            i = n.child[bitAt(&key, n.cidr)];
        }
        return best;
    }

    /// Removes exactly this prefix, if this peer holds it.
    pub fn remove(t: *AllowedIps, gpa: std.mem.Allocator, prefix: Prefix, peer: PeerId) bool {
        const cidr = prefix.cidr;
        if (cidr > Prefix.maxBits(prefix.ip)) return false;
        const key = masked(keyOf(prefix.ip), cidr);
        var parent: ?*u32 = null;
        var slot = t.rootOf(prefix.ip);
        while (slot.* != none) {
            const n = &t.nodes.items[slot.*];
            if (n.cidr > cidr or commonBits(&n.bits, &key) < n.cidr) return false;
            if (n.cidr == cidr) {
                if (n.peer != peer) return false;
                n.peer = null;
                t.count -= 1;
                t.collapse(gpa, slot);
                if (parent) |p| t.collapse(gpa, p);
                return true;
            }
            parent = slot;
            slot = &n.child[bitAt(&key, n.cidr)];
        }
        return false;
    }

    /// Takes out a node that holds no peer and joins fewer than two branches.
    fn collapse(t: *AllowedIps, gpa: std.mem.Allocator, slot: *u32) void {
        const i = slot.*;
        const n = &t.nodes.items[i];
        if (n.peer != null or (n.child[0] != none and n.child[1] != none)) return;
        slot.* = if (n.child[0] != none) n.child[0] else n.child[1];
        // An unreachable node must not be found by `removePeer`'s scan.
        n.* = .{ .bits = @splat(0), .cidr = 0, .peer = null };
        t.release(gpa, i);
    }

    pub fn removePeer(t: *AllowedIps, gpa: std.mem.Allocator, peer: PeerId) void {
        for ([_]*u32{ &t.root4, &t.root6 }, [_]bool{ true, false }) |root, is_v4| {
            var i: usize = 0;
            while (i < t.nodes.items.len) : (i += 1) {
                const n = t.nodes.items[i];
                if (root.* == none) break;
                if (n.peer != peer) continue;
                const ip: Ip = if (is_v4) .{ .v4 = n.bits[0..4].* } else .{ .v6 = n.bits };
                if (n.cidr <= Prefix.maxBits(ip)) _ = t.remove(gpa, .{ .ip = ip, .cidr = n.cidr }, peer);
            }
        }
    }
};
