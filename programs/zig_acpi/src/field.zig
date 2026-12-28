//! Reading and writing fields: a region's own, those behind a bank, those behind an
//! index. Each kind stands on the one before, so none can go in circles.
const std = @import("std");
const names = @import("namespace.zig");
const convert = @import("convert.zig");
const host = @import("host.zig");
const Node = names.Node;
const Field = names.Field;

pub const Error = error{ NotAllowed, Refused, NoHandler, OutsideRegion, WrongKind, NotSupported, TooLong, Busy };

pub const Access = struct {
    host: *const host.Host,
    touch: host.Touch,
    /// Accesses made, and how many there may be.
    steps: *u64,
    most: u64,

    fn count(a: Access) Error!void {
        a.steps.* += 1;
        if (a.steps.* > a.most) return error.TooLong;
    }
    fn read(a: Access, region: *Node, at: u64, bytes: u8) Error!u64 {
        try a.count();
        if (region.object == .region) if (region.object.region.table) |t| {
            if (at > t.len or bytes > t.len - at) return error.OutsideRegion;
            var x: u64 = 0;
            for (t[@intCast(at)..][0..bytes], 0..) |b, k| x |= @as(u64, b) << @intCast(8 * k);
            return x;
        };
        if (a.touch == .nothing) return error.NotAllowed;
        const f = a.host.read orelse return error.NoHandler;
        const x = try f(a.host.ctx, try place(region, at, bytes));
        return if (bytes == 8) x else x & (@as(u64, 1) << @intCast(8 * @as(u8, bytes))) - 1;
    }
    fn write(a: Access, region: *Node, at: u64, bytes: u8, value: u64) Error!void {
        try a.count();
        if (region.object == .region and region.object.region.table != null) return error.Refused;
        if (a.touch != .all) return error.NotAllowed;
        const f = a.host.write orelse return error.NoHandler;
        try f(a.host.ctx, try place(region, at, bytes), value);
    }
    fn place(region: *Node, at: u64, bytes: u8) Error!host.Place {
        // The name may have been given to something else since.
        if (region.object != .region) return error.WrongKind;
        const r = region.object.region;
        if (at > r.length or bytes > r.length - at) return error.OutsideRegion;
        const address = std.math.add(u64, r.address, at) catch return error.OutsideRegion;
        _ = std.math.add(u64, address, bytes - 1) catch return error.OutsideRegion;
        return .{ .space = r.space, .region = region, .address = address, .bytes = bytes };
    }

    // ---- One access of the field's width ----

    const Way = enum { read, write };
    /// `at` counts bytes in what the field lies in.
    fn unit(a: Access, comptime way: Way, f: *const Field, at: u64, bytes: u8, value: u64) Error!u64 {
        return switch (f.in) {
            .region, .bank => a.direct(way, f, at, bytes, value),
            .index => |x| {
                const index = try simple(x.index);
                const data = try simple(x.data);
                try a.whole(.write, index, at);
                if (way == .read) return a.whole(.read, data, 0);
                try a.whole(.write, data, value);
                return 0;
            },
            .buffer => unreachable,
        };
    }
    fn direct(a: Access, comptime way: Way, f: *const Field, at: u64, bytes: u8, value: u64) Error!u64 {
        const region = switch (f.in) {
            .region => |n| n,
            .bank => |b| blk: {
                const select = try simple(b.bank);
                if (select.in != .region) return error.NotSupported;
                try a.bits(.write, select, b.value, .plain);
                break :blk b.region;
            },
            else => unreachable,
        };
        if (way == .read) return a.read(region, at, bytes);
        try a.write(region, at, bytes, value);
        return 0;
    }
    fn simple(n: *Node) Error!*const Field {
        if (n.object != .field) return error.WrongKind;
        const f = &n.object.field;
        return switch (f.in) {
            .region, .bank => f,
            else => error.NotSupported,
        };
    }
    fn whole(a: Access, comptime way: Way, f: *const Field, value: u64) Error!(if (way == .read) u64 else void) {
        return a.bits(way, f, value, .banked);
    }
    /// All of a field of at most 64 bits that does not lie behind an index. `depth` keeps
    /// the bank's own selector from being behind a bank.
    fn bits(a: Access, comptime way: Way, f: *const Field, value: u64, comptime depth: enum { plain, banked }) Error!(if (way == .read) u64 else void) {
        if (f.len > 64) return error.NotSupported;
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        const one = struct {
            fn go(b: Access, comptime w: Way, g: *const Field, at: u64, n: u8, x: u64) Error!u64 {
                if (depth == .banked) return b.direct(w, g, at, n, x);
                if (w == .read) return b.read(g.in.region, at, n);
                try b.write(g.in.region, at, n, x);
                return 0;
            }
        }.go;
        try a.run(way, f, &raw, one);
        if (way == .read) return std.mem.readInt(u64, &raw, .little);
    }

    // ---- Accesses put together ----

    /// How many bytes one access takes.
    fn size(f: *const Field, limit: ?u64) Error!u8 {
        return switch (f.access.width) {
            1 => 1,
            2 => 2,
            3 => 4,
            4 => 8,
            5 => error.NotSupported,
            // Free to choose: the smallest that takes it at once, if the region has room for it.
            else => blk: {
                const first = f.at / 8;
                const last = (f.at + f.len - 1) / 8;
                for ([_]u8{ 1, 2, 4 }) |n| {
                    if (first / n != last / n) continue;
                    if (limit) |l| if ((first / n + 1) * n > l) break;
                    break :blk n;
                }
                break :blk 1;
            },
        };
    }
    fn limitOf(f: *const Field) ?u64 {
        const n = switch (f.in) {
            .region => |r| r,
            .bank => |b| b.region,
            else => return null,
        };
        return if (n.object == .region) n.object.region.length else null;
    }
    fn run(a: Access, comptime way: Way, f: *const Field, data: []u8, comptime one: anytype) Error!void {
        const n = try size(f, limitOf(f));
        const wide: u64 = @as(u64, n) * 8;
        if (way == .read) @memset(data, 0);
        const end = f.at + f.len;
        var at = f.at / wide * wide;
        while (at < end) : (at += wide) {
            var raw: [8]u8 = @splat(0);
            const from = @max(at, f.at);
            const to = @min(at + wide, end);
            if (way == .read) {
                std.mem.writeInt(u64, &raw, try one(a, .read, f, at / 8, n, 0), .little);
                var part: [8]u8 = undefined;
                convert.getBits(&part, &raw, @intCast(from - at), @intCast(to - from));
                convert.putBits(data, @intCast(from - f.at), @intCast(to - from), &part);
                continue;
            }
            if (to - from != wide) switch (f.access.update) {
                0 => std.mem.writeInt(u64, &raw, try one(a, .read, f, at / 8, n, 0), .little),
                1 => raw = @splat(0xFF),
                else => {},
            };
            for (from..to) |bit| {
                const k: usize = @intCast(bit - f.at);
                const on = k / 8 < data.len and data[k / 8] >> @intCast(k % 8) & 1 != 0;
                convert.putBits(&raw, @intCast(bit - at), 1, &.{@intFromBool(on)});
            }
            const x = std.mem.readInt(u64, &raw, .little);
            _ = try one(a, .write, f, at / 8, n, if (n == 8) x else x & (@as(u64, 1) << @intCast(wide)) - 1);
        }
    }
    /// The whole field into or out of `data`, of which bits past its end count as 0.
    pub fn move(a: Access, comptime way: Way, f: *const Field, data: []u8) Error!void {
        if (f.in == .buffer) {
            const b = f.in.buffer.data;
            a.steps.* += f.len / 64;
            if (way == .read) convert.getBits(data, b, @intCast(f.at), @intCast(f.len)) else convert.putBits(b, @intCast(f.at), @intCast(f.len), data);
            return;
        }
        if (f.len == 0) return;
        const locked = f.access.lock and a.touch == .all and a.host.lock != null;
        if (locked and !a.host.lock.?(a.host.ctx, true)) return error.Busy;
        defer if (locked) {
            _ = a.host.lock.?(a.host.ctx, false);
        };
        return a.run(way, f, data, unit);
    }
};
