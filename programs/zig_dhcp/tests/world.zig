//! A wire with simulated time, a server on it, and a disk that forgets what was not made durable.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ip4 = dhcp.ip4;
const frame = dhcp.frame;
const journal = dhcp.journal;
const Address = ip4.Address;

pub const gpa = std.testing.allocator;
pub const server_mac: ip4.Mac = .{ 2, 0, 0, 0, 0, 0xfe };

pub const Disk = struct {
    file: std.ArrayList(u8) = .empty,
    new: std.ArrayList(u8) = .empty,
    writes: usize = 0,
    rewrites: usize = 0,
    /// Calls that still work; the one after fails half way.
    budget: usize = std.math.maxInt(usize),

    pub fn deinit(d: *Disk) void {
        d.file.deinit(gpa);
        d.new.deinit(gpa);
    }
    pub fn storage(d: *Disk) journal.Storage {
        return .{ .ctx = d, .vtable = &.{ .append = append, .begin = begin, .add = add, .commit = commit } };
    }
    fn of(ctx: *anyopaque) *Disk {
        return @ptrCast(@alignCast(ctx));
    }
    fn spend(d: *Disk) bool {
        if (d.budget == 0) return false;
        d.budget -= 1;
        return true;
    }
    fn append(ctx: *anyopaque, bytes: []const u8) journal.Error!void {
        const d = of(ctx);
        d.writes += 1;
        const ok = d.spend();
        d.file.appendSlice(gpa, if (ok) bytes else bytes[0 .. bytes.len / 2]) catch return error.StorageFailed;
        if (!ok) return error.StorageFailed;
    }
    fn begin(ctx: *anyopaque) journal.Error!void {
        const d = of(ctx);
        if (!d.spend()) return error.StorageFailed;
        d.new.clearRetainingCapacity();
    }
    fn add(ctx: *anyopaque, bytes: []const u8) journal.Error!void {
        const d = of(ctx);
        if (!d.spend()) return error.StorageFailed;
        d.new.appendSlice(gpa, bytes) catch return error.StorageFailed;
    }
    fn commit(ctx: *anyopaque) journal.Error!void {
        const d = of(ctx);
        if (!d.spend()) return error.StorageFailed;
        std.mem.swap(std.ArrayList(u8), &d.file, &d.new);
        d.rewrites += 1;
    }
};

/// The whole records of a file.
pub const Records = struct {
    bytes: []const u8,
    pub fn next(r: *Records) error{}!?*const [journal.record_len]u8 {
        if (r.bytes.len < journal.record_len) return null;
        defer r.bytes = r.bytes[journal.record_len..];
        return r.bytes[0..journal.record_len];
    }
};

pub fn startServer(d: *Disk, subnets: []const dhcp.server.Subnet, now: u64) !dhcp.Server {
    const copy = try gpa.dupe(u8, d.file.items);
    defer gpa.free(copy);
    var r: Records = .{ .bytes = copy };
    return dhcp.Server.init(gpa, .{ .subnets = subnets, .seed = @splat(7), .now = now, .storage = d.storage() }, &r);
}

/// One client on one wire with a server.
pub const Wire = struct {
    now: u64 = 1_000_000,
    client: dhcp.Client,
    server: ?*dhcp.Server,
    /// Another host with this address answers ARP.
    squatter: ?Address = null,
    log: std.ArrayList(u8) = .empty,
    sent: std.ArrayList(dhcp.message.Type) = .empty,
    bound: ?dhcp.client.Lease = null,
    lost: ?dhcp.client.Lost = null,
    conflicts: usize = 0,
    renewals: usize = 0,

    pub fn deinit(w: *Wire) void {
        w.sent.deinit(gpa);
    }

    pub fn drain(w: *Wire) !void {
        var buf: [frame.max_frame]u8 = undefined;
        while (w.client.poll(w.now, &buf)) |o| switch (o) {
            .event => |e| switch (e) {
                .bound => |l| w.bound = l.*,
                .renewed => |l| {
                    w.bound = l.*;
                    w.renewals += 1;
                },
                .lost => |l| {
                    w.bound = null;
                    w.lost = l.why;
                },
                .conflict => w.conflicts += 1,
            },
            .send => |f| try w.deliver(f),
        };
    }

    fn deliver(w: *Wire, f: []const u8) !void {
        switch (frame.parse(f, .verify) orelse return error.BadFrameSent) {
            .arp => |a| if (w.squatter) |s| if (a.target.eql(s)) {
                var buf: [42]u8 = undefined;
                w.client.receive(w.now, frame.writeArp(&buf, .{ .op = .reply, .sender_mac = .{ 2, 9, 9, 9, 9, 9 }, .sender = s, .target_mac = a.sender_mac, .target = a.sender }), .verify);
            },
            .udp => |u| {
                try w.sent.append(gpa, (try dhcp.message.Message.parse(u.payload)).type);
                const s = w.server orelse return;
                var out: [dhcp.message.max_len]u8 = undefined;
                const r = s.receive(w.now / 1000, .{ .link = 0, .mac = u.src_mac, .src = u.src, .payload = u.payload }, &out) orelse return;
                var buf: [frame.max_frame]u8 = undefined;
                @memcpy(buf[frame.headers..][0..r.payload.len], r.payload);
                w.client.receive(w.now, frame.wrapUdp(&buf, .{
                    .src_mac = server_mac,
                    .dst_mac = if (r.to == .broadcast) ip4.broadcast_mac else w.client.options.mac,
                    .src = r.subnet.server,
                    .dst = .broadcast,
                    .src_port = 67,
                    .dst_port = 68,
                    .payload = buf[frame.headers..][0..r.payload.len],
                }), .verify);
            },
        }
    }

    /// Let time pass until `until`.
    pub fn run(w: *Wire, until: u64) !void {
        try w.drain();
        while (true) {
            const next = w.client.nextDeadline();
            if (next > until) break;
            w.now = @max(w.now, next);
            try w.drain();
        }
        w.now = until;
    }
};
