//! The bindings of a server: which client has which address, for how long.
//!
//! Memory is taken once, at `init`. Every operation takes constant time, except `sweep`, which
//! walks the table at most once a second. Each pool has a quota of its own, so clients of one
//! cannot use up another. Used for DHCPv4 and DHCPv6; IPv4 addresses are IPv4-mapped here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const SipHash = std.crypto.auth.siphash.SipHash64(1, 3);

pub const Key = [16]u8;
pub const Address = [16]u8;
pub const no_key: Key = @splat(0);

/// Identifies a client on one network. `parts` are hashed with their lengths.
pub fn keyOf(parts: []const []const u8) Key {
    var h: Sha256 = .init(.{});
    for (parts) |p| {
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(p.len), .big);
        h.update(&n);
        h.update(p);
    }
    return h.finalResult()[0..16].*;
}

pub const State = enum(u8) {
    /// May be given to anyone. The client that had it comes first while its key is here.
    unused = 0,
    /// Held for a client that has been sent an offer. Not in the journal.
    offered = 1,
    leased = 2,
    /// A client found another host using it.
    declined = 3,
};

pub const max_name = 57;

pub const Entry = struct {
    address: Address,
    /// 128, or the length of a delegated prefix.
    len: u8 = 128,
    pool: u16,
    state: State = .unused,
    /// Seconds, on the server's clock; for any state but `unused`.
    until: u64 = 0,
    key: Key = no_key,
    mac: [6]u8 = @splat(0),
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,
    prev: u32 = nil,
    next: u32 = nil,

    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.name_len];
    }
    /// A name that does not fit is not kept.
    pub fn setName(e: *Entry, n: []const u8) void {
        e.name_len = if (n.len <= max_name) @intCast(n.len) else 0;
        @memcpy(e.name_buf[0..e.name_len], n[0..e.name_len]);
    }
    pub fn owned(e: *const Entry, k: Key) bool {
        return std.mem.eql(u8, &e.key, &k);
    }
};

const nil = std.math.maxInt(u32);

/// Oldest first.
const Chain = struct { first: u32 = nil, last: u32 = nil };

const Pool = struct {
    quota: u32,
    count: u32 = 0,
    /// Leased or declined.
    taken: u32 = 0,
    declined: u32 = 0,
    unused: Chain = .{},
    offered: Chain = .{},
};

pub const Table = struct {
    entries: []Entry,
    len: u32 = 0,
    pools: []Pool,
    addresses: Index,
    keys: Index,
    /// No lease ends before this.
    next_end: u64 = std.math.maxInt(u64),
    swept: u64 = 0,

    /// `quotas`: how many entries each pool may have. `seed` is secret: clients choose their keys.
    pub fn init(a: Allocator, quotas: []const u32, seed: [16]u8) (Allocator.Error || error{TooLarge})!Table {
        var total: u64 = 0;
        for (quotas) |q| total += q;
        if (total > 1 << 24 or quotas.len > std.math.maxInt(u16)) return error.TooLarge;
        const entries = try a.alloc(Entry, @intCast(total));
        errdefer a.free(entries);
        const pools = try a.alloc(Pool, quotas.len);
        errdefer a.free(pools);
        for (pools, quotas) |*p, q| p.* = .{ .quota = q };
        const slots = std.math.ceilPowerOfTwoAssert(u32, @intCast(@max(8, total * 2)));
        const addresses: Index = try .init(a, slots, seed);
        errdefer a.free(addresses.slots);
        return .{ .entries = entries, .pools = pools, .addresses = addresses, .keys = try .init(a, slots, seed) };
    }
    pub fn deinit(t: *Table, a: Allocator) void {
        a.free(t.entries);
        a.free(t.pools);
        a.free(t.addresses.slots);
        a.free(t.keys.slots);
        t.* = undefined;
    }

    pub fn used(t: *Table) []Entry {
        return t.entries[0..t.len];
    }
    pub fn byAddress(t: *Table, a: Address) ?*Entry {
        const i = t.addresses.slots[t.addresses.find(t.entries, a, .address) orelse return null];
        return &t.entries[i];
    }
    pub fn byKey(t: *Table, k: Key) ?*Entry {
        const i = t.keys.slots[t.keys.find(t.entries, k, .key) orelse return null];
        return &t.entries[i];
    }

    /// An unused entry for an address that has none; null when the pool's quota is reached.
    pub fn create(t: *Table, pool: u16, address: Address, len: u8) ?*Entry {
        const p = &t.pools[pool];
        if (p.count == p.quota) return null;
        std.debug.assert(t.byAddress(address) == null);
        const i = t.len;
        t.entries[i] = .{ .address = address, .len = len, .pool = pool };
        t.len += 1;
        p.count += 1;
        t.addresses.insert(t.entries, i, .address);
        t.append(&p.unused, i);
        return &t.entries[i];
    }

    /// Give an unused entry another address of the same pool.
    pub fn readdress(t: *Table, e: *Entry, address: Address) void {
        std.debug.assert(e.state == .unused and t.byAddress(address) == null);
        t.assign(e, no_key);
        t.addresses.remove(t.entries, t.addresses.find(t.entries, e.address, .address).?, .address);
        e.address = address;
        t.addresses.insert(t.entries, t.indexOf(e), .address);
    }

    pub fn assign(t: *Table, e: *Entry, k: Key) void {
        if (e.owned(k)) return;
        const i = t.indexOf(e);
        if (t.keys.find(t.entries, e.key, .key)) |slot| {
            if (t.keys.slots[slot] == i) t.keys.remove(t.entries, slot, .key);
        }
        // Any older entry of this client stays, but is no longer the client's.
        if (!std.mem.eql(u8, &k, &no_key)) if (t.keys.find(t.entries, k, .key)) |slot| {
            const old = &t.entries[t.keys.slots[slot]];
            t.keys.remove(t.entries, slot, .key);
            old.key = no_key;
        };
        e.key = k;
        if (!std.mem.eql(u8, &k, &no_key)) t.keys.insert(t.entries, i, .key);
    }

    pub fn set(t: *Table, e: *Entry, state: State, until: u64) void {
        const i = t.indexOf(e);
        const p = &t.pools[e.pool];
        switch (e.state) {
            .unused => t.unlink(&p.unused, i),
            .offered => t.unlink(&p.offered, i),
            .leased => p.taken -= 1,
            .declined => {
                p.taken -= 1;
                p.declined -= 1;
            },
        }
        e.state = state;
        e.until = until;
        switch (state) {
            .unused => t.append(&p.unused, i),
            .offered => t.append(&p.offered, i),
            .leased, .declined => {
                p.taken += 1;
                if (state == .declined) p.declined += 1;
                t.next_end = @min(t.next_end, until);
            },
        }
    }

    /// Free what has run out. A client's key stays, so it can get the same address again.
    pub fn sweep(t: *Table, now: u64) void {
        for (t.pools) |*p| {
            // Offers all last equally long, so the oldest ends first.
            while (p.offered.first != nil and t.entries[p.offered.first].until <= now)
                t.set(&t.entries[p.offered.first], .unused, 0);
        }
        if (now < t.next_end or now == t.swept) return;
        t.swept = now;
        t.next_end = std.math.maxInt(u64);
        for (t.used()) |*e| if (e.state == .leased or e.state == .declined) {
            if (e.until <= now) t.set(e, .unused, 0) else t.next_end = @min(t.next_end, e.until);
        };
    }

    pub const Walk = struct {
        t: *Table,
        at: u32,
        pub fn next(w: *Walk) ?*Entry {
            if (w.at == nil) return null;
            const e = &w.t.entries[w.at];
            w.at = e.next;
            return e;
        }
    };
    /// Longest unused first.
    pub fn unused(t: *Table, pool: u16) Walk {
        return .{ .t = t, .at = t.pools[pool].unused.first };
    }
    pub fn oldestOffer(t: *Table, pool: u16) ?*Entry {
        const i = t.pools[pool].offered.first;
        return if (i == nil) null else &t.entries[i];
    }

    fn indexOf(t: *const Table, e: *const Entry) u32 {
        return @intCast((@intFromPtr(e) - @intFromPtr(t.entries.ptr)) / @sizeOf(Entry));
    }
    fn append(t: *Table, c: *Chain, i: u32) void {
        t.entries[i].prev = c.last;
        t.entries[i].next = nil;
        if (c.last == nil) c.first = i else t.entries[c.last].next = i;
        c.last = i;
    }
    fn unlink(t: *Table, c: *Chain, i: u32) void {
        const e = &t.entries[i];
        if (e.prev == nil) c.first = e.next else t.entries[e.prev].next = e.next;
        if (e.next == nil) c.last = e.prev else t.entries[e.next].prev = e.prev;
        e.prev = nil;
        e.next = nil;
    }
};

/// Finds entries by one of their fields: open addressing, at most half full.
const Index = struct {
    slots: []u32,
    seed: [16]u8,

    const Field = enum { address, key };

    fn init(a: Allocator, n: u32, seed: [16]u8) !Index {
        const slots = try a.alloc(u32, n);
        @memset(slots, nil);
        return .{ .slots = slots, .seed = seed };
    }
    fn home(x: *const Index, v: [16]u8) usize {
        return @intCast(SipHash.toInt(&v, &x.seed) & (x.slots.len - 1));
    }
    fn find(x: *const Index, entries: []const Entry, v: [16]u8, comptime f: Field) ?usize {
        var s = x.home(v);
        while (x.slots[s] != nil) : (s = (s + 1) & (x.slots.len - 1)) {
            if (std.mem.eql(u8, &@field(entries[x.slots[s]], @tagName(f)), &v)) return s;
        }
        return null;
    }
    fn insert(x: *Index, entries: []const Entry, i: u32, comptime f: Field) void {
        var s = x.home(@field(entries[i], @tagName(f)));
        while (x.slots[s] != nil) s = (s + 1) & (x.slots.len - 1);
        x.slots[s] = i;
    }
    /// Close the gap, so that searches need no markers.
    fn remove(x: *Index, entries: []const Entry, slot: usize, comptime f: Field) void {
        const m = x.slots.len - 1;
        var hole = slot;
        var s = (hole + 1) & m;
        while (x.slots[s] != nil) : (s = (s + 1) & m) {
            const h = x.home(@field(entries[x.slots[s]], @tagName(f)));
            if ((s -% h) & m >= (s -% hole) & m) {
                x.slots[hole] = x.slots[s];
                hole = s;
            }
        }
        x.slots[hole] = nil;
    }
};
