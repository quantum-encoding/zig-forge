//! The daemon, on Linux: opens its sockets and /dev/kmsg, gives up root, then stores what
//! arrives. One thread, no libc, no allocation after start.
const std = @import("std");
const zlog = @import("zlog");
const sys = @import("linux.zig");
const std_storage = @import("std_storage.zig");
const linux = std.os.linux;
const Io = std.Io;
const ingest = zlog.ingest;

const usage =
    \\usage: zlogd --dir DIR [options]
    \\
    \\  --dir DIR             where the log is kept; created if missing
    \\  --user UID:GID        who to become after start; needed when started as root
    \\  --socket PATH         syslog datagram socket (default /dev/log); "none" for no socket
    \\  --output-socket PATH  stream socket on which init connects services' output
    \\  --service NAME=FD     an inherited descriptor carrying a service's output (repeatable)
    \\  --kmsg PATH           kernel messages (default /dev/kmsg); "none" to leave them out
    \\  --segment-size BYTES  size of one log file (default 16777216)
    \\  --total-size BYTES    size of all of them; the oldest are removed (default 268435456)
    \\  --user-size BYTES     the same for what ordinary users send, which is kept apart
    \\                        (default 67108864)
    \\  --user-daily BYTES    how much of that one user may fill in a day (default an eighth)
    \\  --rate N, --burst N   units a sender gets per second, and may use at once
    \\                        (default 500 and 10000; an entry costs 1 plus 1 per KiB)
    \\  --sync-ms N           longest time before an entry is synced to disk (default 1000)
    \\  --boot-id HEX         this boot's id, where /proc has none
    \\  --ready-fd FD         write a newline to FD once everything is open, and close it
    \\
;

const max_services = 64;
const max_clients = 64;
const max_datagram = 64 * 1024;

const Service = struct { unit: ingest.Unit, fd: sys.fd_t };

const Config = struct {
    dir: []const u8 = "",
    user: ?struct { uid: u32, gid: u32 } = null,
    socket: ?[]const u8 = "/dev/log",
    output_socket: ?[]const u8 = null,
    kmsg: ?[:0]const u8 = "/dev/kmsg",
    options: zlog.log.Options = .{},
    user_size: u64 = 64 * 1024 * 1024,
    user_daily: ?u64 = null,
    limits: zlog.ratelimit.Options = .{},
    sync_ns: u64 = std.time.ns_per_s,
    boot: ?[16]u8 = null,
    ready_fd: ?sys.fd_t = null,
    services: [max_services]Service = undefined,
    service_count: usize = 0,
};

fn complain(comptime fmt: []const u8, args: anytype) void {
    var b: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&b);
    w.print("zlogd: " ++ fmt ++ "\n", args) catch {};
    sys.writeAll(2, w.buffered());
}

fn number(comptime T: type, s: []const u8) error{Usage}!T {
    if (s.len == 0) return error.Usage;
    for (s) |c| if (c < '0' or c > '9') return error.Usage;
    return std.fmt.parseInt(T, s, 10) catch error.Usage;
}

fn orNone(s: [:0]const u8) ?[:0]const u8 {
    return if (std.mem.eql(u8, s, "none")) null else s;
}

fn parseArgs(c: *Config, it: *std.process.Args.Iterator) error{Usage}!void {
    _ = it.next();
    while (it.next()) |arg| {
        const Option = enum { @"--dir", @"--user", @"--socket", @"--output-socket", @"--service", @"--kmsg", @"--segment-size", @"--total-size", @"--user-size", @"--user-daily", @"--rate", @"--burst", @"--sync-ms", @"--boot-id", @"--ready-fd" };
        const opt = std.meta.stringToEnum(Option, arg) orelse return error.Usage;
        const v = it.next() orelse return error.Usage;
        switch (opt) {
            .@"--dir" => c.dir = v,
            .@"--user" => {
                const colon = std.mem.findScalar(u8, v, ':') orelse return error.Usage;
                c.user = .{ .uid = try number(u32, v[0..colon]), .gid = try number(u32, v[colon + 1 ..]) };
                // 0 is root and the largest value means "leave as it is" to setresuid.
                for ([_]u32{ c.user.?.uid, c.user.?.gid }) |id| if (id == 0 or id == std.math.maxInt(u32)) return error.Usage;
            },
            .@"--socket" => c.socket = orNone(v),
            .@"--output-socket" => c.output_socket = orNone(v),
            .@"--service" => {
                const eq = std.mem.findScalar(u8, v, '=') orelse return error.Usage;
                if (c.service_count == max_services) return error.Usage;
                c.services[c.service_count] = .{
                    .unit = ingest.Unit.init(v[0..eq]) orelse return error.Usage,
                    .fd = try number(u31, v[eq + 1 ..]),
                };
                c.service_count += 1;
            },
            .@"--kmsg" => c.kmsg = orNone(v),
            .@"--segment-size" => c.options.segment_max = try number(u64, v),
            .@"--total-size" => c.options.total_max = try number(u64, v),
            .@"--user-size" => c.user_size = try number(u64, v),
            .@"--user-daily" => c.user_daily = try number(u64, v),
            .@"--rate" => c.limits.per_second = try number(u32, v),
            .@"--burst" => c.limits.burst = try number(u32, v),
            .@"--sync-ms" => c.sync_ns = @as(u64, try number(u32, v)) * std.time.ns_per_ms,
            .@"--boot-id" => c.boot = sys.parseBootId(v) orelse return error.Usage,
            .@"--ready-fd" => c.ready_fd = try number(u31, v),
        }
    }
    if (c.dir.len == 0 or !c.options.valid() or !userOptions(c).valid()) return error.Usage;
    // Less than two blocks would not hold a single long entry.
    c.limits.per_day = c.user_daily orelse @max(c.user_size / 8, 2 * zlog.format.block_len);
    if (c.limits.per_day < 2 * zlog.format.block_len or c.limits.per_day > 1 << 50) return error.Usage;
}

fn userOptions(c: *const Config) zlog.log.Options {
    var o = c.options;
    o.total_max = c.user_size;
    // Files are removed whole, so there have to be several.
    o.segment_max = @max(2 * zlog.format.block_len, @min(o.segment_max, c.user_size / 8));
    return o;
}

/// One stream of a service's output.
const Client = struct {
    fd: sys.fd_t,
    /// Null until the registration line has arrived.
    unit: ?ingest.Unit,
    pid: u32,
    /// Readable once `pid` has ended; -1 when there is nothing to wait for.
    process: sys.fd_t,
    /// Datagrams from `pid` carry the unit because of this connection.
    named: bool,
    lines: ingest.LineSplitter,
    /// See `Ingest.output`.
    rest: ?zlog.entry.Severity,
    head_len: usize,
    head: [ingest.Registration.max_len]u8,

    fn start(c: *Client, fd: sys.fd_t, unit: ?ingest.Unit) void {
        c.fd = fd;
        c.unit = unit;
        c.pid = 0;
        c.process = -1;
        c.named = false;
        c.rest = null;
        c.lines.len = 0;
        c.head_len = 0;
    }
};

const Daemon = struct {
    config: Config,
    io: Io,
    log: zlog.Log,
    users: zlog.Log,
    in: zlog.Ingest,
    syslog_fd: sys.fd_t = -1,
    output_fd: sys.fd_t = -1,
    kmsg_fd: sys.fd_t = -1,
    /// Who may name units: the user that started the daemon.
    owner: u32,
    clients: [max_clients + max_services]Client,
    client_count: usize = 0,
    last_sync: u64 = 0,
    dirty_since: ?u64 = null,
    buf: [max_datagram]u8,

    /// Returns whether there may be more to read.
    fn readSyslog(d: *Daemon) bool {
        var r = sys.receive(d.syslog_fd, &d.buf) catch return false;
        defer if (r.process >= 0) sys.close(r.process);
        if (r.from) |*from| for (d.clients[0..d.client_count]) |*c| {
            if (c.named and c.pid == from.pid and c.process >= 0) {
                from.reused = r.hidden or (r.process >= 0 and !(sys.sameProcess(c.process, r.process) orelse true));
                break;
            }
        };
        d.in.datagram(sys.now(), r.from, d.buf[0..r.len], r.cut);
        return true;
    }

    fn readKernel(d: *Daemon) bool {
        const n = sys.read(d.kmsg_fd, &d.buf) catch |err| switch (err) {
            // Records were overwritten; the next read continues after them and `kernel` notices
            // the gap in the numbers.
            error.Overrun => return true,
            error.WouldBlock => return false,
            else => {
                d.in.note(sys.now(), .err, "reading kernel messages failed; no more will be recorded", .{});
                sys.close(d.kmsg_fd);
                d.kmsg_fd = -1;
                return false;
            },
        };
        if (n == 0) return false;
        d.in.kernel(sys.now(), d.buf[0..n]);
        return true;
    }

    const Emit = struct {
        d: *Daemon,
        c: *Client,
        fn line(e: Emit, text: []const u8, partial: bool) void {
            e.d.in.output(sys.now(), &e.c.unit.?, e.c.pid, text, partial, &e.c.rest);
        }
    };

    fn acceptClient(d: *Daemon) void {
        const a = sys.accept(d.output_fd) catch return;
        // A unit's name is only as good as whoever gives it.
        if (a.from.uid != d.owner and a.from.uid != 0) {
            d.in.note(sys.now(), .warning, "uid {d} (pid {d}) tried to register a service", .{ a.from.uid, a.from.pid });
            return sys.close(a.fd);
        }
        d.clients[d.client_count].start(a.fd, null);
        d.client_count += 1;
    }

    /// False when the client is finished.
    fn readClient(d: *Daemon, c: *Client) bool {
        const n = sys.read(c.fd, &d.buf) catch |err| return err == error.WouldBlock;
        var got: []const u8 = d.buf[0..n];
        if (c.unit == null) {
            if (n == 0) return false;
            const room = c.head[c.head_len..];
            const nl = std.mem.findScalar(u8, got, '\n');
            const part = got[0 .. nl orelse got.len];
            if (part.len > room.len) return d.refuse();
            @memcpy(room[0..part.len], part);
            c.head_len += part.len;
            if (nl == null) return true;
            const r = ingest.Registration.parse(c.head[0..c.head_len]) orelse return d.refuse();
            c.unit = r.unit;
            c.pid = r.pid;
            if (sys.openProcess(r.pid)) |fd| {
                c.process = fd;
                c.named = true;
            } else |err| switch (err) {
                error.Gone => {},
                // Before Linux 5.3 the name goes when the connection does.
                error.NotSupported => c.named = true,
            }
            if (c.named) d.in.addUnit(r.pid, r.unit);
            got = got[part.len + 1 ..];
        }
        const emit: Emit = .{ .d = d, .c = c };
        if (n == 0) {
            c.lines.finish(emit, Emit.line);
            return false;
        }
        c.lines.feed(got, emit, Emit.line);
        return true;
    }

    fn refuse(d: *Daemon) bool {
        d.in.note(sys.now(), .warning, "a connection on the output socket did not start with a valid registration", .{});
        return false;
    }

    fn dropClient(d: *Daemon, i: usize) void {
        const c = &d.clients[i];
        const shared = for (d.clients[0..d.client_count], 0..) |*other, j| {
            if (j != i and other.named and other.pid == c.pid) break true;
        } else false;
        if (c.named and !shared) d.in.removeUnit(c.pid);
        if (c.process >= 0) sys.close(c.process);
        sys.close(c.fd);
        d.client_count -= 1;
        if (i != d.client_count) c.* = d.clients[d.client_count];
    }

    /// The process of client `i` has ended. Its number may soon be another's, so datagrams from it
    /// no longer carry the unit, once those it sent itself have been read.
    fn processEnded(d: *Daemon, i: usize) void {
        const c = &d.clients[i];
        // More than net.unix.max_dgram_qlen lets wait on any usual system.
        if (d.syslog_fd >= 0) for (0..8192) |_| if (!d.readSyslog()) break;
        d.in.removeUnit(c.pid);
        sys.close(c.process);
        c.process = -1;
        c.named = false;
    }

    fn sync(d: *Daemon, now: u64) void {
        // A failure is counted by the log and reported by `tick`.
        d.log.sync() catch {};
        d.users.sync() catch {};
        d.in.urgent = false;
        d.last_sync = now;
        d.dirty_since = null;
    }

    /// Sync if it is time; returns how long until it will be.
    fn syncWhenDue(d: *Daemon) ?u64 {
        if (!d.log.dirty and !d.users.dirty) return null;
        const now = sys.now().monotonic;
        const since = d.dirty_since orelse now;
        d.dirty_since = since;
        // Serious messages are synced at once, but not more than ten times a second, or anyone
        // could keep the disk busy by calling every message critical.
        const due = if (d.in.urgent) @min(since +| d.config.sync_ns, d.last_sync +| 100 * std.time.ns_per_ms) else since +| d.config.sync_ns;
        if (now < due) return due - now;
        d.sync(now);
        return null;
    }

    fn run(d: *Daemon) void {
        var fds: [3 + 2 * (max_clients + max_services)]linux.pollfd = undefined;
        while (!sys.stopping()) {
            var timeout = d.syncWhenDue();
            if (d.in.needsTick()) timeout = @min(timeout orelse std.math.maxInt(u64), std.time.ns_per_s);
            // A negative descriptor is skipped by poll. At the limit new clients wait in the
            // listener's queue.
            fds[0].fd = d.syslog_fd;
            fds[1].fd = d.kmsg_fd;
            fds[2].fd = if (d.client_count < d.clients.len) d.output_fd else -1;
            const count = d.client_count;
            for (d.clients[0..count], fds[3..][0..count], fds[3 + count ..][0..count]) |*c, *p, *q| {
                p.fd = c.fd;
                q.fd = c.process;
            }
            const set = fds[0 .. 3 + 2 * count];
            for (set) |*p| {
                p.events = linux.POLL.IN;
                p.revents = 0;
            }
            sys.wait(set, timeout) catch continue;
            // Each source gets a bounded turn, so none can keep the others waiting.
            if (set[0].revents != 0) for (0..64) |_| if (!d.readSyslog()) break;
            if (set[1].revents != 0) for (0..64) |_| if (d.kmsg_fd < 0 or !d.readKernel()) break;
            for (0..count) |j| if (set[3 + count + j].revents != 0) d.processEnded(j);
            var i = count;
            while (i > 0) {
                i -= 1;
                if (set[3 + i].revents != 0 and !d.readClient(&d.clients[i])) d.dropClient(i);
            }
            if (set[2].revents != 0) d.acceptClient();
            if (d.in.needsTick()) d.in.tick(sys.now(), false);
        }
        // What had already arrived, within reason.
        if (d.syslog_fd >= 0) for (0..4096) |_| if (!d.readSyslog()) break;
        for (d.clients[0..d.client_count]) |*c| {
            // An inherited pipe may be blocking, so ask before each read.
            for (0..64) |_| {
                var ready = [1]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
                sys.wait(&ready, 0) catch break;
                if (ready[0].revents == 0 or !d.readClient(c)) break;
            }
            if (c.unit != null) c.lines.finish(Emit{ .d = d, .c = c }, Emit.line);
        }
        d.in.tick(sys.now(), true);
        d.in.note(sys.now(), .info, "stopped", .{});
        d.sync(sys.now().monotonic);
    }
};

/// Create or check the log directory. Only root may hand it to someone, and only a directory it
/// has just made: a wrong --dir must not change the owner of something else.
fn openDir(io: Io, c: *const Config, root: bool) !Io.Dir {
    const created = if (Io.Dir.cwd().createDir(io, c.dir, .fromMode(0o750))) true else |err| switch (err) {
        error.PathAlreadyExists => false,
        else => return err,
    };
    const dir = try Io.Dir.cwd().openDir(io, c.dir, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    if (root and created) {
        try dir.setOwner(io, c.user.?.uid, c.user.?.gid);
        // The umask may have taken the group's right to read.
        try dir.setPermissions(io, .fromMode(0o750));
    }
    var st: linux.Statx = undefined;
    if (sys.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS) return error.Unexpected;
    const owner = if (root) c.user.?.uid else linux.geteuid();
    if (st.uid != owner) {
        complain("{s} belongs to uid {d}, not to uid {d}", .{ c.dir, st.uid, owner });
        return error.WrongOwner;
    }
    if (st.mode & 0o022 != 0) {
        complain("{s} can be written by others (mode {o})", .{ c.dir, st.mode & 0o7777 });
        return error.WrongOwner;
    }
    return dir;
}

/// Inside a directory that only zlogd's user can write.
fn openUserDir(io: Io, dir: Io.Dir) !Io.Dir {
    dir.createDir(io, std_storage.user_dir, .fromMode(0o750)) catch |err| if (err != error.PathAlreadyExists) return err;
    const d = try dir.openDir(io, std_storage.user_dir, .{ .iterate = true, .follow_symlinks = false });
    errdefer d.close(io);
    // The name must be durable before what is stored under it is called so.
    try std_storage.syncDir(io, dir);
    return d;
}

/// Too large for a stack.
var daemon: Daemon = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    var c: Config = .{};
    var it = init.args.iterate();
    parseArgs(&c, &it) catch {
        sys.writeAll(2, usage);
        return 2;
    };
    start(&c) catch |err| {
        if (err != error.Reported) complain("{t}", .{err});
        return 1;
    };
    return 0;
}

fn start(c: *Config) !void {
    const root = linux.geteuid() == 0;
    if (root and c.user == null) {
        complain("refusing to run as root: say who to become with --user UID:GID", .{});
        return error.Reported;
    }
    _ = sys.umask(0o027);
    sys.catchSignals();
    const d = &daemon;
    d.config = c.*;
    d.owner = linux.geteuid();
    d.client_count = 0;
    d.last_sync = 0;
    d.dirty_since = null;
    d.syslog_fd = -1;
    d.output_fd = -1;
    d.kmsg_fd = -1;

    // Everything that needs root.
    var threaded: Io.Threaded = .init_single_threaded;
    d.io = threaded.io();
    const dir = openDir(d.io, c, root) catch |err| {
        if (err != error.WrongOwner) complain("{s}: {t}", .{ c.dir, err });
        return error.Reported;
    };
    var no_unix = false;
    for ([_]?[]const u8{ c.socket, c.output_socket }, [_]*sys.fd_t{ &d.syslog_fd, &d.output_fd }, 0..) |path, fd, i| {
        const p = path orelse continue;
        fd.* = sys.bind(p, if (i == 0) .datagram else .stream, if (i == 0) 0o666 else 0o600) catch |err| switch (err) {
            // A kernel without UNIX sockets can still log its own messages and its services.
            error.NotSupported => {
                no_unix = true;
                continue;
            },
            error.OtherDaemon => {
                complain("{s}: another daemon is listening there", .{p});
                return error.Reported;
            },
            else => {
                complain("{s}: {t}", .{ p, err });
                return error.Reported;
            },
        };
    }
    var kmsg_failed = false;
    if (c.kmsg) |p| {
        if (sys.openRead(p)) |fd| d.kmsg_fd = fd else |_| kmsg_failed = true;
    }
    for (c.services[0..c.service_count]) |s| {
        d.clients[d.client_count].start(s.fd, s.unit);
        d.client_count += 1;
    }
    if (d.syslog_fd < 0 and d.output_fd < 0 and d.kmsg_fd < 0 and d.client_count == 0) {
        complain("nothing to listen to", .{});
        return error.Reported;
    }
    if (root) try sys.dropRoot(c.user.?.uid, c.user.?.gid);
    sys.lockDown();

    // From here on nothing is done with any privilege.
    const lock = try dir.createFile(d.io, "lock", .{ .truncate = false, .permissions = .fromMode(0o600) });
    if (!try lock.tryLock(d.io, .exclusive)) {
        complain("{s} is in use by another zlogd", .{c.dir});
        return error.Reported;
    }
    const boot = c.boot orelse sys.bootId() orelse sys.randomId() orelse return error.NoBootId;
    var files: std_storage.DirStorage = .{ .io = d.io, .dir = dir, .writable = true };
    const storage = files.storage();
    d.log.open(storage, c.options, boot, sys.now().realtime) catch |err| {
        complain("opening the log in {s}: {t}", .{ c.dir, err });
        return error.Reported;
    };
    const user_dir = openUserDir(d.io, dir) catch |err| {
        complain("{s}/{s}: {t}", .{ c.dir, std_storage.user_dir, err });
        return error.Reported;
    };
    var user_files: std_storage.DirStorage = .{ .io = d.io, .dir = user_dir, .writable = true };
    d.users.open(user_files.storage(), userOptions(c), boot, sys.now().realtime) catch |err| {
        complain("opening the log in {s}/{s}: {t}", .{ c.dir, std_storage.user_dir, err });
        return error.Reported;
    };
    d.in = .init(&d.log, &d.users, boot, c.limits);
    if (d.kmsg_fd >= 0) {
        var ids: [zlog.log.segments_cap]u64 = undefined;
        d.in.kernel_seq = try ingest.lastKernelSeq(storage, try storage.list(&ids), boot, d.buf[0..zlog.format.block_len]);
    }
    d.in.note(sys.now(), .info, "started", .{});
    for ([_]zlog.log.Recovery{ d.log.recovery, d.users.recovery }, [_][]const u8{ "", " of users' messages" }) |r, whose| {
        if (r.cut > 0) d.in.note(sys.now(), .warning, "the last shutdown was not clean: {d} bytes of an unfinished write were removed{s}", .{ r.cut, whose });
        if (r.removed_empty) d.in.note(sys.now(), .warning, "the last shutdown was not clean: an unfinished new log file{s} was removed", .{whose});
        if (r.damaged) d.in.note(sys.now(), .err, "the previous log file{s} is damaged; it was left as it is and a new one was started", .{whose});
    }
    if (no_unix) d.in.note(sys.now(), .warning, "this kernel has no UNIX sockets: nothing sent with syslog(3) is recorded", .{});
    if (kmsg_failed) d.in.note(sys.now(), .warning, "{s} could not be opened: no kernel messages are recorded", .{c.kmsg.?});
    if (c.ready_fd) |fd| {
        sys.writeAll(fd, "\n");
        sys.close(fd);
    }
    d.run();
}
