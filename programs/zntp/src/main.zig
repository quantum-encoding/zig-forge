//! zntp: ask several time servers, set the clock at boot, keep it right afterwards.

const std = @import("std");
const zntp = @import("root.zig");
const os = @import("os.zig");
const time = zntp.time;
const config = zntp.config;
const keeper = zntp.keeper;
const Io = std.Io;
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
    // Never fall back to unauthenticated answers where authentication was asked for.
    for (cfg.list()) |s| if (s.nts) refuse("server {s}: NTS is not available in this build", .{s.host});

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

    var loop = Loop.init(cfg, init.io, ask, can_slew, start_ppb);
    std.process.exit(loop.run(what, limit));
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
};

const Loop = struct {
    client: zntp.Client,
    discipline: zntp.Discipline,
    peers: [zntp.client.max_sources]Peer = undefined,
    count: usize,
    io: Io,
    ask: ?os.Pipes,
    can_slew: bool,
    synchronized: bool = false,
    refusing: bool = false,
    applied_ppb: i64,
    saved_at: i64,

    fn init(cfg: config.Config, io: Io, ask: ?os.Pipes, can_slew: bool, start_ppb: i64) Loop {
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
            .io = io,
            .ask = ask,
            .can_slew = can_slew,
            .applied_ppb = 0,
            .saved_at = os.raw(),
        };
        l.client.frequency = @as(f64, @floatFromInt(start_ppb)) / 1e9;
        for (list, 0..) |s, i| {
            _ = l.client.add(zntp.client.never, false) catch refuse("too many servers", .{});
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
            const datagram = os.receive(f.fd, &buf) orelse {
                // The network says nobody is there; the request times out by itself.
                l.hangUp(i);
                continue;
            };
            const outcome = l.client.receive(i, datagram, arrived, false);
            if (l.client.sources[i].nonce == null) l.hangUp(i);
            switch (outcome) {
                .sample => l.correct(),
                .kiss_denied => say("{s} refuses to serve us; not asking again", .{l.peers[i].server.host}),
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
        l.client.sent(r.source, os.raw());
        if (!os.send(fd, &r.header)) l.hangUp(r.source);
        // Eight polls in vain: the name may have a new address.
        const s = &l.client.sources[r.source];
        if (s.reach == 0 and s.requests >= p.requests_at_lookup + 8) p.lookup_at = os.raw();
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
            const found = resolve(l.io, p.server);
            if (found) |a| if (l.taken(a, i)) {
                say("{s} is the same machine as another server; not used", .{p.server.host});
                p.lookup_at = os.raw() +| 3600 * time.ns_per_s;
                continue;
            };
            if (found == null) {
                p.lookup_at = os.raw() +| p.lookup_wait;
                p.lookup_wait = @min(p.lookup_wait * 2, 1024 * time.ns_per_s);
                continue;
            }
            p.lookup_at = zntp.client.never;
            p.lookup_wait = 5 * time.ns_per_s;
            if (p.address == null or !std.meta.eql(p.address, found)) {
                p.address = found;
                l.client.restart(i, os.raw());
            }
            p.requests_at_lookup = l.client.sources[i].requests;
        }
    }

    /// One machine under two names must not have two votes.
    fn taken(l: *const Loop, address: IpAddress, except: usize) bool {
        for (l.peers[0..l.count], 0..) |p, i| if (i != except and std.meta.eql(p.address, @as(?IpAddress, address))) return true;
        return false;
    }

    fn correct(l: *Loop) void {
        const now = os.raw();
        const wall_minus_raw = os.wall() -| os.raw();
        const e = l.client.correction(now, wall_minus_raw) orelse return;
        const offset = e.unix_minus_raw -| wall_minus_raw;
        const agree = @popCount(e.truechimers);
        if (l.ask == null) {
            if (l.synchronized) return;
            say("the clock is {s} by {d:.6} s, error at most {d:.6} s, {d} of {d} servers agree", .{
                if (offset < 0) "fast" else "slow", @abs(time.toSeconds(offset)), e.distance, agree, l.count,
            });
            l.synchronized = true;
            return;
        }
        const first = !l.synchronized;
        const action = l.discipline.act(offset, e);
        const status: keeper.Status = switch (action) {
            .none => .done,
            .step => l.request(.step, e.unix_minus_raw),
            .slew => l.request(.slew, offset),
            .refuse => .refused,
        };
        if (status != .done) {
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

        if (!e.rough and l.client.learnFrequency(e.survivors)) {
            if (l.can_slew) l.setFrequency();
            if (now - l.saved_at >= 3600 * time.ns_per_s) {
                l.saved_at = now;
                if (l.request(.save_drift, l.ppb()) != .done) say("cannot write the drift file", .{});
            }
        }
        l.client.setPoll(l.discipline.poll);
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

fn resolve(io: Io, server: config.Server) ?IpAddress {
    if (IpAddress.parse(server.host, server.port)) |a| return a else |_| {}
    const name = Io.net.HostName.init(server.host) catch return null;
    for ([_]IpAddress.Family{ .ip4, .ip6 }) |family| {
        var storage: [16]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&storage);
        name.lookup(io, &queue, .{ .port = server.port, .family = family }) catch continue;
        while (queue.getOneUncancelable(io)) |r| switch (r) {
            .address => |a| return a,
            .canonical_name => {},
        } else |_| {}
    }
    return null;
}
