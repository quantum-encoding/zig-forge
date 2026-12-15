//! The reference model the fuzzer checks every store against: an ordered map with the
//! same transaction semantics (one write transaction, commit or abort, immutable
//! committed states). Deliberately naive: sorted arrays, linear merges.
//!
//! All bytes live in one arena owned by the oracle; committed states are immutable
//! slices into it, so the fuzzer can keep several (durable, in flight, a reader's
//! snapshot) without copying values.

const std = @import("std");

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// A committed state: entries sorted by key, no duplicates.
pub const State = []const Entry;

const Change = struct {
    key: []const u8,
    /// null = deleted in this transaction.
    value: ?[]const u8,
};

pub const Oracle = struct {
    arena: std.heap.ArenaAllocator,
    committed: State = &.{},
    /// The open write transaction's changes, sorted by key.
    changes: std.ArrayList(Change) = .empty,
    in_txn: bool = false,

    pub fn init(backing: std.mem.Allocator) Oracle {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *Oracle) void {
        self.arena.deinit();
    }

    fn alloc(self: *Oracle) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn begin(self: *Oracle) void {
        std.debug.assert(!self.in_txn);
        self.changes = .empty;
        self.in_txn = true;
    }

    fn findChange(self: *const Oracle, key: []const u8) struct { found: bool, index: usize } {
        var lo: usize = 0;
        var hi: usize = self.changes.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, self.changes.items[mid].key, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ .found = true, .index = mid },
            }
        }
        return .{ .found = false, .index = lo };
    }

    fn record(self: *Oracle, key: []const u8, value: ?[]const u8) !void {
        std.debug.assert(self.in_txn);
        const v: ?[]const u8 = if (value) |x| try self.alloc().dupe(u8, x) else null;
        const at = self.findChange(key);
        if (at.found) {
            self.changes.items[at.index].value = v;
        } else {
            try self.changes.insert(self.alloc(), at.index, .{ .key = try self.alloc().dupe(u8, key), .value = v });
        }
    }

    pub fn put(self: *Oracle, key: []const u8, value: []const u8) !void {
        try self.record(key, value);
    }

    /// Returns whether the key existed.
    pub fn delete(self: *Oracle, key: []const u8) !bool {
        const existed = self.get(key) != null;
        if (existed) try self.record(key, null);
        return existed;
    }

    /// The value as the open transaction (or, outside one, the committed state) sees it.
    pub fn get(self: *const Oracle, key: []const u8) ?[]const u8 {
        if (self.in_txn) {
            const at = self.findChange(key);
            if (at.found) return self.changes.items[at.index].value;
        }
        return lookup(self.committed, key);
    }

    /// The state the open transaction would commit. Does not end the transaction.
    pub fn pendingState(self: *Oracle) !State {
        std.debug.assert(self.in_txn);
        var out: std.ArrayList(Entry) = .empty;
        const base = self.committed;
        const ch = self.changes.items;
        var i: usize = 0;
        var j: usize = 0;
        while (i < base.len or j < ch.len) {
            const take_change = j < ch.len and (i >= base.len or std.mem.order(u8, ch[j].key, base[i].key) != .gt);
            if (take_change) {
                if (i < base.len and std.mem.eql(u8, ch[j].key, base[i].key)) i += 1;
                if (ch[j].value) |v| try out.append(self.alloc(), .{ .key = ch[j].key, .value = v });
                j += 1;
            } else {
                try out.append(self.alloc(), base[i]);
                i += 1;
            }
        }
        return out.items;
    }

    pub fn commit(self: *Oracle) !State {
        const s = try self.pendingState();
        self.committed = s;
        self.in_txn = false;
        return s;
    }

    pub fn abort(self: *Oracle) void {
        self.in_txn = false;
    }

    /// Replace the committed state (after recovery picked one of the acceptable states).
    pub fn reset(self: *Oracle, state: State) void {
        std.debug.assert(!self.in_txn);
        self.committed = state;
    }

    /// The view of the open transaction as a full sorted state (for scan checks).
    pub fn view(self: *Oracle) !State {
        return if (self.in_txn) self.pendingState() else self.committed;
    }
};

pub fn lookup(state: State, key: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = state.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, state[mid].key, key)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return state[mid].value,
        }
    }
    return null;
}

/// Index of the first entry with key >= `key`.
pub fn lowerBound(state: State, key: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = state.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (std.mem.order(u8, state[mid].key, key) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "oracle: transactions commit, abort and merge in key order" {
    var o = Oracle.init(std.testing.allocator);
    defer o.deinit();
    o.begin();
    try o.put("b", "2");
    try o.put("a", "1");
    try o.put("c", "3");
    try std.testing.expectEqualStrings("1", o.get("a").?);
    const s1 = try o.commit();
    try std.testing.expectEqual(@as(usize, 3), s1.len);
    try std.testing.expectEqualStrings("a", s1[0].key);

    o.begin();
    try std.testing.expect(try o.delete("b"));
    try std.testing.expect(!try o.delete("zz"));
    try o.put("a", "1'");
    try std.testing.expect(o.get("b") == null);
    o.abort();
    try std.testing.expectEqualStrings("2", o.get("b").?);
    try std.testing.expectEqualStrings("1", o.get("a").?);

    o.begin();
    _ = try o.delete("b");
    const s2 = try o.commit();
    try std.testing.expectEqual(@as(usize, 2), s2.len);
    try std.testing.expectEqualStrings("c", s2[1].key);
    // s1 is untouched by later commits.
    try std.testing.expectEqual(@as(usize, 3), s1.len);
}
