//! A `Host` on a Linux TAP interface, for tools/demo.py: it answers pings, serves UDP echo on
//! port 7, and does what lines on standard input ask. It prints one line per event.
//!
//! It opens a TAP interface that exists already and never configures one. tools/demo.py makes
//! the interface inside a network namespace of its own.
//!
//!   zig-ipv6-tap <interface> <mac> [temporary] [stable]
//!
//! Commands: ping ADDRESS SIZE | udp ADDRESS PORT SIZE | add ADDRESS/LENGTH | join GROUP |
//! leave GROUP | show | quit

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const linux = std.os.linux;

const Host = ipv6.Host(.{});

var host: Host = undefined;
var out_buffer: [64 * 1024]u8 = undefined;
var out: std.Io.Writer = .fixed(&out_buffer);

fn check(rc: usize, what: []const u8) !usize {
    if (linux.errno(rc) == .SUCCESS) return rc;
    std.debug.print("{s}: {t}\n", .{ what, linux.errno(rc) });
    return error.SystemCall;
}

fn milliseconds() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn openTap(name: []const u8) !i32 {
    // struct ifreq: a 16-octet name, then the flags. IFF_TAP | IFF_NO_PI: Ethernet frames, bare.
    var request: [40]u8 = @splat(0);
    if (name.len > 15) return error.NameTooLong;
    @memcpy(request[0..name.len], name);
    std.mem.writeInt(u16, request[16..18], 0x0002 | 0x1000, .native);
    const fd: i32 = @intCast(try check(linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .NONBLOCK = true }, 0), "/dev/net/tun"));
    _ = try check(linux.ioctl(fd, 0x400454ca, @intFromPtr(&request)), "TUNSETIFF");
    return fd;
}

/// Print what has been written so far.
fn flush() void {
    var rest = out.buffered();
    while (rest.len != 0) {
        const n = linux.write(1, rest.ptr, rest.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        rest = rest[n..];
    }
    out.end = 0;
}

fn say(comptime format: []const u8, args: anytype) void {
    out.print(format ++ "\n", args) catch {}; // a full buffer drops the line; nothing depends on it
    flush();
}

fn onEvent(now: u64, event: ipv6.host.Event) void {
    switch (event) {
        .datagram => |d| {
            const port = std.mem.readInt(u16, d.payload[2..4], .big);
            if (d.protocol != ipv6.packet.proto.udp or port != 7) {
                host.reject(now, d, .{ .unreachable_ = .port });
                return;
            }
            say("udp {f} {d}", .{ d.src, d.payload.len - 8 });
            var reply: [9000]u8 = undefined;
            const r = reply[0..d.payload.len];
            @memcpy(r, d.payload);
            r[0..2].* = d.payload[2..4].*;
            r[2..4].* = d.payload[0..2].*;
            r[6..8].* = .{ 0, 0 };
            host.send(now, .{
                .dst = d.src,
                .src = if (d.dst.isMulticast()) null else d.dst,
                .protocol = ipv6.packet.proto.udp,
                .checksum_at = 6,
                .fragment = true,
            }, r) catch |err| say("error {t}", .{err});
        },
        .echo_reply => |e| say("reply {f} {d} {d}", .{ e.src, e.sequence, e.data.len }),
        .failure => |f| say("failure {f} {t} {d} {d} from {f}", .{ f.dst, f.type, f.code, f.value, f.from }),
    }
}

fn show(now: u64) void {
    for (host.addresses.entries) |slot| if (slot) |e| say("address {f} {t} {t}{s}", .{
        e.addr, e.origin, e.state, if (e.deprecated(now)) " deprecated" else "",
    });
    for (host.neighbors.entries) |slot| if (slot) |e| say("neighbor {f} {t}{s}", .{
        e.addr, e.state, if (e.is_router) " router" else "",
    });
    for (host.routers.entries) |slot| if (slot) |e| say("router {f}", .{e.addr});
    for (host.prefixes.entries) |slot| if (slot) |e| say("prefix {f}", .{e.prefix});
    for (host.destinations.entries) |slot| if (slot) |e| say("destination {f} mtu {d} via {f}", .{
        e.addr, host.pathMtu(now, e.addr), e.next_hop orelse ipv6.Address.unspecified,
    });
    say("host hop-limit {d} link-mtu {d} disabled {}", .{ host.hop_limit, host.link_mtu, host.addresses.disabled });
    say("shown", .{});
}

var sequence: u16 = 0;

/// Do one command. False: quit.
fn command(now: u64, line: []const u8) !bool {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    const name = words.next() orelse return true;
    const data: [8192]u8 = @splat('z');
    if (std.mem.eql(u8, name, "quit")) return false;
    if (std.mem.eql(u8, name, "show")) {
        show(now);
        return true;
    }
    const where = words.next() orelse return error.BadCommand;
    if (std.mem.eql(u8, name, "ping")) {
        const size = try std.fmt.parseInt(u13, words.next() orelse "8", 10);
        sequence +%= 1;
        try host.ping(now, try .parse(where), 77, sequence, data[0..size]);
    } else if (std.mem.eql(u8, name, "udp")) {
        const port = try std.fmt.parseInt(u16, words.next() orelse return error.BadCommand, 10);
        const size = try std.fmt.parseInt(u12, words.next() orelse "8", 10);
        var datagram: [8 + 4096]u8 = undefined;
        std.mem.writeInt(u16, datagram[0..2], 7000, .big);
        std.mem.writeInt(u16, datagram[2..4], port, .big);
        std.mem.writeInt(u16, datagram[4..6], 8 + @as(u16, size), .big);
        datagram[6..8].* = .{ 0, 0 };
        @memcpy(datagram[8..][0..size], data[0..size]);
        // Not fragmented: this is how the demo sees `TooBig` once the path MTU is known.
        try host.send(now, .{ .dst = try .parse(where), .protocol = 17, .checksum_at = 6 }, datagram[0 .. 8 + @as(usize, size)]);
    } else if (std.mem.eql(u8, name, "add")) {
        const slash = std.mem.findScalar(u8, where, '/') orelse return error.BadCommand;
        const len = try std.fmt.parseInt(u8, where[slash + 1 ..], 10);
        if (!host.addAddress(now, try .parse(where[0..slash]), len)) return error.NotAdded;
    } else if (std.mem.eql(u8, name, "join")) {
        try host.join(now, try .parse(where));
    } else if (std.mem.eql(u8, name, "leave")) {
        host.leave(now, try .parse(where));
    } else return error.BadCommand;
    return true;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var arg_buffer: [4096]u8 = undefined;
    var arena: std.heap.FixedBufferAllocator = .init(&arg_buffer);
    const args = try init.args.toSlice(arena.allocator());
    if (args.len < 3) return error.Usage;
    const tap = try openTap(args[1]);
    var mac: ipv6.Mac = undefined;
    var octets = std.mem.splitScalar(u8, args[2], ':');
    for (&mac) |*o| o.* = try std.fmt.parseInt(u8, octets.next() orelse return error.BadMac, 16);

    var seed: [32]u8 = undefined;
    if (try check(linux.getrandom(&seed, seed.len, 0), "getrandom") != seed.len) return error.NoRandomness;
    var secret: [32]u8 = undefined;
    if (try check(linux.getrandom(&secret, secret.len, 0), "getrandom") != secret.len) return error.NoRandomness;
    var settings: ipv6.addrconf.Settings = .{ .mac = mac };
    for (args[3..]) |a| {
        if (std.mem.eql(u8, a, "temporary")) settings.temporary = true;
        if (std.mem.eql(u8, a, "stable")) settings.identifier = .{ .stable = .{ .secret = secret } };
    }
    host.init(milliseconds(), .{ .addresses = settings, .seed = seed });

    var line: [256]u8 = undefined;
    var line_len: usize = 0;
    var frame: [2048]u8 = undefined;
    while (true) {
        const now = milliseconds();
        while (true) {
            const event = host.poll(now);
            if (event) |e| onEvent(now, e);
            var sent = false;
            while (host.nextFrame()) |f| {
                sent = true;
                _ = linux.write(tap, f.ptr, f.len); // a full interface queue loses it, like a wire
            }
            if (event == null and !sent) break;
        }
        const wait: i32 = if (host.nextDeadline()) |at| @intCast(@min(at -| now, 60_000)) else 60_000;
        var fds = [_]linux.pollfd{
            .{ .fd = tap, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 },
        };
        _ = linux.poll(&fds, fds.len, wait);
        if (fds[0].revents & linux.POLL.IN != 0) {
            const n = linux.read(tap, &frame, frame.len);
            if (linux.errno(n) == .SUCCESS) {
                const at = milliseconds();
                if (host.receive(at, frame[0..n])) |e| onEvent(at, e);
            }
        }
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            const n = linux.read(0, line[line_len..].ptr, line.len - line_len);
            if (linux.errno(n) != .SUCCESS or n == 0) return; // standard input closed, or a line too long
            line_len += n;
            while (std.mem.findScalar(u8, line[0..line_len], '\n')) |end| {
                const go_on = command(milliseconds(), line[0..end]) catch |err| blk: {
                    say("error {t}", .{err});
                    break :blk true;
                };
                if (!go_on) return;
                std.mem.copyForwards(u8, &line, line[end + 1 .. line_len]);
                line_len -= end + 1;
            }
        }
    }
}
