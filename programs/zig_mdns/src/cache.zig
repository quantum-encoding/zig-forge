//! What others on the link have said, within fixed limits. Times are milliseconds on the
//! caller's monotonic clock.

const std = @import("std");
const name = @import("name.zig");
const message = @import("message.zig");
const Record = message.Record;
const Type = message.Type;

pub const never: i64 = std.math.maxInt(i64);
const second = 1000;

pub const Entry = struct {
    /// The name, then the data.
    bytes: []u8,
    name_len: u8,
    type: Type,
    flush: bool,
    /// Matches a question that somebody is asking; others are kept only while there is room.
    wanted: bool,
    /// The caller has been told that it is there.
    reported: bool = false,
    /// Gone, but the caller has yet to be told.
    dead: bool = false,
    /// To be listed as a known answer in the query being sent.
    listed: bool = false,
    name_hash: u32,
    /// Hash of the name that a PTR or SRV record points to.
    target_hash: u32,
    source: u32,
    received: i64,
    expires: i64,
    /// Lifetime as received, milliseconds.
    ttl: i64,
    /// When to ask again, and how often that was done.
    refresh_at: i64,
    refreshes: u8 = 0,

    pub fn name(e: *const Entry) []const u8 {
        return e.bytes[0..e.name_len];
    }

    pub fn rdata(e: *const Entry) []const u8 {
        return e.bytes[e.name_len..];
    }

    /// The name that a PTR or SRV record points to.
    pub fn target(e: *const Entry) ?[]const u8 {
        return targetOf(e.type, e.rdata());
    }

    pub fn record(e: *const Entry, now: i64) Record {
        const left = @divFloor(@max(0, e.expires -| now), second);
        return .{ .name = e.name(), .type = e.type, .flush = e.flush, .ttl = @intCast(@min(left, std.math.maxInt(u32))), .rdata = e.rdata() };
    }

    /// More than half of the lifetime left: worth listing as a known answer (RFC 6762 section 7.1).
    pub fn isFresh(e: *const Entry, now: i64) bool {
        return !e.dead and (e.expires -| now) * 2 > e.ttl;
    }
};

fn targetOf(t: Type, rdata: []const u8) ?[]const u8 {
    return switch (t) {
        .PTR => rdata,
        .SRV => if (rdata.len > 6) rdata[6..] else null,
        else => null,
    };
}

pub const Limits = struct {
    entries: usize = 1024,
    /// Names and data together.
    bytes: usize = 256 * 1024,
    /// Longest lifetime believed, seconds. 75 minutes is what RFC 6762 section 10 recommends.
    ttl: u32 = 75 * 60,
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    limits: Limits,
    seed: u64,
    entries: std.ArrayList(Entry),
    /// Entries per sender, so that one cannot push out the others.
    sources: []Source,
    used: usize = 0,
    /// Records not kept for lack of room.
    refused: u64 = 0,
    /// A record that was wanted gave way; one that was reported did. The engine clears these.
    evicted: bool = false,
    lost: bool = false,

    const Source = struct { hash: u32 = 0, count: u32 = 0 };

    pub fn init(gpa: std.mem.Allocator, limits: Limits, seed: u64) std.mem.Allocator.Error!Cache {
        var entries = try std.ArrayList(Entry).initCapacity(gpa, limits.entries);
        errdefer entries.deinit(gpa);
        const sources = try gpa.alloc(Source, limits.entries);
        @memset(sources, .{});
        return .{ .gpa = gpa, .limits = limits, .seed = seed, .entries = entries, .sources = sources };
    }

    pub fn deinit(c: *Cache) void {
        for (c.entries.items) |e| c.gpa.free(e.bytes);
        c.entries.deinit(c.gpa);
        c.gpa.free(c.sources);
        c.* = undefined;
    }

    pub fn hash(c: *const Cache, wire: []const u8) u32 {
        return name.hash(c.seed, wire);
    }

    pub fn holds(c: *const Cache, name_hash: u32, r: Record) bool {
        for (c.entries.items) |*e| if (!e.dead and e.name_hash == name_hash and e.type == r.type and name.eql(e.name(), r.name)) return true;
        return false;
    }

    /// Whether a live record of type `from` points to this name.
    pub fn pointedTo(c: *const Cache, from: Type, name_hash: u32, wire: []const u8) bool {
        for (c.entries.items) |*e| {
            if (e.dead or e.type != from or e.target_hash != name_hash) continue;
            if (name.eql(e.target() orelse continue, wire)) return true;
        }
        return false;
    }

    fn find(c: *Cache, name_hash: u32, r: Record) ?*Entry {
        for (c.entries.items) |*e| if (e.name_hash == name_hash and e.type == r.type and
            message.sameData(r.type, e.rdata(), r.rdata) and name.eql(e.name(), r.name)) return e;
        return null;
    }

    /// Take in one record of a response (RFC 6762 sections 10.1 and 10.2).
    pub fn store(c: *Cache, now: i64, r: Record, name_hash: u32, source: u32, wanted: bool, random: std.Random) void {
        // The top bit set means zero (RFC 2181 section 8).
        const seconds = if (r.ttl > std.math.maxInt(i32)) 0 else @min(r.ttl, c.limits.ttl);
        const existing = c.find(name_hash, r);
        if (r.flush) for (c.entries.items) |*e| {
            if (e.name_hash != name_hash or e.type != r.type or e.dead or e.received >= now - second) continue;
            if (existing) |x| if (x == e) continue;
            if (name.eql(e.name(), r.name)) retire(e, now);
        };
        if (seconds == 0) {
            if (existing) |e| if (!e.dead) retire(e, now);
            return;
        }
        const e = existing orelse c.insert(r, name_hash, source, wanted) orelse return;
        e.flush = r.flush;
        e.dead = false;
        e.wanted = wanted;
        e.received = now;
        e.ttl = @as(i64, seconds) * second;
        e.expires = now +| e.ttl;
        e.refreshes = 0;
        schedule(e, random);
    }

    fn retire(e: *Entry, now: i64) void {
        e.expires = @min(e.expires, now +| second);
        e.refresh_at = never;
    }

    /// Ask again at 80, 85, 90 and 95 % of the lifetime, plus up to 2 % (section 5.2).
    pub fn schedule(e: *Entry, random: std.Random) void {
        if (e.refreshes >= 4) {
            e.refresh_at = never;
            return;
        }
        const per_mille = 800 + 50 * @as(i64, e.refreshes) + random.uintAtMost(u8, 20);
        e.refresh_at = e.received +| @divFloor(e.ttl * per_mille, 1000);
    }

    fn insert(c: *Cache, r: Record, name_hash: u32, source: u32, wanted: bool) ?*Entry {
        const size = r.name.len + r.rdata.len;
        if (size > c.limits.bytes / 4) {
            c.refused += 1;
            return null;
        }
        while (c.entries.items.len == c.limits.entries or c.used + size > c.limits.bytes) {
            const index = c.victim(source, wanted) orelse {
                c.refused += 1;
                return null;
            };
            const v = &c.entries.items[index];
            if (v.wanted) c.evicted = true;
            if (v.reported) c.lost = true;
            c.remove(index);
        }
        const bytes = c.gpa.alloc(u8, size) catch {
            c.refused += 1;
            return null;
        };
        @memcpy(bytes[0..r.name.len], r.name);
        @memcpy(bytes[r.name.len..], r.rdata);
        const e = c.entries.addOneBounded() catch {
            c.gpa.free(bytes);
            return null;
        };
        e.* = .{
            .bytes = bytes,
            .name_len = @intCast(r.name.len),
            .type = r.type,
            .flush = r.flush,
            .wanted = wanted,
            .name_hash = name_hash,
            .target_hash = if (targetOf(r.type, r.rdata)) |t| c.hash(t) else 0,
            .source = c.sourceSlot(source),
            .received = 0,
            .expires = 0,
            .ttl = 0,
            .refresh_at = never,
        };
        c.sources[e.source].count += 1;
        c.used += size;
        return e;
    }

    /// There are as many slots as entries, so one is always free or shared.
    fn sourceSlot(c: *Cache, source: u32) u32 {
        var free: u32 = 0;
        for (c.sources, 0..) |s, i| {
            if (s.count == 0) free = @intCast(i) else if (s.hash == source) return @intCast(i);
        }
        c.sources[free].hash = source;
        return free;
    }

    /// Who gives way to a new record: what is gone already, then what nobody asked for, then a
    /// record from whoever has sent the most, unless that is the sender of the new one.
    fn victim(c: *Cache, source: u32, wanted: bool) ?usize {
        var most: u32 = 0;
        var own: u32 = 0;
        for (c.sources) |s| {
            most = @max(most, s.count);
            if (s.count != 0 and s.hash == source) own = s.count;
        }
        var best: ?usize = null;
        var best_rank: u8 = 0;
        for (c.entries.items, 0..) |*e, i| {
            const rank: u8 = if (e.dead) 3 else if (!e.wanted and wanted) 2 else if (e.wanted and !wanted) 0 else if (most > own + 1 and c.sources[e.source].count == most) 1 else 0;
            if (rank == 0 or rank < best_rank) continue;
            if (best == null or rank > best_rank or e.expires < c.entries.items[best.?].expires) {
                best = i;
                best_rank = rank;
            }
        }
        return best;
    }

    pub fn remove(c: *Cache, index: usize) void {
        const e = c.entries.swapRemove(index);
        c.forget(e);
    }

    /// Takes the entry out; `free` it afterwards.
    pub fn take(c: *Cache, index: usize) Entry {
        const e = c.entries.swapRemove(index);
        c.sources[e.source].count -= 1;
        c.used -= e.bytes.len;
        return e;
    }

    fn forget(c: *Cache, e: Entry) void {
        c.sources[e.source].count -= 1;
        c.used -= e.bytes.len;
        c.gpa.free(e.bytes);
    }
};
