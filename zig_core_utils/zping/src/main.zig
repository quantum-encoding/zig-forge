//! zping - send echo requests to a host, as ping of iputils does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const icmp = core.digest.icmp;
const out = core.out;

pub const std_options = core.std_options;

const help =
    \\Usage: zping [OPTION]... DESTINATION
    \\Send echo requests to a host by ICMP, and report the replies.
    \\
    \\  -4                use IPv4
    \\  -6                use IPv6
    \\  -a                sound the terminal's bell for each reply
    \\  -A                send as soon as the reply to the last request is there
    \\  -b                allow pinging a broadcast address
    \\  -B                stay with the first source address
    \\  -c COUNT          stop after COUNT replies
    \\  -C                connect the socket to the destination
    \\  -d                set SO_DEBUG on the socket
    \\  -D                print the time before each line
    \\  -e NUMBER         the number that marks the requests; random by default
    \\  -f                flood: print a dot for each request, and erase it on reply
    \\  -H                show names also for a destination given as a number
    \\  -i INTERVAL       seconds between requests; 1 by default, 0.002 at least for
    \\                      other users than root
    \\  -I INTERFACE      send through this interface, or from this address
    \\  -l COUNT          send so many requests at once at the start
    \\  -L                do not hand multicast packets back to this host
    \\  -m MARK           mark the packets for the firewall
    \\  -M do|dont|want|probe
    \\                    whether packets may be split on the way
    \\  -n                show addresses only as numbers
    \\  -O                report requests that have no reply when the next is sent
    \\  -p PATTERN        fill the packets with these bytes, in hexadecimal
    \\  -q                print only the summary
    \\  -Q CLASS          the class of service of the packets
    \\  -s SIZE           bytes of data in a request; 56 by default
    \\  -S SIZE           the size of the socket's send buffer
    \\  -t TTL            how many routers the packets may pass
    \\  -U                accepted, and has no effect
    \\  -v                also print the number of the requests and repeated replies
    \\                      from a multicast address
    \\  -w SECONDS        stop after this time, or after an error
    \\  -W SECONDS        time to wait for the last reply; 10 by default
    \\  -3                print times in full
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\It needs no privileges where the system offers ICMP sockets to all users: on
    \\macOS, and on Linux for the groups in net.ipv4.ping_group_range. Elsewhere it
    \\needs CAP_NET_RAW or root. It is not meant to be set-user-ID, and gives such
    \\rights up at once.
    \\
    \\Exit status is 0 if there was a reply, 1 if there was none, 2 if trouble.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zping", help, run);
}

const O = enum { v4, v6, bell, adaptive, broadcast, sticky, count, connect, debug, date, ident, flood, names, interval, interface, preload, no_loop, mark, discover, numeric, outstanding, pattern, quiet, class, size, send_buffer, ttl, latency, verbose, deadline, linger, precise, unsupported, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .v4, .s = '4' },
    .{ .id = .v6, .s = '6' },
    .{ .id = .bell, .s = 'a' },
    .{ .id = .adaptive, .s = 'A' },
    .{ .id = .broadcast, .s = 'b' },
    .{ .id = .sticky, .s = 'B' },
    .{ .id = .count, .s = 'c', .arg = .required },
    .{ .id = .connect, .s = 'C' },
    .{ .id = .debug, .s = 'd' },
    .{ .id = .date, .s = 'D' },
    .{ .id = .ident, .s = 'e', .arg = .required },
    .{ .id = .flood, .s = 'f' },
    .{ .id = .unsupported, .s = 'F', .arg = .required },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .names, .s = 'H' },
    .{ .id = .interval, .s = 'i', .arg = .required },
    .{ .id = .interface, .s = 'I', .arg = .required },
    .{ .id = .preload, .s = 'l', .arg = .required },
    .{ .id = .no_loop, .s = 'L' },
    .{ .id = .mark, .s = 'm', .arg = .required },
    .{ .id = .discover, .s = 'M', .arg = .required },
    .{ .id = .numeric, .s = 'n' },
    .{ .id = .unsupported, .s = 'N', .arg = .required },
    .{ .id = .outstanding, .s = 'O' },
    .{ .id = .pattern, .s = 'p', .arg = .required },
    .{ .id = .quiet, .s = 'q' },
    .{ .id = .class, .s = 'Q', .arg = .required },
    .{ .id = .unsupported, .s = 'R' },
    .{ .id = .size, .s = 's', .arg = .required },
    .{ .id = .send_buffer, .s = 'S', .arg = .required },
    .{ .id = .ttl, .s = 't', .arg = .required },
    .{ .id = .unsupported, .s = 'T', .arg = .required },
    .{ .id = .latency, .s = 'U' },
    .{ .id = .verbose, .s = 'v' },
    .{ .id = .version, .s = 'V', .l = "version" },
    .{ .id = .deadline, .s = 'w', .arg = .required },
    .{ .id = .linger, .s = 'W', .arg = .required },
    .{ .id = .precise, .s = '3' },
};

const second = 1000000000;
/// The shortest interval for others than root.
const user_interval = 2000000;
/// The random bytes at the start of the data, by which a reply is known to come from
/// someone who saw the request.
const token_len = 16;
const max_data = 65507;

var bell = false;
var date = false;
var flood = false;
var adaptive = false;
var numeric = false;
var outstanding = false;
var quiet = false;
var verbose = false;
var precise = false;
var interval: u64 = second;
var count: u64 = 0;
var linger: u64 = 10 * second;
var deadline: u64 = 0;

var socket: icmp.Socket = undefined;
var target: icmp.Address = undefined;
var many = false;
var packet: []u8 = undefined;

const State = enum(u8) { unused, waiting, answered, failed };
var states: [65536]State = @splat(.unused);
var times: [65536]u64 = undefined;

var transmitted: u64 = 0;
var received: u64 = 0;
var repeated: u64 = 0;
var corrupted: u64 = 0;
var errors: u64 = 0;
/// Entries of the error queue about packets that did leave, whether counted or not.
var remote_errors: u64 = 0;
/// Within a failed call to send, which reports the error itself.
var sending = false;
var started: u64 = 0;
var last_sent: u64 = 0;
var most_waiting: u64 = 0;
/// Round trips in microseconds: shortest, longest, sum, sum of squares, and eight
/// times the smoothed one.
var least: u64 = std.math.maxInt(u64);
var longest: u64 = 0;
var sum: u128 = 0;
var squares: u128 = 0;
var smooth: u64 = 0;

var stop: std.atomic.Value(bool) = .init(false);
var report: std.atomic.Value(bool) = .init(false);

fn onStop(_: c_int) callconv(.c) void {
    stop.store(true, .monotonic);
}
fn onReport(_: c_int) callconv(.c) void {
    report.store(true, .monotonic);
}

fn usageHint(_: []const []const u8) void {
    usage();
}
fn usage() noreturn {
    core.errOut().write("\n" ++ help);
    core.exit(2);
}

fn number(s: []const u8, low: i64, high: i64) i64 {
    const v = std.fmt.parseInt(i64, s, 10) catch |e| switch (e) {
        error.InvalidCharacter => core.die(1, "invalid argument: '{f}'", .{core.digest.login.clean(s)}),
        error.Overflow => return outOfRange(s, low, high),
    };
    if (std.mem.indexOfScalar(u8, s, '_') != null) core.die(1, "invalid argument: '{s}'", .{s});
    return if (v < low or v > high) outOfRange(s, low, high) else v;
}
fn outOfRange(s: []const u8, low: i64, high: i64) noreturn {
    core.die(1, "invalid argument: '{s}': out of range: {d} <= value <= {d}", .{ s, low, high });
}

/// Seconds with a fraction, as nanoseconds; null if that makes no sense.
fn seconds(s: []const u8) ?u64 {
    for (s) |x| if (!std.ascii.isDigit(x) and x != '.') return null;
    const v = std.fmt.parseFloat(f64, s) catch return null;
    return if (v > 2147483) null else @intFromFloat(@round(v * second));
}

fn now() u64 {
    const t = sys.now(.mono);
    return @as(u64, @intCast(t.sec)) * second + t.nsec;
}

fn run(args: []const []const u8) u8 {
    // Set-user-ID would let everyone flood and mark; nothing here needs it.
    if (sys.geteuid() != sys.getuid()) sys.setuid(sys.getuid()) catch |e| core.dieErr(2, e, "cannot give up privileges", .{});

    var family: icmp.Family = .any;
    var broadcast = false;
    var sticky = false;
    var connected = false;
    var names = false;
    var debug = false;
    var no_loop = false;
    var interval_set = false;
    var ident: ?u16 = null;
    var device: ?[]const u8 = null;
    var source: ?icmp.Address = null;
    var preload: u64 = 1;
    var mark: ?i32 = null;
    var discover: ?i32 = null;
    var class: ?i32 = null;
    var ttl: ?i32 = null;
    var send_buffer: ?i32 = null;
    var size: usize = 56;
    var pattern: ?[]const u8 = null;
    const root = sys.getuid() == 0;

    var p: P = .init(args, &options);
    p.hint = usageHint;
    p.usage_status = 2;
    while (p.next()) |o| {
        const v = o.value orelse "";
        switch (o.id) {
            .v4 => family = one(family, .v4),
            .v6 => family = one(family, .v6),
            .bell => bell = true,
            .adaptive => adaptive = true,
            .broadcast => broadcast = true,
            .sticky => sticky = true,
            .count => count = @intCast(number(v, 1, std.math.maxInt(i64))),
            .connect => connected = true,
            .debug => debug = true,
            .date => date = true,
            .ident => ident = @intCast(number(v, 0, 65535)),
            .flood => flood = true,
            .names => names = true,
            .interval => {
                interval = seconds(v) orelse core.die(2, "bad timing interval: {f}", .{core.digest.login.clean(v)});
                interval_set = true;
            },
            .interface => if (icmp.parseAddress(v)) |a| {
                source = a;
            } else {
                device = v;
            },
            .preload => {
                preload = @intCast(number(v, 1, 65536));
                if (!root and preload > 3) core.die(2, "cannot set preload to value greater than 3: {d}", .{preload});
            },
            .no_loop => no_loop = true,
            .mark => mark = @bitCast(@as(u32, @intCast(number(v, 0, std.math.maxInt(u32))))),
            .discover => discover = for ([_][]const u8{ "dont", "want", "do", "probe" }, 0..) |n, i| {
                if (std.mem.eql(u8, n, v)) break @intCast(i);
            } else core.die(2, "invalid -M argument: {f}", .{core.digest.login.clean(v)}),
            .numeric => numeric = true,
            .outstanding => outstanding = true,
            .pattern => pattern = bytesOf(v),
            .quiet => quiet = true,
            .class => class = classOf(v),
            .size => {
                size = @intCast(number(v, 0, std.math.maxInt(i32)));
                if (size > max_data) core.die(1, "invalid -s value: '{d}': out of range: 0 <= value <= {d}", .{ size, max_data });
            },
            .send_buffer => send_buffer = @intCast(number(v, 1, std.math.maxInt(i32))),
            .ttl => ttl = @intCast(number(v, 0, 255)),
            .latency => {},
            .verbose => verbose = true,
            .deadline => deadline = @as(u64, @intCast(number(v, 0, std.math.maxInt(i32)))) * second,
            .linger => linger = seconds(v) orelse core.die(2, "bad linger time: {f}", .{core.digest.login.clean(v)}),
            .precise => precise = true,
            .unsupported => core.die(2, "-F, -N, -R and -T are not supported", .{}),
            .help => core.help(),
            .version => core.version(),
        }
    }
    if (p.operands.items.len == 0) core.die(2, "usage error: Destination address required", .{});
    if (p.operands.items.len > 1) usage();
    const host = p.operands.items[0];
    const shown = core.digest.login.clean(host);

    var literal = false;
    target = if (icmp.parseAddress(host)) |a| a: {
        literal = true;
        const mapped = a.v6 and std.mem.eql(u8, a.bytes[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff });
        if (mapped or (family == .v4 and a.v6) or (family == .v6 and !a.v6)) core.die(2, "{f}: Address family for hostname not supported", .{shown});
        break :a a;
    } else choose(host, family, device, class);
    if (source) |s| if (s.v6 != target.v6) core.die(2, "{f}: Address family for hostname not supported", .{shown});
    if (literal and !names) numeric = true;
    if (device) |d| if (target.v6 and target.scope == 0 and (target.isLinkLocal() or target.isMulticast())) {
        target.scope = icmp.interfaceIndex(d) orelse 0;
    };
    if ((target.isLinkLocal() or (target.v6 and target.bytes[0] == 0xff and target.bytes[1] & 15 == 2)) and target.scope == 0) core.die(2, "{f}: a link-local address needs an interface: ADDRESS%INTERFACE", .{shown});

    const v6 = target.v6;
    socket = icmp.Socket.open(v6) catch |e| {
        core.fail(e, "socket", .{});
        if (sys.is_linux and (e == error.EPERM or e == error.EACCES)) core.warn("needs CAP_NET_RAW, or a group in net.ipv4.ping_group_range", .{});
        return 2;
    };
    const way = icmp.route(&target, device, broadcast, class) catch |e| {
        if (e == error.EACCES and !broadcast) core.die(2, "Do you want to ping broadcast? Then -b. If not, check your local firewall rules", .{});
        if (device != null and (e == error.ENODEV or e == error.ENXIO)) core.dieErr(2, e, "SO_BINDTODEVICE {f}", .{core.digest.login.clean(device.?)});
        core.dieErr(2, e, "connect", .{});
    };
    target = way.target;
    if (device) |d| socket.setInterface(d) catch |e| core.dieErr(2, e, "SO_BINDTODEVICE {f}", .{core.digest.login.clean(d)});
    const from: ?icmp.Address = source orelse if (sticky) way.source else null;
    socket.bind(if (from) |*f| f else null, ident) catch |e| core.dieErr(2, e, "bind", .{});
    many = target.isMulticast();
    if (broadcast) {
        many = true;
        core.errOut().write("WARNING: pinging broadcast address\n");
        socket.set(.broadcast, 1) catch |e| core.dieErr(2, e, "cannot set broadcasting", .{});
    }
    if (debug) socket.set(.debug, 1) catch |e| core.fail(e, "WARNING: SO_DEBUG", .{});
    if (mark) |m| socket.set(.mark, m) catch |e| core.fail(e, "WARNING: failed to set mark: {d}", .{@as(u32, @bitCast(m))});
    if (discover) |m| socket.set(.discover, m) catch |e| core.dieErr(2, e, "IP_MTU_DISCOVER", .{});
    if (class) |x| socket.set(.class, x) catch |e| core.dieErr(2, e, "cannot set class of service", .{});
    if (ttl) |x| {
        socket.set(.multicast_ttl, x) catch |e| core.dieErr(2, e, "cannot set multicast time-to-live", .{});
        socket.set(.ttl, x) catch |e| core.dieErr(2, e, "cannot set unicast time-to-live", .{});
    }
    if (no_loop) socket.set(.multicast_loop, 0) catch |e| core.dieErr(2, e, "cannot disable multicast loopback", .{});
    // Requests and replies of the largest size have to fit.
    socket.set(.receive_buffer, 1 << 18) catch {};
    if (send_buffer) |x| {
        socket.set(.send_buffer, x) catch |e| core.fail(e, "WARNING: SO_SNDBUF", .{});
    } else if (size > 4096) socket.set(.send_buffer, 1 << 17) catch {};
    socket.wantDetails();
    if (connected) socket.connectTo(&target) catch |e| core.dieErr(2, e, "connect", .{});

    packet = core.alloc(u8, icmp.header_len + size);
    const data = packet[icmp.header_len..];
    for (data, 0..) |*b, i| b.* = if (pattern) |x| x[i % x.len] else @truncate(i);
    if (size >= token_len) sys.random(data[0..token_len]) catch |e| core.dieErr(2, e, "cannot get random bytes", .{});

    if (pattern) |x| out.print("PATTERN: 0x{x}\n", .{x});
    out.print("PING {f} ({f}) ", .{ shown, target });
    if (device != null or from != null) out.print("from {f} {f}: ", .{ from orelse way.source, core.digest.login.clean(device orelse "") });
    if (v6) out.print("{d} data bytes\n", .{size}) else out.print("{d}({d}) bytes of data.\n", .{ size, size + 28 });
    out.flush();

    if (flood and !interval_set) interval = 0;
    if (!root and interval < user_interval) core.die(2, "cannot flood, minimal interval for user must be >= 2 ms, use -i 0.002 (or higher)", .{});
    if (!root and broadcast and interval < second) core.die(2, "minimal interval for broadcast ping for user must be >= 1000 ms, use -i 1 (or higher)", .{});

    // Interrupt and alarm: finish with the summary. Quit: a line in between.
    for ([_]u32{ 2, 14 }) |s| sys.onSignal(s, .{ .call = onStop }) catch {};
    sys.onSignal(3, .{ .call = onReport }) catch {};
    loop(preload);
    return finish(host);
}

fn one(a: icmp.Family, b: icmp.Family) icmp.Family {
    if (a != .any and a != b) core.die(2, "only one -4 or -6 option may be specified", .{});
    return b;
}

/// A byte that may be written in hexadecimal.
fn classOf(s: []const u8) i32 {
    const v = std.fmt.parseInt(u32, s, 0) catch core.die(2, "bad TOS value: {f}", .{core.digest.login.clean(s)});
    if (v > 255) core.die(2, "the decimal value of TOS bits must be in range 0-255: {d}", .{v});
    return @intCast(v);
}

fn bytesOf(s: []const u8) []const u8 {
    for (s) |x| if (!std.ascii.isHex(x)) core.die(2, "patterns must be specified as hex digits: {f}", .{core.digest.login.clean(s)});
    if (s.len == 0) core.die(2, "patterns must be specified as hex digits: ", .{});
    const n = @min((s.len + 1) / 2, token_len);
    const r = core.alloc(u8, n);
    for (r, 0..) |*b, i| b.* = std.fmt.parseInt(u8, s[2 * i .. @min(2 * i + 2, s.len)], 16) catch unreachable;
    return r;
}

/// An address of a host: the first of IPv6 that there is a way to, else of IPv4.
fn choose(host: []const u8, family: icmp.Family, device: ?[]const u8, class: ?i32) icmp.Address {
    const all = icmp.resolve(host, family) catch |e| switch (e) {
        error.Unknown => core.die(2, "{f}: Name or service not known", .{core.digest.login.clean(host)}),
        error.Unavailable => core.die(2, "{f}: Temporary failure in name resolution", .{core.digest.login.clean(host)}),
    };
    for ([_]bool{ true, false }) |v6| for (all) |a| {
        if (a.v6 != v6) continue;
        _ = icmp.route(&a, device, true, class) catch continue;
        return a;
    };
    return all[0];
}

// ── Sending and receiving ───────────────────────────────────────────────────

fn loop(preload: u64) void {
    started = now();
    last_sent = started;
    const end: u64 = if (deadline > 0) started + deadline else std.math.maxInt(u64);
    var burst = preload;
    var next = started;
    var give_up: ?u64 = null;
    while (!stop.load(.monotonic) and !out.failed()) {
        if (report.swap(false, .monotonic)) status();
        if (count > 0 and received + errors >= count) return;
        if (deadline > 0 and errors > 0) return;
        const t = now();
        if (t >= end) return;
        var until = end;
        // With a deadline it goes on until there are enough replies.
        if (count == 0 or transmitted < count or deadline > 0) {
            if (t >= next) {
                send(t);
                if (burst > 1) {
                    burst -= 1;
                    continue;
                }
                // Without an interval, wait for the reply, though not for long.
                next = t + if (interval == 0) second / 100 else interval;
            } else if (adaptive or interval == 0) {
                if (states[@as(u16, @truncate(transmitted))] != .waiting) next = @min(next, last_sent + interval);
            }
            until = @min(until, next);
        } else {
            const at = give_up orelse last_sent + if (received > 0) @max(2 * longest * 1000, interval) else linger;
            give_up = at;
            if (t >= at) return;
            until = @min(until, at);
        }
        // Not for longer than a second, as a signal may come just before the wait.
        const u = now();
        if (until > u) socket.wait(@min(until - u, second));
        drain();
    }
}

fn send(t: u64) void {
    const last: u16 = @truncate(transmitted);
    if (outstanding and transmitted > 0 and states[last] == .waiting and !quiet and !flood) {
        stamp();
        out.print("no answer yet for icmp_seq={d}\n", .{last});
        out.flush();
    }
    const seq = last +% 1;
    icmp.request(packet, socket.v6, socket.ident, seq);
    states[seq] = .waiting;
    times[seq] = t;
    transmitted += 1;
    last_sent = t;
    const before = errors;
    for (0..16) |tries| {
        socket.send(packet, &target) catch |e| {
            // An error about an earlier request can come out here; then try again.
            const failed = remote_errors;
            sending = true;
            drain();
            sending = false;
            if (tries < 15 and (remote_errors > failed or e == error.ENOBUFS)) continue;
            core.fail(e, "sendmsg", .{});
            states[seq] = .failed;
            if (errors == before) errors += 1;
        };
        break;
    }
    if (flood and !quiet) {
        out.byte('.');
        out.flush();
    }
}

fn drain() void {
    var b: [65536 + 128]u8 = undefined;
    // Bounded, so that a flood from outside cannot keep it here.
    for (0..256) |_| {
        const x = socket.receive(&b, true) catch null orelse break;
        failure(&x);
    }
    for (0..256) |_| {
        if (count > 0 and received >= count) return;
        const x = socket.receive(&b, false) catch |e| {
            // What the error queue told already shows up as an error here too.
            if (e == error.ENETDOWN or e == error.EBADF) core.dieErr(2, e, "recvmsg", .{});
            return;
        } orelse return;
        const t = now();
        if (x.cut) continue;
        switch (icmp.parse(x.bytes, socket.v6, !socket.v6 and (socket.raw or !sys.is_linux))) {
            .reply => |r| if (r.ident == socket.ident) reply(r.seq, r.data, r.ttl orelse x.ttl, r.intact, &(x.from orelse continue), t),
            // Linux has reported this one in the error queue.
            .fault => |f| if (!sys.is_linux and f.ident == socket.ident and f.to.eql(&target)) {
                note(f.seq, &(x.from orelse continue), f.kind, f.code, f.info);
            },
            .other => {},
        }
    }
}

/// An entry of the error queue: the request itself, and what became of it.
fn failure(x: *const icmp.Received) void {
    const f = x.fault orelse return;
    if (f.local) {
        errors += 1;
        if (quiet or sending) return;
        const e = core.errno.from(@enumFromInt(@as(u16, @truncate(f.number))));
        if (e == error.EMSGSIZE) core.warn("local error: message too long, mtu={d}", .{f.info}) else core.warn("local error: {s}", .{core.errno.message(e)});
        return;
    }
    remote_errors += 1;
    const q = icmp.echoOf(x.bytes, socket.v6) orelse return;
    if (q[0] != socket.ident) return;
    // Linux gives the pointer of a parameter problem without the bytes after it.
    const info = if (!socket.v6 and f.kind == 12) f.info << 24 else f.info;
    note(q[1], &(f.by orelse return), f.kind, f.code, info);
}

/// Report an error about a request, once.
fn note(seq: u16, by: *const icmp.Address, kind: u8, code: u8, info: u32) void {
    if (states[seq] != .waiting) return;
    // A redirect or a call to slow down is advice for the system; the request goes on.
    if (!socket.v6 and (kind == 4 or kind == 5)) return;
    states[seq] = .failed;
    errors += 1;
    if (!socket.v6) most_waiting = @max(most_waiting, waitingSince(seq));
    if (quiet) return;
    if (flood) {
        out.write("\x08E");
    } else {
        stamp();
        var b: [96]u8 = undefined;
        out.write("From ");
        address(by);
        out.print(" icmp_seq={d} {s}\n", .{ seq, icmp.describe(&b, socket.v6, kind, code, info) });
    }
    out.flush();
}

/// How many requests have gone out from this one on.
fn waitingSince(seq: u16) u64 {
    return @as(u64, @as(u16, @truncate(transmitted)) -% seq) + 1;
}

fn reply(seq: u16, data: []const u8, ttl: ?u8, intact: bool, from: *const icmp.Address, t: u64) void {
    if (states[seq] == .unused) return;
    const sent = packet[icmp.header_len..];
    const timed = sent.len >= token_len;
    if (data.len > sent.len) return;
    if (timed) {
        if (data.len < token_len or !std.mem.eql(u8, data[0..token_len], sent[0..token_len])) return;
    } else if (!std.mem.eql(u8, data, sent) or !(many or from.eql(&target))) return;

    const again = states[seq] == .answered;
    const us = (t -| times[seq]) / 1000;
    if (!intact) corrupted += 1 else if (again) repeated += 1 else {
        received += 1;
        states[seq] = .answered;
        most_waiting = @max(most_waiting, waitingSince(seq));
    }
    if (timed and intact) {
        least = @min(least, us);
        longest = @max(longest, us);
        sum += us;
        squares += @as(u128, us) * us;
        smooth = if (smooth == 0) us * 8 else smooth + us - smooth / 8;
        if (adaptive) interval = @max(smooth / 8 * 1000, @as(u64, if (sys.getuid() == 0) 0 else user_interval));
    }
    if (quiet) return;
    defer out.flush();
    if (flood) return out.write("\x08 \x08");
    stamp();
    out.print("{d} bytes from ", .{data.len + icmp.header_len});
    address(from);
    out.print(": icmp_seq={d}", .{seq});
    if (verbose) out.print(" ident={d}", .{socket.ident});
    if (ttl) |x| out.print(" ttl={d}", .{x});
    if (data.len < sent.len) return out.write(" (truncated)\n");
    if (timed) {
        out.write(" time=");
        round(us);
        out.write(" ms");
    }
    if (!intact) out.write(" (BAD CHECKSUM!)") else if (again and (!many or verbose)) out.write(" (DUP!)");
    if (!many and !from.eql(&target)) out.write(" (DIFFERENT ADDRESS!)");
    for (data, sent, 0..) |x, y, i| if (x != y) {
        out.print("\nwrong data byte #{d} should be 0x{x} but was 0x{x}", .{ i, y, x });
        if (timed) for (data[token_len..], 0..) |z, k| {
            if (k % 32 == 0) out.print("\n#{d}\t", .{k + token_len});
            out.print("{x} ", .{z});
        };
        break;
    };
    if (bell) out.byte(7);
    out.byte('\n');
}

// ── Printing ────────────────────────────────────────────────────────────────

fn stamp() void {
    if (!date) return;
    const t = sys.now(.real);
    out.print("[{d}.{d:0>6}] ", .{ t.sec, t.nsec / 1000 });
}

fn address(a: *const icmp.Address) void {
    if (!numeric) if (icmp.nameOf(a)) |n| return out.print("{f} ({f})", .{ core.digest.login.clean(n), a.* });
    out.print("{f}", .{a.*});
}

/// Milliseconds with three digits, or four if that many stand before the point.
fn round(us: u64) void {
    if (precise or us < 1000) return milli(us);
    if (us >= 100000 - 50) return out.print("{d}", .{(us + 500) / 1000});
    if (us >= 10000 - 5) return out.print("{d}.{d}", .{ (us + 50) / 1000, (us + 50) % 1000 / 100 });
    out.print("{d}.{d:0>2}", .{ (us + 5) / 1000, (us + 5) % 1000 / 10 });
}

fn milli(us: u64) void {
    out.print("{d}.{d:0>3}", .{ us / 1000, us % 1000 });
}

/// The line that a quit signal asks for.
fn status() void {
    out.flush();
    const e = core.errOut();
    const lost = transmitted -| received;
    e.print("\r{d}/{d} packets, {d}% loss", .{ received, transmitted, if (transmitted > 0) lost * 100 / transmitted else 0 });
    if (received > 0 and packet.len >= icmp.header_len + token_len) {
        const mean: u64 = @intCast(sum / (received + repeated));
        e.write(", min/avg/ewma/max = ");
        for ([_]u64{ least, mean, smooth / 8, longest }, 0..) |x, i| e.print("{s}{d}.{d:0>3}", .{ if (i > 0) "/" else "", x / 1000, x % 1000 });
        e.write(" ms");
    }
    e.byte('\n');
    e.flush();
}

fn finish(host: []const u8) u8 {
    out.print("\n--- {f} ping statistics ---\n", .{core.digest.login.clean(host)});
    out.print("{d} packets transmitted, {d} received", .{ transmitted, received });
    if (repeated > 0) out.print(", +{d} duplicates", .{repeated});
    if (corrupted > 0) out.print(", +{d} corrupted", .{corrupted});
    if (errors > 0) out.print(", +{d} errors", .{errors});
    const elapsed = (last_sent - started) / 1000;
    if (transmitted > 0) {
        out.write(", ");
        // Of single precision, as in the original.
        const loss: f32 = @floatCast(@as(f64, @floatFromInt((transmitted -| received) * 100)) / @as(f64, @floatFromInt(transmitted)));
        core.digest.float.print(out, .{}, loss);
        out.print("% packet loss, time {d}ms", .{elapsed / 1000});
    }
    out.byte('\n');
    var between: []const u8 = "";
    if (received > 0 and packet.len >= icmp.header_len + token_len) {
        const n: u128 = received + repeated;
        const mean = sum / n;
        out.write("rtt min/avg/max/mdev = ");
        milli(least);
        out.byte('/');
        milli(@intCast(mean));
        out.byte('/');
        milli(longest);
        out.byte('/');
        milli(std.math.sqrt(@as(u64, @intCast(@min(squares / n -| mean * mean, std.math.maxInt(u64))))));
        out.write(" ms");
        between = ", ";
    }
    if (most_waiting > 1) {
        out.print("{s}pipe {d}", .{ between, most_waiting });
        between = ", ";
    }
    if (received > 0 and packet.len >= icmp.header_len + token_len) {
        if (transmitted > 1 and (interval == 0 or flood or adaptive)) {
            out.print("{s}ipg/ewma ", .{between});
            milli(elapsed / (transmitted - 1));
            out.byte('/');
            milli(smooth / 8);
            out.write(" ms");
        }
    }
    out.byte('\n');
    if (received == 0 or (deadline > 0 and received < count)) return 1;
    return 0;
}
