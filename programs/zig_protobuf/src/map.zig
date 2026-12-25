//! A map field. Entries stay in a slice, sorted by key when they come from a decoder or `init`:
//! no hash that input could be made to collide in, and the same map always gives the same octets.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Map(comptime K: type, comptime V: type) type {
    return struct {
        /// Of two entries with one key, the later one counts.
        entries: []const Entry = &.{},
        /// The entries are in order of key and no key is there twice. Leave it false for
        /// entries set by hand; `get` is then linear.
        sorted: bool = false,

        const Self = @This();
        pub const Key = K;
        pub const Value = V;
        pub const Entry = struct { key: K, value: V };

        pub fn init(arena: Allocator, entries: []const Entry) Allocator.Error!Self {
            const own = try arena.dupe(Entry, entries);
            return .{ .entries = own[0..sort(own)], .sorted = true };
        }

        pub fn get(m: Self, key: K) ?V {
            return if (m.getPtr(key)) |p| p.* else null;
        }

        pub fn getPtr(m: Self, key: K) ?*const V {
            if (m.sorted) {
                const i = std.sort.binarySearch(Entry, m.entries, key, compare) orelse return null;
                return &m.entries[i].value;
            }
            var i = m.entries.len;
            while (i > 0) {
                i -= 1;
                if (order(m.entries[i].key, key) == .eq) return &m.entries[i].value;
            }
            return null;
        }

        /// Puts the entries in order and drops all but the last of each key. Returns how many
        /// are left.
        pub fn sort(entries: []Entry) usize {
            std.sort.block(Entry, entries, {}, lessThan);
            var n: usize = 0;
            for (entries) |e| {
                if (n > 0 and order(entries[n - 1].key, e.key) == .eq) n -= 1;
                entries[n] = e;
                n += 1;
            }
            return n;
        }

        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return order(a.key, b.key) == .lt;
        }

        fn compare(key: K, e: Entry) std.math.Order {
            return order(key, e.key);
        }

        fn order(a: K, b: K) std.math.Order {
            return switch (K) {
                []const u8 => std.mem.order(u8, a, b),
                bool => std.math.order(@intFromBool(a), @intFromBool(b)),
                else => std.math.order(a, b),
            };
        }
    };
}
