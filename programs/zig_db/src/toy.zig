//! A deliberately simple store used only to prove the fuzz harness has teeth (Task 0).
//!
//! The whole map is serialised into one of two fixed slots, `crc32c | seq | len | body`,
//! and the slot with the highest valid `seq` wins on open. `Mode.correct` alternates slots,
//! checks the checksum and syncs once per commit, which is crash safe. Every other mode
//! breaks exactly one of those and the harness must catch it.

const std = @import("std");
const Storage = @import("storage.zig").Storage;
const crc32c = @import("crc32c.zig");

pub const Mode = enum {
    correct,
    /// Always writes slot 0: a torn commit destroys the only copy.
    in_place,
    /// Never syncs: a "committed" state can vanish.
    no_sync,
    /// Trusts whatever bytes are in the newest slot.
    no_checksum,
};

const slot_size: u64 = 1 << 20;
const header_len = 16;

pub const ToyStore = struct {
    allocator: std.mem.Allocator,
    storage: Storage,
    mode: Mode,
    seq: u64 = 0,
    /// Committed map, keys sorted.
    keys: std.ArrayList([]u8) = .empty,
    values: std.ArrayList([]u8) = .empty,
    /// Working copy while a write transaction is open.
    wkeys: std.ArrayList([]u8) = .empty,
    wvalues: std.ArrayList([]u8) = .empty,
    in_txn: bool = false,

    pub fn open(allocator: std.mem.Allocator, storage: Storage, mode: Mode) !*ToyStore {
        const self = try allocator.create(ToyStore);
        self.* = .{ .allocator = allocator, .storage = storage, .mode = mode };
        errdefer self.deinit();
        var best: ?u64 = null;
        var best_seq: u64 = 0;
        for ([_]u64{ 0, 1 }) |slot| {
            var hdr: [header_len]u8 = undefined;
            try storage.read(&hdr, slot * slot_size);
            const seq = std.mem.readInt(u64, hdr[4..12], .little);
            const len = std.mem.readInt(u32, hdr[12..16], .little);
            if (seq == 0 or len > slot_size - header_len) continue;
            if (mode != .no_checksum) {
                const body = try allocator.alloc(u8, len);
                defer allocator.free(body);
                try storage.read(body, slot * slot_size + header_len);
                var c = crc32c.Crc32c.init();
                c.update(hdr[4..]);
                c.update(body);
                if (c.final() != std.mem.readInt(u32, hdr[0..4], .little)) continue;
            }
            if (best == null or seq > best_seq) {
                best = slot;
                best_seq = seq;
            }
        }
        if (best) |slot| {
            var hdr: [header_len]u8 = undefined;
            try storage.read(&hdr, slot * slot_size);
            const len = std.mem.readInt(u32, hdr[12..16], .little);
            const body = try allocator.alloc(u8, len);
            defer allocator.free(body);
            try storage.read(body, slot * slot_size + header_len);
            try self.decode(body);
            self.seq = best_seq;
        }
        return self;
    }

    fn decode(self: *ToyStore, body: []const u8) !void {
        var i: usize = 0;
        while (i + 8 <= body.len) {
            const kl = std.mem.readInt(u32, body[i..][0..4], .little);
            const vl = std.mem.readInt(u32, body[i + 4 ..][0..4], .little);
            i += 8;
            if (i + kl + vl > body.len) return error.Corrupt;
            try self.keys.append(self.allocator, try self.allocator.dupe(u8, body[i..][0..kl]));
            try self.values.append(self.allocator, try self.allocator.dupe(u8, body[i + kl ..][0..vl]));
            i += kl + vl;
        }
    }

    fn freeList(allocator: std.mem.Allocator, l: *std.ArrayList([]u8)) void {
        for (l.items) |x| allocator.free(x);
        l.deinit(allocator);
        l.* = .empty;
    }

    pub fn deinit(self: *ToyStore) void {
        freeList(self.allocator, &self.keys);
        freeList(self.allocator, &self.values);
        freeList(self.allocator, &self.wkeys);
        freeList(self.allocator, &self.wvalues);
        self.allocator.destroy(self);
    }

    pub fn begin(self: *ToyStore) !void {
        std.debug.assert(!self.in_txn);
        for (self.keys.items, self.values.items) |k, v| {
            try self.wkeys.append(self.allocator, try self.allocator.dupe(u8, k));
            try self.wvalues.append(self.allocator, try self.allocator.dupe(u8, v));
        }
        self.in_txn = true;
    }

    fn find(keys: []const []u8, key: []const u8) struct { found: bool, index: usize } {
        var lo: usize = 0;
        var hi: usize = keys.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, keys[mid], key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ .found = true, .index = mid },
            }
        }
        return .{ .found = false, .index = lo };
    }

    pub fn put(self: *ToyStore, key: []const u8, value: []const u8) !void {
        const at = find(self.wkeys.items, key);
        const v = try self.allocator.dupe(u8, value);
        if (at.found) {
            self.allocator.free(self.wvalues.items[at.index]);
            self.wvalues.items[at.index] = v;
        } else {
            try self.wkeys.insert(self.allocator, at.index, try self.allocator.dupe(u8, key));
            try self.wvalues.insert(self.allocator, at.index, v);
        }
    }

    pub fn delete(self: *ToyStore, key: []const u8) !bool {
        const at = find(self.wkeys.items, key);
        if (!at.found) return false;
        self.allocator.free(self.wkeys.orderedRemove(at.index));
        self.allocator.free(self.wvalues.orderedRemove(at.index));
        return true;
    }

    pub fn get(self: *ToyStore, key: []const u8) ?[]const u8 {
        const ks = if (self.in_txn) self.wkeys.items else self.keys.items;
        const vs = if (self.in_txn) self.wvalues.items else self.values.items;
        const at = find(ks, key);
        return if (at.found) vs[at.index] else null;
    }

    pub fn abort(self: *ToyStore) void {
        freeList(self.allocator, &self.wkeys);
        freeList(self.allocator, &self.wvalues);
        self.in_txn = false;
    }

    pub fn commit(self: *ToyStore) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        try body.appendNTimes(self.allocator, 0, header_len);
        for (self.wkeys.items, self.wvalues.items) |k, v| {
            var lens: [8]u8 = undefined;
            std.mem.writeInt(u32, lens[0..4], @intCast(k.len), .little);
            std.mem.writeInt(u32, lens[4..8], @intCast(v.len), .little);
            try body.appendSlice(self.allocator, &lens);
            try body.appendSlice(self.allocator, k);
            try body.appendSlice(self.allocator, v);
        }
        if (body.items.len > slot_size) return error.ValueTooLarge;
        const seq = self.seq + 1;
        const b = body.items;
        std.mem.writeInt(u64, b[4..12], seq, .little);
        std.mem.writeInt(u32, b[12..16], @intCast(b.len - header_len), .little);
        std.mem.writeInt(u32, b[0..4], crc32c.checksum(b[4..]), .little);
        const slot: u64 = if (self.mode == .in_place) 0 else seq % 2;
        try self.storage.write(b, slot * slot_size);
        if (self.mode != .no_sync) try self.storage.sync();
        self.seq = seq;
        freeList(self.allocator, &self.keys);
        freeList(self.allocator, &self.values);
        self.keys = self.wkeys;
        self.values = self.wvalues;
        self.wkeys = .empty;
        self.wvalues = .empty;
        self.in_txn = false;
    }

    /// Visit the committed state in key order.
    pub fn scan(self: *ToyStore, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8, []const u8) anyerror!void) !void {
        for (self.keys.items, self.values.items) |k, v| try visit(ctx, k, v);
    }
};

// ---------------------------------------------------------------------------
// Fuzz adapter and the Task 0 acceptance tests: the harness passes the correct toy and
// fails every broken one.
// ---------------------------------------------------------------------------

const fuzz = @import("fuzz.zig");

pub fn ToyTarget(comptime mode: Mode) type {
    return struct {
        const Self = @This();
        store: *ToyStore,
        allocator: std.mem.Allocator,
        fell_back: bool = false,

        pub fn open(allocator: std.mem.Allocator, storage: Storage) anyerror!*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{ .store = try ToyStore.open(allocator, storage, mode), .allocator = allocator };
            return self;
        }
        pub fn deinit(self: *Self) void {
            self.store.deinit();
            self.allocator.destroy(self);
        }
        pub fn begin(self: *Self) anyerror!void {
            try self.store.begin();
        }
        pub fn put(self: *Self, k: []const u8, v: []const u8) anyerror!void {
            try self.store.put(k, v);
        }
        pub fn delete(self: *Self, k: []const u8) anyerror!bool {
            return self.store.delete(k);
        }
        pub fn get(self: *Self, k: []const u8) anyerror!?[]const u8 {
            return self.store.get(k);
        }
        pub fn commit(self: *Self) anyerror!bool {
            try self.store.commit();
            return true;
        }
        pub fn abort(self: *Self) void {
            self.store.abort();
        }
        pub fn scanTxn(self: *Self, c: *fuzz.Collector) anyerror!void {
            for (self.store.wkeys.items, self.store.wvalues.items) |k, v| try c.visit(k, v);
        }
        pub fn scanCommitted(self: *Self, c: *fuzz.Collector) anyerror!void {
            for (self.store.keys.items, self.store.values.items) |k, v| try c.visit(k, v);
        }
        pub fn fellBack(self: *Self) bool {
            return self.fell_back;
        }
    };
}

fn runToy(comptime mode: Mode, seed: u64, ops: u64) !bool {
    const F = fuzz.Fuzzer(ToyTarget(mode));
    var f = try F.initSim(std.testing.allocator, .{ .seed = seed, .ops = ops, .keys = 40, .big_permille = 0 });
    defer f.deinit();
    f.run() catch |e| switch (e) {
        error.FuzzFailed => {
            if (mode != .correct) std.debug.print("toy {t}: {s}\n", .{ mode, f.failureMessage() });
            return false;
        },
        else => return e,
    };
    try std.testing.expectEqual(@as(u64, 0), f.stats.data_loss + f.stats.undetected_corruption);
    try std.testing.expect(f.stats.crashes > 0);
    return true;
}

test "task 0: the harness passes the crash-safe toy store" {
    var seed: u64 = 1;
    while (seed <= 6) : (seed += 1) try std.testing.expect(try runToy(.correct, seed, 3000));
}

test "task 0: the harness fails every broken toy store" {
    inline for (.{ Mode.in_place, Mode.no_sync, Mode.no_checksum }) |mode| {
        var caught = false;
        var seed: u64 = 1;
        while (seed <= 20 and !caught) : (seed += 1) {
            if (!try runToy(mode, seed, 3000)) caught = true;
        }
        if (!caught) std.debug.print("broken toy mode {t} was not caught\n", .{mode});
        try std.testing.expect(caught);
    }
}
