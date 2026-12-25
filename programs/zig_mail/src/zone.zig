//! A resolver over a list of records, for tests and for `zmail`'s zone files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dns = @import("dns.zig");

pub const Entry = struct {
    name: []const u8,
    data: union(enum) { record: dns.Record, alias: []const u8, failure },
};

pub const Zone = struct {
    entries: []const Entry,
    questions: usize = 0,

    pub fn resolver(z: *Zone) dns.Resolver {
        return .{ .ctx = z, .queryFn = query };
    }

    fn query(ctx: ?*anyopaque, a: Allocator, asked: []const u8, kind: dns.Type) dns.Error!dns.Answer {
        const z: *Zone = @ptrCast(@alignCast(ctx.?));
        z.questions += 1;
        var name = asked;
        for (0..8) |_| {
            var out: std.ArrayList(dns.Record) = .empty;
            var known = false;
            var alias: ?[]const u8 = null;
            for (z.entries) |e| {
                // A name with names below it exists (RFC 8020).
                known = known or dns.isWithin(e.name, name);
                if (!std.ascii.eqlIgnoreCase(e.name, name)) continue;
                switch (e.data) {
                    .failure => return error.DnsFailed,
                    .alias => |to| alias = to,
                    .record => |r| if (r == kind) try out.append(a, r),
                }
            }
            name = alias orelse return if (known) .{ .records = out.items } else .no_name;
        }
        return error.DnsFailed;
    }
};
