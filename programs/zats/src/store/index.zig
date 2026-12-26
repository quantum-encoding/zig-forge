//! Which messages a store has: by sequence, and per subject the last one.

const std = @import("std");
const NameMap = @import("../hash.zig").NameMap;
const matches = @import("../subject.zig").matches;

pub fn Index(comptime Place: type) type {
    return struct {
        const Self = @This();

        pub const Subject = struct {
            name: []const u8,
            count: u64,
            /// The highest sequence that may be its last one.
            last: u64,
        };
        pub const Entry = struct {
            subject: *Subject,
            timestamp_ns: i64,
            raw_size: u64,
            place: Place,
        };

        entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
        subjects: NameMap(*Subject) = .empty,
        bytes: u64 = 0,
        name_bytes: u64 = 0,
        last_seq: u64 = 0,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Self) void {
            self.entries.deinit(self.allocator);
            var it = self.subjects.valueIterator();
            while (it.next()) |s| self.free(s.*);
            self.subjects.deinit(self.allocator);
        }

        fn free(self: *Self, s: *Subject) void {
            self.allocator.free(s.name);
            self.allocator.destroy(s);
        }

        /// Makes everything that can fail, so that `add` cannot.
        pub fn prepare(self: *Self, name: []const u8) !*Subject {
            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            if (self.subjects.get(name)) |s| return s;
            try self.subjects.ensureUnusedCapacity(self.allocator, 1);
            const s = try self.allocator.create(Subject);
            errdefer self.allocator.destroy(s);
            s.* = .{ .name = try self.allocator.dupe(u8, name), .count = 0, .last = 0 };
            self.subjects.putAssumeCapacity(s.name, s);
            self.name_bytes += name.len;
            return s;
        }

        /// For a `prepare` that nothing followed.
        pub fn forget(self: *Self, s: *Subject) void {
            if (s.count > 0) return;
            _ = self.subjects.remove(s.name);
            self.name_bytes -= s.name.len;
            self.free(s);
        }

        /// Returns what had this sequence before.
        pub fn add(self: *Self, seq: u64, entry: Entry) ?Entry {
            entry.subject.count += 1;
            entry.subject.last = @max(entry.subject.last, seq);
            const old = self.remove(seq);
            self.entries.putAssumeCapacity(seq, entry);
            self.bytes += entry.raw_size;
            self.last_seq = @max(self.last_seq, seq);
            return old;
        }

        /// The result's subject may be gone.
        pub fn remove(self: *Self, seq: u64) ?Entry {
            const e = (self.entries.fetchRemove(seq) orelse return null).value;
            self.bytes -= e.raw_size;
            e.subject.count -= 1;
            self.forget(e.subject);
            return e;
        }

        pub fn lastOf(self: *Self, name: []const u8) ?u64 {
            const s = self.subjects.get(name) orelse return null;
            // Every step down is made once: what is passed never comes back.
            while (s.last > 0) : (s.last -= 1) {
                if (self.entries.get(s.last)) |e| if (e.subject == s) return s.last;
            }
            return null;
        }

        /// The sequences of all that match, in order.
        pub fn select(self: *Self, filter: ?[]const u8) ![]u64 {
            var list: std.ArrayListUnmanaged(u64) = .empty;
            errdefer list.deinit(self.allocator);
            var it = self.entries.iterator();
            while (it.next()) |e| {
                if (filter) |f| if (!matches(f, e.value_ptr.subject.name)) continue;
                try list.append(self.allocator, e.key_ptr.*);
            }
            std.mem.sortUnstable(u64, list.items, {}, std.sort.asc(u64));
            return list.toOwnedSlice(self.allocator);
        }

        /// An estimate from above of its own memory.
        pub fn footprint(self: *const Self) u64 {
            return (@as(u64, self.entries.capacity()) * (@sizeOf(Entry) + 9)) +
                (@as(u64, self.subjects.capacity()) * 40) + self.subjects.count() * 96 + self.name_bytes;
        }
    };
}

test "the last message of a subject when later ones go" {
    var x: Index(void) = .{ .allocator = std.testing.allocator };
    defer x.deinit();
    for (1..11) |seq| {
        const s = try x.prepare(if (seq % 5 == 0) "rare" else "often");
        _ = x.add(seq, .{ .subject = s, .timestamp_ns = 0, .raw_size = 3, .place = {} });
    }
    try std.testing.expectEqual(10, x.lastOf("rare"));
    _ = x.remove(10);
    try std.testing.expectEqual(5, x.lastOf("rare"));
    _ = x.remove(5);
    try std.testing.expectEqual(null, x.lastOf("rare"));
    try std.testing.expectEqual(1, x.subjects.count());
    try std.testing.expectEqual(8 * 3, x.bytes);
    try std.testing.expectEqual(10, x.last_seq);
    const some = try x.select("*");
    defer std.testing.allocator.free(some);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 6, 7, 8, 9 }, some);
}
