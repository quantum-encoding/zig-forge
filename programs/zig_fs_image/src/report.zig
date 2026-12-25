//! What a checker found.

const std = @import("std");

/// `Kind` is an enum with `isLeftover`.
pub fn Report(comptime Kind: type) type {
    return struct {
        const R = @This();

        pub const Problem = struct {
            kind: Kind,
            /// The first cluster of the file or directory at fault; 0 for the volume.
            start: u32 = 0,
            slot: u32 = 0,
            count: u32 = 1,
        };

        gpa: std.mem.Allocator,
        /// The first `max_kept` of them.
        problems: std.ArrayList(Problem) = .empty,
        leftovers: u64 = 0,
        damage: u64 = 0,
        files: u64 = 0,
        dirs: u64 = 0,
        used: u32 = 0,
        free: u32 = 0,
        bad: u32 = 0,

        pub const max_kept = 1000;

        pub fn deinit(r: *R) void {
            r.problems.deinit(r.gpa);
        }
        pub fn add(r: *R, p: Problem) std.mem.Allocator.Error!void {
            if (p.kind.isLeftover()) r.leftovers += 1 else r.damage += 1;
            if (r.problems.items.len < max_kept) try r.problems.append(r.gpa, p);
        }
        pub fn has(r: *const R, k: Kind) bool {
            return for (r.problems.items) |p| {
                if (p.kind == k) break true;
            } else false;
        }
    };
}
