//! zntp: ask several time servers, set the clock at boot, keep it right afterwards.

const std = @import("std");
const zntp = @import("root.zig");
const os = @import("os.zig");
const time = zntp.time;
const config = zntp.config;
const keeper = zntp.keeper;
const Io = std.Io;
const tls = @import("zig_tls");
const ke = @import("ke.zig");
const nts = zntp.nts;
const IpAddress = Io.net.IpAddress;

const usage =
    \\Usage: zntp [options] query|once|daemon
    \\
    \\  query    Show how wrong the clock is; change nothing
    \\  once     Correct the clock once and exit
    \\  daemon   Correct the clock at start, then keep it right
    \\
    \\  -c FILE           Configuration file (default /etc/zntp.conf, if present)
    \\  -s HOST[:PORT]    Server to ask instead of the configured ones; repeatable
    \\  -t SECONDS        Time limit of query and once (default 30)
    \\  -h                Show this help
    \\
    \\Exit status: 0 done, 1 failed, 2 wrong usage or configuration, 3 no agreement on the time
    \\
;

const default_config = "/etc/zntp.conf";
const Mode = enum { query, once, daemon };

const exit_usage = 2;
const exit_no_time = 3;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "zntp: " ++ fmt ++ "\n", args) catch return;
    _ = std.posix.system.write(1, line.ptr, line.len);
}

fn refuse(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zntp: " ++ fmt ++ "\n", args);
    std.process.exit(exit_usage);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var mode: ?Mode = null;
    var path: ?[]const u8 = null;
    var limit: i64 = 30;
    var chosen: config.Config = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = std.posix.system.write(1, usage, usage.len);
            return;
        } else if (std.mem.eql(u8, arg, "-c")) {
            path = args.next() orelse refuse("-c needs a file", .{});
        } else if (std.mem.eql(u8, arg, "-s")) {
            const text = args.next() orelse refuse("-s needs a server", .{});
            const server = config.parseServer(text) orelse refuse("not a server: {s}", .{text});
            chosen.addServer(server) catch refuse("too many servers", .{});
        } else if (std.mem.eql(u8, arg, "-t")) {
            limit = std.fmt.parseInt(u16, args.next() orelse "", 10) catch 0;
            if (limit == 0) refuse("-t needs a number of seconds", .{});
        } else if (std.meta.stringToEnum(Mode, arg)) |m| {
            if (mode != null) refuse("more than one command", .{});
            mode = m;
        } else refuse("unknown argument: {s}\n{s}", .{ arg, usage });
    }
    const what = mode orelse refuse("no command\n{s}", .{usage});

    var cfg: config.Config = .{};
    if (Io.Dir.cwd().readFileAlloc(init.io, path orelse default_config, arena, .limited(64 * 1024))) |text| {
        var problem: config.Problem = .{};
        cfg = config.parse(text, &problem) catch
            refuse("{s}:{d}: {s}", .{ path orelse default_config, problem.line, problem.text });
    } else |e| if (path != null or e != error.FileNotFound) refuse("cannot read {s}: {t}", .{ path orelse default_config, e });
    if (chosen.server_count > 0) {
        cfg.servers = chosen.servers;
        cfg.server_count = chosen.server_count;
        cfg.min_agree = null;
    }
    // Read while still root: the file may not be readable afterwards.
    var roots: tls.trust.Bundle = .empty;
    for (cfg.list()) |s| if (s.nts) {
        loadRoots(init.io, arena, &roots, cfg.trusted_certs);
        break;
    };

    var start_ppb: i64 = 0;
    var ask: ?os.Pipes = null;
    var can_slew = false;
    if (what != .query) {
        if (!os.can_set_clock) refuse("setting the clock is not supported on this system", .{});
        if (!os.isRoot()) refuse("setting the clock needs root", .{});
        can_slew = os.canSlew();
        const clock: os.SystemClock = .{
            .drift_file = if (cfg.drift_file) |f| try arena.dupeSentinel(u8, f, 0) else null,
            .drift_temporary = try std.fmt.allocPrintSentinel(arena, "{s}.new", .{cfg.drift_file orelse ""}, 0),
        };
        if (cfg.drift_file) |f| if (Io.Dir.cwd().readFileAlloc(init.io, f, arena, .limited(4096))) |text| {
            start_ppb = zntp.discipline.parseDrift(text) orelse 0;
        } else |_| {};
        switch (os.split()) {
            .keeper => |k| {
                keep(k.pipes, clock, cfg.sanity_bound);
                std.process.exit(os.reap(k.child));
            },
            .network => |pipes| {
                os.dropPrivileges(cfg.user_id);
                ask = pipes;
            },
        }
    }

    var loop = Loop.init(cfg, init.gpa, init.io, &roots, ask, can_slew, start_ppb);
    std.process.exit(loop.run(what, limit));
}

/// Unix seconds to judge certificates by. A clock from before this program was made is wrong for
/// certain, so the floor is the better guess.
fn certificateTime() i64 {
    return @max(@divFloor(os.wall(), time.ns_per_s), time.default_floor);
}

fn loadRoots(io: Io, arena: std.mem.Allocator, roots: *tls.trust.Bundle, path: ?[]const u8) void {
    const now = certificateTime();
    if (path) |p| {
        const pem = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(tls.credentials.max_bundle_len)) catch |e| refuse("cannot read {s}: {t}", .{ p, e });
        tls.trust.addRootsFromPem(arena, roots, pem, now) catch |e| refuse("{s}: {t}", .{ p, e });
    } else roots.rescan(arena, io, .{ .nanoseconds = @as(i96, now) * time.ns_per_s }) catch |e| refuse("cannot read the system's certificates: {t}", .{e});
    if (roots.map.count() == 0) refuse("no certificates to check NTS servers against", .{});
}

/// The privileged process: serve until the network process ends.
fn keep(pipes: os.Pipes, clock: os.SystemClock, bound: u32) void {
    var guard: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = @as(i64, bound) * time.ns_per_s };
    var request: keeper.Request = undefined;
    while (os.readAll(pipes.in, std.mem.asBytes(&request))) {
        const status: i64 = @intFromEnum(keeper.handle(&guard, clock, request));
        if (!os.writeAll(pipes.out, std.mem.asBytes(&status))) return;
    }
}

const Peer = struct {
    server: config.Server,
    fd: ?os.Fd = null,
    address: ?IpAddress = null,
    /// When to look the name up; the wait doubles after each failure.
    lookup_at: i64 = 0,
    lookup_wait: i64 = 5 * time.ns_per_s,
    requests_at_lookup: u64 = 0,
    /// Keys and cookies of an NTS server; without them it is not asked.
    session: ?nts.Session = null,
    /// Key establishments that failed in a row.
    failures: u32 = 0,
    /// `address` is not this server's own: its key establishment named another.
    redirected: bool = false,

    fn dropSession(p: *Peer) void {
        if (p.session) |*s| {
            std.crypto.secureZero(u8, &s.c2s);
            std.crypto.secureZero(u8, &s.s2c);
        }
        p.session = null;
    }
};

/// For connecting, the TLS handshake and the answer. Longer than a slow path needs, short enough
/// that a dead server does not hold up the others for long.
const establish_timeout = 5 * time.ns_per_s;

const Loop = struct {
    client: zntp.Client,
    discipline: zntp.Discipline,
    peers: [zntp.client.max_sources]Peer = undefined,
    count: usize,
    gpa: std.mem.Allocator,
    io: Io,
    roots: *const tls.trust.Bundle,
    ask: ?os.Pipes,
    can_slew: bool,
    synchronized: bool = false,
    refusing: bool = false,
    applied_ppb: i64,
    saved_at: i64,

    fn init(cfg: config.Config, gpa: std.mem.Allocator, io: Io, roots: *const tls.trust.Bundle, ask: ?os.Pipes, can_slew: bool, start_ppb: i64) Loop {
        const list = cfg.list();
        var l: Loop = .{
            .client = zntp.Client.init(.{
                .min_poll = cfg.min_poll,
                .max_poll = cfg.max_poll,
                .min_agree = cfg.min_agree,
                .precision = os.precision(),
            }) catch refuse("bad options", .{}),
            .discipline = .init(.{
                .min_poll = cfg.min_poll,
                .max_poll = cfg.max_poll,
                .sanity_bound = @as(i64, cfg.sanity_bound) * time.ns_per_s,
                .step_only = !can_slew,
            }),
            .count = list.len,
            .gpa = gpa,
            .io = io,
            .roots = roots,
            .ask = ask,
            .can_slew = can_slew,
            .applied_ppb = 0,
            .saved_at = os.raw(),
        };
        l.client.frequency = @as(f64, @floatFromInt(start_ppb)) / 1e9;
        if (start_ppb != 0) l.client.frequency_unsure = 0; // measured before
        for (list, 0..) |s, i| {
            _ = l.client.add(zntp.client.never, s.nts) catch refuse("too many servers", .{});
            l.peers[i] = .{ .server = s };
        }
        return l;
    }

    fn run(l: *Loop, mode: Mode, limit: i64) u8 {
        const started = os.raw();
        if (l.can_slew and l.client.frequency != 0) l.setFrequency();
        while (true) {
            l.lookUp();
            const now = os.raw();
            if (mode != .daemon and now - started >= limit * time.ns_per_s) {
                say("no agreement on the time from {d} servers, {d} needed", .{ l.count, l.client.quorum() });
                return exit_no_time;
            }
            while (l.client.expired(now)) |i| {
                l.hangUp(i);
                // The last request of a burst may be the one that gets no answer.
                if (!l.synchronized) l.correct();
            }
            if (mode != .daemon and l.synchronized) return 0;
            while (l.client.confirmedKiss()) |k| switch (k.code) {
                // It no longer knows our keys (RFC 8915 section 5.7).
                .nts_nak => l.renew(k.source, .keep),
                .deny, .restrict => {
                    say("{s} refuses to serve us with these keys", .{l.peers[k.source].server.host});
                    l.renew(k.source, .drop);
                },
                .rate => say("{s} asks for fewer requests", .{l.peers[k.source].server.host}),
                .other => {},
            };
            while (l.client.next(os.raw(), os.random)) |r| l.transmit(r);

            var wake = l.client.nextWake() orelse zntp.client.never;
            for (l.peers[0..l.count]) |p| wake = @min(wake, p.lookup_at);
            if (mode != .daemon) wake = @min(wake, started + limit * time.ns_per_s);
            if (wake == zntp.client.never) {
                say("every server refused us", .{});
                return 1;
            }
            if (!l.listen(wake)) return 1;
            if (mode != .daemon and l.synchronized) return 0;
        }
    }

    /// Wait for answers until `wake`. False when the privileged process is gone.
    fn listen(l: *Loop, wake: i64) bool {
        var fds: [zntp.client.max_sources + 1]std.posix.pollfd = undefined;
        var who: [fds.len]usize = undefined;
        var n: usize = 0;
        for (l.peers[0..l.count], 0..) |p, i| if (p.fd) |fd| {
            fds[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            who[n] = i;
            n += 1;
        };
        const sockets = n;
        if (l.ask) |a| {
            fds[n] = .{ .fd = a.in, .events = 0, .revents = 0 };
            n += 1;
        }
        const left = std.math.clamp(wake -| os.raw(), 0, 3600 * time.ns_per_s);
        os.wait(fds[0..n], @intCast(@divFloor(left + 999_999, 1_000_000)));
        const arrived = os.raw();
        if (l.ask != null and fds[n - 1].revents != 0) return false;

        for (fds[0..sockets], who[0..sockets]) |f, i| {
            if (f.revents == 0) continue;
            var buf: [zntp.packet.max_datagram]u8 = undefined;
            // The network may say that nobody is there, but anyone can say that: the answer may
            // still come, and without one the request times out by itself.
            const datagram = os.receive(f.fd, &buf) orelse continue;
            const verdict: nts.Verdict = if (l.peers[i].session) |*s| s.verify(datagram) else .bad;
            if (verdict == .kiss) {
                _ = l.client.unprotectedKiss(i, datagram);
                continue;
            }
            const outcome = l.client.receive(i, datagram, arrived, verdict == .authentic);
            if (l.client.sources[i].nonce == null) l.hangUp(i);
            switch (outcome) {
                .sample => {
                    l.peers[i].failures = 0;
                    l.correct();
                },
                .kiss_denied => say("{s} refuses to serve us; not asking again", .{l.peers[i].server.host}),
                .kiss_nts_nak => l.renew(i, .keep),
                .kiss_rate => say("{s} asks for fewer requests", .{l.peers[i].server.host}),
                else => {},
            }
        }
        return true;
    }

    fn hangUp(l: *Loop, i: usize) void {
        if (l.peers[i].fd) |fd| os.close(fd);
        l.peers[i].fd = null;
    }

    fn transmit(l: *Loop, r: zntp.client.Request) void {
        const p = &l.peers[r.source];
        l.hangUp(r.source);
        const fd = os.connectUdp(p.address orelse return) catch return;
        p.fd = fd;
        var buf: [zntp.packet.max_datagram]u8 = undefined;
        const datagram: []const u8 = if (!p.server.nts) &r.header else protected: {
            // Without keys an attempt at new ones is due already; to renew here would put it off.
            const s = if (p.session) |*s| s else return;
            // Out of cookies: every answer since the last eight requests was lost.
            break :protected s.protect(&r.header, os.random, &buf) catch return l.renew(r.source, .drop);
        };
        l.client.sent(r.source, os.raw());
        if (!os.send(fd, datagram)) l.hangUp(r.source);
        // Eight polls in vain: the name may have a new address.
        const s = &l.client.sources[r.source];
        if (s.reach == 0 and s.requests >= p.requests_at_lookup + 8) p.lookup_at = os.raw();
    }

    /// Establish new keys with an NTS server, but not at once every time. The old ones are used
    /// until then if they are kept.
    fn renew(l: *Loop, i: usize, old: enum { keep, drop }) void {
        const p = &l.peers[i];
        l.hangUp(i);
        if (old == .drop) p.dropSession();
        if (p.lookup_at != zntp.client.never) return; // arranged already
        p.failures +|= 1;
        p.lookup_at = os.raw() +| if (p.failures == 1) 0 else @as(i64, nts.retryDelay(p.failures - 1)) * time.ns_per_s;
    }

    /// Where to ask an NTS server for the time, with fresh keys for it in `p.session`.
    fn establish(l: *Loop, p: *Peer) ?IpAddress {
        const at = resolve(l.io, p.server.host, p.server.nts_port) orelse {
            if (p.failures == 0) say("{s}: no address", .{p.server.host});
            return null;
        };
        var made = attempt(l, p, at) catch |e| {
            if (p.failures == 0) say("{s}: no NTS keys: {t}", .{ p.server.host, e });
            return null;
        };
        defer made.wipe();
        const port = made.port orelse p.server.port;
        const address = if (made.host()) |h| resolve(l.io, h, port) orelse return null else moved: {
            var same = at;
            same.setPort(port);
            break :moved same;
        };
        p.dropSession();
        p.session = made.session;
        p.redirected = made.host() != null;
        return address;
    }

    fn attempt(l: *Loop, p: *const Peer, at: IpAddress) !ke.Established {
        var stream = try os.Stream.connect(at, os.raw() +| establish_timeout);
        defer stream.close();
        return ke.establish(l.gpa, &stream, .{ .host = p.server.host, .roots = l.roots, .now = certificateTime() });
    }

    /// Resolve names that are due, but not while an answer is on its way: a slow lookup would
    /// make it look late.
    fn lookUp(l: *Loop) void {
        for (l.client.sources[0..l.count]) |s| if (s.nonce != null) return;
        for (l.peers[0..l.count], 0..) |*p, i| {
            if (os.raw() < p.lookup_at) continue;
            if (l.client.sources[i].state != .active) {
                p.lookup_at = zntp.client.never;
                continue;
            }
            const found = if (p.server.nts) l.establish(p) else resolve(l.io, p.server.host, p.server.port);
            if (found) |a| if (l.taken(a, i)) |other| {
                // One machine under two names must not have two votes. It keeps the vote of its
                // own name, whoever else points at it.
                const loser = if (l.peers[other].redirected and !p.redirected) other else i;
                say("{s} is the same machine as another server; not used", .{l.peers[loser].server.host});
                l.setAside(loser);
                if (loser == i) continue;
            };
            if (found == null) {
                p.failures +|= 1;
                if (p.server.nts) { // RFC 8915 section 4.2
                    p.lookup_at = os.raw() +| @as(i64, nts.retryDelay(p.failures)) * time.ns_per_s;
                    continue;
                }
                p.lookup_at = os.raw() +| p.lookup_wait;
                p.lookup_wait = @min(p.lookup_wait * 2, 1024 * time.ns_per_s);
                continue;
            }
            p.lookup_at = zntp.client.never;
            p.lookup_wait = 5 * time.ns_per_s;
            // With new keys a request in flight can no longer be answered.
            if (p.server.nts or p.address == null or !std.meta.eql(p.address, found)) {
                p.address = found;
                l.client.restart(i, os.raw());
            }
            p.requests_at_lookup = l.client.sources[i].requests;
        }
    }

    /// The other server that is asked at this address.
    fn taken(l: *const Loop, address: IpAddress, except: usize) ?usize {
        for (l.peers[0..l.count], 0..) |p, i| if (i != except and std.meta.eql(p.address, @as(?IpAddress, address))) return i;
        return null;
    }

    /// Do not ask a server, and forget what it said, until its name is looked up again.
    fn setAside(l: *Loop, i: usize) void {
        const p = &l.peers[i];
        l.hangUp(i);
        p.dropSession();
        p.address = null;
        p.lookup_at = os.raw() +| 3600 * time.ns_per_s;
        l.client.restart(i, zntp.client.never);
    }

    fn correct(l: *Loop) void {
        const reading = zntp.clock.compare(os) orelse {
            if (!l.refusing) say("held up too often to read the clock", .{});
            l.refusing = true;
            return;
        };
        const now = reading.raw;
        const wall_minus_raw = reading.wall_minus_raw;
        const e = l.client.correction(now, wall_minus_raw) orelse return;
        const offset = e.unix_minus_raw -| wall_minus_raw;
        const agree = @popCount(e.truechimers);
        if (l.ask == null) {
            if (l.synchronized) return;
            say("the clock is {s} by {d:.6} s, error at most {d:.6} s, {d} of {d} servers agree, {d} authenticated", .{
                if (offset < 0) "fast" else "slow", @abs(time.toSeconds(offset)), e.distance, agree, l.count, l.authenticated(e.truechimers),
            });
            l.synchronized = true;
            return;
        }
        const first = !l.synchronized;
        const action = l.discipline.act(now, offset, e);
        const status: keeper.Status = switch (action) {
            .none => .done,
            .step => l.request(.step, e.unix_minus_raw),
            .slew => l.request(.slew, offset),
            .refuse => .refused,
            .wait => return,
        };
        if (status != .done) {
            if (first) l.discipline.notDone();
            if (!l.refusing) say("not correcting the clock by {d:.3} s: {t}", .{ time.toSeconds(offset), status });
            l.refusing = true;
            return;
        }
        l.refusing = false;
        l.synchronized = true;
        if (action == .step) {
            say("clock stepped {s}by {d:.6} s, {d} of {d} servers agree", .{ if (e.rough) "roughly " else "", time.toSeconds(offset), agree, l.count });
        } else if (first) say("clock {s} by {d:.6} s, {d} of {d} servers agree", .{
            if (action == .slew) "slewing" else "off", time.toSeconds(offset), agree, l.count,
        });

        if (!e.rough and l.client.learnFrequency(e.truechimers)) {
            if (l.can_slew) l.setFrequency();
            if (now - l.saved_at >= 3600 * time.ns_per_s) {
                l.saved_at = now;
                if (l.request(.save_drift, l.ppb()) != .done) say("cannot write the drift file", .{});
            }
        }
        l.client.setPoll(l.discipline.poll);
    }

    fn authenticated(l: *const Loop, truechimers: u16) usize {
        var n: usize = 0;
        for (l.peers[0..l.count], 0..) |p, i| n += @intFromBool(p.server.nts and truechimers >> @intCast(i) & 1 != 0);
        return n;
    }

    fn ppb(l: *const Loop) i64 {
        return @intFromFloat(@round(std.math.clamp(l.client.frequency, -zntp.frequency.max, zntp.frequency.max) * 1e9));
    }

    fn setFrequency(l: *Loop) void {
        const p = l.ppb();
        if (p == l.applied_ppb) return;
        if (l.request(.frequency, p) == .done) l.applied_ppb = p;
    }

    fn request(l: *Loop, op: keeper.Op, value: i64) keeper.Status {
        const pipes = l.ask orelse return .unsupported;
        const message: keeper.Request = .{ .op = @intFromEnum(op), .value = value };
        var status: i64 = undefined;
        if (!os.writeAll(pipes.out, std.mem.asBytes(&message)) or !os.readAll(pipes.in, std.mem.asBytes(&status)))
            os.fatal("the clock process ended", .{});
        return @enumFromInt(status);
    }
};

fn resolve(io: Io, host: []const u8, port: u16) ?IpAddress {
    if (IpAddress.parse(host, port)) |a| return a else |_| {}
    const name = Io.net.HostName.init(host) catch return null;
    for ([_]IpAddress.Family{ .ip4, .ip6 }) |family| {
        var storage: [16]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&storage);
        name.lookup(io, &queue, .{ .port = port, .family = family }) catch continue;
        while (queue.getOneUncancelable(io)) |r| switch (r) {
            .address => |a| return a,
            .canonical_name => {},
        } else |_| {}
    }
    return null;
}
