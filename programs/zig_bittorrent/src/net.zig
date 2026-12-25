//! Torrents over TCP and uTP: one thread, one poll loop.

const std = @import("std");
const bt = @import("zig_bittorrent");
const os = @import("os.zig");
const channel = @import("channel.zig");
const Store = @import("store.zig").Store;
const Announce = @import("announce.zig").Announce;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Address = bt.address.Address;
const Swarm = bt.swarm.Swarm;
const Bits = std.DynamicBitSetUnmanaged;

/// Added to the name of a download until every piece of it is there.
pub const unfinished = ".zbt-part";

pub const Options = struct {
    listen: []const Address = &.{},
    /// Only the peers that were given, by address; nobody is told of or learned from others.
    closed: bool = false,
    /// With a key every connection is encrypted, and only to and from keys in `trust`.
    key: ?channel.KeyPair = null,
    trust: []const channel.Key = &.{},
    max_connections: u32 = 200,
    upload_slots: u32 = 8,
    /// Ask the trackers for peers. A closed session never does.
    trackers: bool = true,
    /// Also those on private addresses and on this machine.
    local_trackers: bool = false,
    /// uTP (BEP 29) as well as TCP. It gives way to other traffic.
    utp: bool = false,
    /// Look for peers with the DHT (BEP 5), beginning with these nodes. A closed session never does.
    dht: bool = false,
    dht_nodes: []const Address = &.{},
    /// Also nodes and peers on private addresses and on this machine.
    local_dht: bool = false,
    /// Go on serving after everything is there.
    stay: bool = false,
    /// Give up after so many milliseconds without a new byte.
    patience: ?u64 = null,
    /// Where to say what goes on.
    log: ?*Io.Writer = null,
};

const Target = struct {
    address: Address,
    /// Given by the user: never given up.
    fixed: bool,
    busy: bool = false,
    failures: u6 = 0,
    utp_next: bool = true,
    next_at: u64 = 0,
};

pub const Job = struct {
    swarm: Swarm,
    dir: Io.Dir,
    store: ?Store = null,
    /// The name while the download is not complete.
    temporary: []const u8 = "",
    targets: std.ArrayList(Target) = .empty,
    trackers: ?bt.tracker.Trackers = null,
    announce: ?*Announce = null,
    /// When to ask the DHT, and how long to wait after that while nobody is found.
    dht_at: u64 = 0,
    dht_wait: u64 = 10_000,
    done: bool = false,
    failure: ?anyerror = null,
    progress_at: u64 = 0,
    seen: u64 = 0,

    fn storage(j: *Job) bt.swarm.Storage {
        return .{ .ctx = j, .readFn = read, .writeFn = write };
    }
    fn read(ctx: *anyopaque, piece: u32, begin: u32, out: []u8) error{StorageFailed}!void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.store.?.read(piece, begin, out) catch |e| {
            j.failure = e;
            return error.StorageFailed;
        };
    }
    fn write(ctx: *anyopaque, piece: u32, data: []const u8) error{StorageFailed}!void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.store.?.write(piece, data) catch |e| {
            j.failure = e;
            return error.StorageFailed;
        };
    }

    fn name(j: *const Job) []const u8 {
        return if (j.swarm.m) |*m| m.name else "(waiting for metadata)";
    }
};

/// A UDP port with the uTP connections and the DHT node on it.
const Port = struct {
    fd: os.Fd,
    ip6: bool,
    mux: bt.utp.Mux,
    dht: ?bt.dht.Dht = null,
    /// The system takes no more for now.
    full: bool = false,

    fn sink(p: *Port) bt.utp.Sink {
        return .{ .ctx = p, .sendFn = send };
    }
    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const p: *Port = @ptrCast(@alignCast(ctx));
        return os.sendTo(p.fd, to, bytes);
    }
};

const Conn = struct {
    /// -1 with uTP, which `poll` passes over.
    fd: os.Fd,
    utp: ?struct { port: *Port, socket: *bt.utp.Socket } = null,
    phase: enum { connecting, securing, hello, open },
    outgoing: bool,
    address: Address,
    job: ?*Job = null,
    peer: bt.swarm.PeerId = undefined,
    since: u64,
    /// The beginning of what came in, until it says which torrent it is about.
    early: std.ArrayList(u8) = .empty,
    channel: ?channel.Channel = null,
    sealed_start: usize = 0,
    /// The system takes no more for now.
    full: bool = false,
    ending: ?bt.swarm.Reason = null,
    ending_at: u64 = 0,
    dead: bool = false,
    refused: bool = false,
};

const hello_timeout = 10_000;
const farewell_timeout = 5_000;
const ban_time = 10 * 60_000;
const max_undecided = 64;
const max_connecting = 16;
const max_targets = 500;
/// Between two announcements to the DHT, whose nodes forget after half an hour.
const dht_interval = 15 * 60_000;

pub const Session = struct {
    gpa: Allocator,
    /// For what stays until the end.
    arena: Allocator,
    io: Io,
    options: Options,
    peer_id: [20]u8,
    /// Seeded by the system once; asking it for every choice costs more than the choice.
    random: *std.Random.DefaultCsprng,
    listeners: std.ArrayList(os.Fd) = .empty,
    ports: std.ArrayList(*Port) = .empty,
    port: u16 = 0,
    jobs: std.ArrayList(*Job) = .empty,
    conns: std.ArrayList(*Conn) = .empty,
    banned: std.ArrayList(struct { host: Address, until: u64 }) = .empty,
    searches: std.ArrayList(struct { job: *Job, port: *Port, number: u32 }) = .empty,
    polls: std.ArrayList(os.Poll) = .empty,
    data: std.ArrayList(u8) = .empty,
    buffer: []u8,
    /// For trackers, to tell this run from others.
    key: u32,
    ticked_at: u64 = 0,
    told_at: u64 = 0,
    /// Connections wait, and the system has no descriptor for them.
    deaf_until: u64 = 0,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, options: Options) (Allocator.Error || os.Error)!Session {
        var secret: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        os.random.bytes(&secret);
        defer std.crypto.secureZero(u8, &secret);
        const random = try arena.create(std.Random.DefaultCsprng);
        random.* = .init(secret);
        var s: Session = .{ .key = random.random().int(u32), .random = random, .gpa = gpa, .arena = arena, .io = io, .options = options, .peer_id = "-zF0100-000000000000".*, .buffer = try gpa.alloc(u8, 256 << 10) };
        errdefer s.deinit();
        os.random.bytes(s.peer_id[8..]);
        for (options.listen) |a| {
            const fd = try os.listen(a);
            s.listeners.append(gpa, fd) catch |e| {
                os.close(fd);
                return e;
            };
            const own = os.localAddress(fd) orelse a;
            if (s.port == 0) s.port = bt.address.port(own);
            if (options.utp or s.wantsDht()) try s.openPort(own, options.utp);
        }
        // Without a listener too there has to be a port to send from.
        if (options.utp or s.wantsDht()) for ([_]Address{ .{ .ip4 = .{ .bytes = @splat(0), .port = 0 } }, .{ .ip6 = .{ .bytes = @splat(0), .port = 0 } } }) |any| {
            if (s.portFor(any) == null) s.openPort(any, false) catch |e| if (e == error.OutOfMemory) return e;
        };
        return s;
    }

    fn openPort(s: *Session, a: Address, listening: bool) (Allocator.Error || os.Error)!void {
        const fd = try os.datagrams(a);
        errdefer os.close(fd);
        try s.ports.ensureUnusedCapacity(s.gpa, 1);
        const p = try s.gpa.create(Port);
        p.* = .{ .fd = fd, .ip6 = a == .ip6, .mux = .{ .gpa = s.gpa, .random = s.random.random(), .max_sockets = s.options.max_connections, .listening = listening } };
        s.ports.appendBounded(p) catch return error.OutOfMemory;
        // One node for each kind of address is enough.
        for (s.ports.items) |x| if (x.dht != null and x.ip6 == p.ip6) return;
        if (!s.wantsDht()) return;
        p.dht = .init(s.gpa, null, .{ .ip6 = p.ip6, .local = s.options.local_dht }, s.random.random(), os.now());
        // The port is in the list, which frees it.
        for (s.options.dht_nodes) |x| p.dht.?.addStart(x) catch return;
    }

    fn wantsDht(s: *const Session) bool {
        return s.options.dht and !s.options.closed;
    }

    fn portFor(s: *const Session, a: Address) ?*Port {
        for (s.ports.items) |p| if (p.ip6 == (a == .ip6)) return p;
        return null;
    }

    fn drop(c: *const Conn) void {
        if (c.utp) |u| u.port.mux.release(u.socket, os.micros()) else os.close(c.fd);
    }

    pub fn deinit(s: *Session) void {
        for (s.conns.items) |c| {
            if (c.utp == null) os.close(c.fd);
            s.free(c);
        }
        for (s.ports.items) |p| {
            p.mux.deinit();
            if (p.dht) |*d| d.deinit();
            os.close(p.fd);
            s.gpa.destroy(p);
        }
        s.ports.deinit(s.gpa);
        for (s.listeners.items) |fd| os.close(fd);
        for (s.jobs.items) |j| {
            if (j.announce) |a| a.deinit();
            if (j.store) |*st| st.deinit();
            j.swarm.deinit();
            j.targets.deinit(s.gpa);
            s.gpa.destroy(j);
        }
        s.jobs.deinit(s.gpa);
        s.conns.deinit(s.gpa);
        s.listeners.deinit(s.gpa);
        s.banned.deinit(s.gpa);
        s.searches.deinit(s.gpa);
        s.polls.deinit(s.gpa);
        s.data.deinit(s.gpa);
        s.gpa.free(s.buffer);
        s.* = undefined;
    }

    fn free(s: *Session, c: *Conn) void {
        c.early.deinit(s.gpa);
        if (c.channel) |*ch| ch.deinit(s.gpa);
        s.gpa.destroy(c);
    }

    fn log(s: *Session, comptime fmt: []const u8, args: anytype) void {
        const w = s.options.log orelse return;
        w.print(fmt ++ "\n", args) catch {};
        w.flush() catch {};
    }

    /// `dir` is where its files are or go, and has to stay open.
    pub fn add(s: *Session, identity: Swarm.Identity, dir: Io.Dir, peers: []const Address, trackers: []const []const []const u8) Allocator.Error!*Job {
        const j = try s.gpa.create(Job);
        errdefer s.gpa.destroy(j);
        j.* = .{ .dir = dir, .swarm = try .init(s.gpa, identity, .{
            .peer_id = s.peer_id,
            .listen_port = s.port,
            .max_peers = s.options.max_connections,
            .upload_slots = s.options.upload_slots,
            .peer_exchange = !s.options.closed,
            .dht_port = if (s.wantsDht()) s.port else 0,
        }, s.random.random()) };
        errdefer j.swarm.deinit();
        errdefer j.targets.deinit(s.gpa);
        for (peers) |a| try j.targets.append(s.gpa, .{ .address = a, .fixed = true });
        if (s.options.trackers and !s.options.closed) j.trackers = try .init(s.arena, trackers, s.random.random());
        try s.jobs.append(s.gpa, j);
        return j;
    }

    /// Serve what is there already. All of it is read and checked first.
    pub fn seed(s: *Session, j: *Job) !void {
        const m = &j.swarm.m.?;
        if (!m.layersComplete()) return error.PieceHashesMissing;
        j.store = .init(s.io, j.dir, m, m.top(), false);
        var have: Bits = try .initEmpty(s.gpa, m.piece_count);
        defer have.deinit(s.gpa);
        try s.check(j, &have);
        if (have.count() != m.piece_count or !try j.store.?.lengthsRight()) return error.DataDamaged;
        try j.swarm.start(j.storage(), &have, os.now());
        j.done = true;
    }

    /// Fetch what is not there. A complete file or directory of the right name is only checked;
    /// one with other contents is left alone, and an error.
    pub fn fetch(s: *Session, j: *Job) !void {
        const m = &j.swarm.m.?;
        var have: Bits = try .initEmpty(s.gpa, m.piece_count);
        defer have.deinit(s.gpa);
        const top = m.top();
        if (j.dir.statFile(s.io, top, .{ .follow_symlinks = false })) |_| {
            if (!m.layersComplete()) return error.DestinationExists;
            j.store = .init(s.io, j.dir, m, top, false);
            try s.check(j, &have);
            if (have.count() != m.piece_count or !try j.store.?.lengthsRight()) return error.DestinationExists;
            j.done = true;
        } else |e| {
            if (e != error.FileNotFound) return e;
            j.temporary = try std.mem.concat(s.arena, u8, &.{ top, unfinished });
            j.store = .init(s.io, j.dir, m, j.temporary, true);
            if (try j.store.?.prepare() and m.layersComplete()) try s.check(j, &have);
        }
        try j.swarm.start(j.storage(), &have, os.now());
        j.progress_at = os.now();
    }

    fn check(s: *Session, j: *Job, have: *Bits) !void {
        const m = &j.swarm.m.?;
        const piece_buffer = try s.gpa.alloc(u8, m.piece_length);
        defer s.gpa.free(piece_buffer);
        for (0..m.piece_count) |i| {
            if (os.stopping()) return error.Stopped;
            if (try j.store.?.check(@intCast(i), piece_buffer) == .good) have.set(i);
        }
    }

    fn finish(s: *Session, j: *Job) !void {
        if (j.done) return;
        const st = &j.store.?;
        try st.sync();
        if (!try st.lengthsRight()) return error.DataDamaged;
        const top = j.swarm.m.?.top();
        try j.dir.renamePreserve(j.temporary, j.dir, top, s.io);
        st.top = top;
        j.done = true;
        s.log("{s}: complete", .{top});
        if (j.trackers) |*t| t.tell(.completed, os.now());
    }

    /// Until everything is there, or for ever with `stay`, or until a signal.
    pub fn run(s: *Session) !void {
        const begun = os.now();
        for (s.jobs.items) |j| j.progress_at = begun;
        defer s.farewell();
        while (!os.stopping()) {
            var busy = s.options.stay;
            for (s.jobs.items) |j| busy = busy or !j.done;
            if (!busy) return;
            try s.turn();
        }
        return error.Stopped;
    }

    fn turn(s: *Session) !void {
        const full = os.now() < s.deaf_until or s.conns.items.len >= s.options.max_connections or s.undecided() >= max_undecided;
        s.polls.clearRetainingCapacity();
        for (s.listeners.items) |fd| try s.polls.append(s.gpa, .{ .fd = fd, .events = if (full) 0 else os.readable, .revents = 0 });
        for (s.ports.items) |p| try s.polls.append(s.gpa, .{ .fd = p.fd, .events = if (p.full) os.readable | os.writable else os.readable, .revents = 0 });
        const others = s.polls.items.len;
        const count = s.conns.items.len;
        for (s.conns.items) |c| {
            var wanted: i16 = if (c.ending == null and c.phase != .connecting) os.readable else 0;
            if (c.phase == .connecting or c.full) wanted |= os.writable;
            try s.polls.append(s.gpa, .{ .fd = c.fd, .events = wanted, .revents = 0 });
        }
        const before = os.now();
        os.wait(s.polls.items, @intCast(@min(s.untilDue(), s.ticked_at + 1000 -| before)));
        const now = os.now();

        for (s.conns.items[0..count], s.polls.items[others..]) |c, p| {
            // Anything else than data: there is room, or sending will say what is wrong.
            if (p.revents & ~@as(i16, os.readable) != 0) c.full = false;
            if (p.revents == 0) continue;
            if (c.phase == .connecting) try s.connected(c, now) else try s.read(c, now);
        }
        for (s.ports.items, s.polls.items[s.listeners.items.len..others]) |p, x| if (x.revents != 0) try s.readPort(p, now);
        try s.serveUtp(now);
        if (!full) for (s.listeners.items, s.polls.items[0..s.listeners.items.len]) |fd, p| {
            if (p.revents == 0) continue;
            for (0..16) |k| {
                const got = os.accept(fd) orelse {
                    if (k == 0) s.deaf_until = now + 1000;
                    break;
                };
                try s.accepted(.{ .fd = got[0], .phase = .hello, .outgoing = false, .address = got[1], .since = now });
            }
        };
        if (now -| s.ticked_at >= 1000) try s.tick(now);
        try s.events(now);
        try s.dhtEvents();
        for (s.conns.items) |c| try s.flush(c, now);
        try s.sweep(now);
        try s.flushPorts();
    }

    // ---- uTP ----

    /// Milliseconds until a uTP connection wants something, one second at most.
    fn untilDue(s: *const Session) u64 {
        for (s.conns.items) |c| if (c.utp) |u| {
            if (c.full and u.socket.room() != 0 and !c.dead) return 0;
        };
        const now = os.micros();
        var least: u64 = 1000;
        for (s.ports.items) |p| if (p.mux.deadline()) |at| {
            least = @min(least, (at -| now + 999) / 1000);
        };
        return least;
    }

    fn readPort(s: *Session, p: *Port, now: u64) !void {
        // No more at a time, so that what came is answered.
        for (0..256) |_| {
            const bytes, const from = os.receiveFrom(p.fd, s.buffer[0..2048]) orelse break;
            if (!s.welcome(from)) continue;
            // No uTP packet begins with this, and every one of the DHT does.
            if (bytes.len != 0 and bytes[0] == 'd') {
                if (p.dht) |*d| try d.receive(from, bytes, p.sink(), now);
                continue;
            }
            _ = try p.mux.receive(from, bytes, os.micros());
        }
        while (p.mux.accepted()) |x| {
            try s.accepted(.{ .fd = -1, .utp = .{ .port = p, .socket = x }, .phase = .hello, .outgoing = false, .address = x.to, .since = now });
        }
    }

    /// What `poll` says of a TCP connection.
    fn serveUtp(s: *Session, now: u64) !void {
        for (s.conns.items) |c| {
            const x = (c.utp orelse continue).socket;
            if (c.dead) continue;
            if (x.room() != 0) c.full = false;
            if (c.phase == .connecting and x.state == .connected) try s.connected(c, now);
            if (x.in.items.len != 0 and c.phase != .connecting) {
                defer x.in.clearRetainingCapacity();
                try s.take(c, x.in.items, now);
            }
            if (x.ended or x.state == .closed) c.dead = true;
        }
    }

    // ---- the DHT ----

    fn askDht(s: *Session, j: *Job, now: u64) !void {
        if (now < j.dht_at or j.swarm.private or j.swarm.failed) return;
        // Not told before it is known that the torrent is not private.
        const port: ?u16 = if (s.port != 0 and j.swarm.m != null) s.port else null;
        var asked = false;
        for (s.ports.items) |p| {
            const d = &(p.dht orelse continue);
            if (d.nodeCount() == 0) continue;
            for ([2]?[20]u8{ j.swarm.v1, if (j.swarm.v2) |h| h[0..20].* else null }) |h| {
                try s.searches.ensureUnusedCapacity(s.gpa, 1);
                const number = d.findPeers(h orelse continue, port) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManySearches => return,
                };
                s.searches.appendBounded(.{ .job = j, .port = p, .number = number }) catch return error.OutOfMemory;
                asked = true;
            }
        }
        if (!asked) return;
        const alone = !j.done and j.swarm.peerCount() == 0;
        j.dht_at = now + if (alone) j.dht_wait else dht_interval;
        if (alone) j.dht_wait = @min(j.dht_wait * 2, dht_interval);
    }

    fn dhtEvents(s: *Session) !void {
        for (s.ports.items) |p| if (p.dht) |*d| while (d.nextEvent()) |e| {
            const number = switch (e) {
                inline else => |x| x.search,
            };
            const i = for (s.searches.items, 0..) |*x, i| {
                if (x.port == p and x.number == number) break i;
            } else continue;
            const j = s.searches.items[i].job;
            switch (e) {
                .peer => |x| if (!j.swarm.private) try s.found(j, x.address),
                .done => |x| {
                    s.log("{s}: DHT, {d} nodes answered", .{ j.name(), x.answered });
                    d.forget(number);
                    _ = s.searches.swapRemove(i);
                },
            }
        };
    }

    fn flushPorts(s: *Session) !void {
        for (s.ports.items) |p| {
            p.full = !try p.mux.flush(p.sink(), os.micros());
            p.mux.sweep();
        }
    }

    /// Let what is on its way arrive.
    fn drainUtp(s: *Session) void {
        for (s.conns.items) |c| if (c.utp != null and !c.dead) {
            c.dead = true;
            c.utp.?.port.mux.release(c.utp.?.socket, os.micros());
        };
        const end = os.now() + 1000;
        while (os.now() < end) {
            s.flushPorts() catch return;
            var left: usize = 0;
            for (s.ports.items) |p| for (p.mux.sockets.items) |x| {
                left += @intFromBool(x.released and x.state == .connected);
            };
            if (left == 0) return;
            os.wait(&.{}, 5);
            for (s.ports.items) |p| while (os.receiveFrom(p.fd, s.buffer[0..2048])) |got| {
                _ = p.mux.receive(got[1], got[0], os.micros()) catch return;
            };
        }
    }

    fn undecided(s: *const Session) usize {
        var n: usize = 0;
        for (s.conns.items) |c| n += @intFromBool(!c.outgoing and c.phase != .open);
        return n;
    }

    fn tick(s: *Session, now: u64) !void {
        s.ticked_at = now;
        for (s.ports.items) |p| if (p.dht) |*d| try d.tick(p.sink(), now);
        for (s.jobs.items) |j| {
            try j.swarm.tick(now);
            try s.askTrackers(j, now);
            try s.askDht(j, now);
            if (j.swarm.complete()) s.partFromSeeds(j);
            try s.dial(j, now);
            if (j.swarm.downloaded > j.seen or (j.done and s.options.stay)) {
                j.seen = j.swarm.downloaded;
                j.progress_at = now;
            } else if (s.options.patience) |p| if (!j.done and now -| j.progress_at > p) return error.NoProgress;
        }
        for (s.conns.items) |c| {
            const limit: u64 = if (c.ending != null) farewell_timeout else hello_timeout;
            if ((c.ending != null or c.phase != .open) and now -| (if (c.ending != null) c.ending_at else c.since) > limit) c.dead = true;
        }
        var i: usize = 0;
        while (i < s.banned.items.len) {
            if (now >= s.banned.items[i].until) _ = s.banned.swapRemove(i) else i += 1;
        }
        if (now -| s.told_at >= 5000) {
            s.told_at = now;
            for (s.jobs.items) |j| s.tell(j);
        }
    }

    fn tell(s: *Session, j: *Job) void {
        const w = &j.swarm;
        const m = &(w.m orelse return s.log("{s}  {d} peers", .{ j.name(), w.peerCount() }));
        var down: u64 = 0;
        var up: u64 = 0;
        for (s.conns.items) |c| if (c.job == j and c.phase == .open) if (w.info(c.peer)) |i| {
            down += i.rate;
            up += i.rate_up;
        };
        s.log("{s}  {d} of {d} pieces  {d} peers  in {d} kB/s  out {d} kB/s", .{ m.name, w.have_count, m.piece_count, w.peerCount(), down / 1000, up / 1000 });
    }

    // ---- trackers ----

    fn announce(s: *Session, j: *Job, url: []const u8, happened: []const bt.tracker.Event) !void {
        const t = &j.trackers.?;
        var hashes: [2][20]u8 = undefined;
        var n: usize = 0;
        if (j.swarm.v1) |h| {
            hashes[n] = h;
            n += 1;
        }
        // Peers of a hybrid may know either.
        if (j.swarm.v2) |h| {
            hashes[n] = h[0..20].*;
            n += 1;
        }
        j.announce = Announce.start(s.gpa, s.io, url, .{
            .hash = undefined,
            .event = undefined,
            .peer_id = s.peer_id,
            .port = s.port,
            .uploaded = j.swarm.uploaded,
            .downloaded = j.swarm.downloaded,
            .left = j.swarm.left(),
            .key = s.key,
            .tracker_id = t.idFor(url),
        }, hashes[0..n], happened, s.options.local_trackers) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            s.log("trackers: this system has no threads for them", .{});
            j.trackers = null;
            return;
        };
    }

    fn askTrackers(s: *Session, j: *Job, now: u64) !void {
        const t = &(j.trackers orelse return);
        if (j.announce) |a| {
            if (!a.done.load(.acquire)) return;
            defer {
                a.deinit();
                j.announce = null;
            }
            const url = t.tiers[t.tier][t.index];
            if (a.result) |*got| {
                s.log("{s}: {d} peers", .{ url, got.peers.len });
                // BEP 27: peers of a private torrent come from one tracker at a time.
                if (t.answered(got, a.event, now) and j.swarm.private) s.leave(j);
                for (got.peers) |p| try s.found(j, p);
            } else {
                s.log("{s}: {s}", .{ url, a.why });
                t.failed(now);
            }
            return;
        }
        if (!j.done and j.swarm.peerCount() == 0) t.lonely(now);
        if (t.due(now)) |url| try s.announce(j, url, &.{t.pending});
    }

    fn named(j: *const Job, a: Address) bool {
        for (j.targets.items) |x| {
            if (x.fixed and bt.address.eql(bt.address.withPort(x.address, 0), bt.address.withPort(a, 0))) return true;
        }
        return false;
    }

    /// Two that have everything are of no use to each other.
    fn partFromSeeds(s: *Session, j: *Job) void {
        for (s.conns.items) |c| {
            if (c.job != j or c.phase != .open or named(j, c.address)) continue;
            const i = j.swarm.info(c.peer) orelse continue;
            if (!i.seed) continue;
            c.dead = true;
            for (j.targets.items) |*x| if (c.outgoing and bt.address.eql(x.address, c.address)) {
                x.failures = std.math.maxInt(u6);
            };
        }
    }

    /// Part from everyone the user did not name.
    fn leave(s: *Session, j: *Job) void {
        for (s.conns.items) |c| if (c.job == j and !named(j, c.address)) {
            c.dead = true;
        };
        for (j.targets.items) |*x| if (!x.fixed) {
            x.failures = std.math.maxInt(u6);
        };
    }

    /// Tell the trackers that this peer is gone, if they answer quickly.
    fn farewell(s: *Session) void {
        s.drainUtp();
        for (s.jobs.items) |j| {
            if (j.announce) |a| {
                a.deinit();
                j.announce = null;
            }
            const t = &(j.trackers orelse continue);
            const url = t.current orelse continue;
            s.announce(j, url, if (t.pending == .completed) &.{ .completed, .stopped } else &.{.stopped}) catch return;
        }
        const end = os.now() + 3000;
        for (s.jobs.items) |j| {
            const a = j.announce orelse continue;
            while (!a.done.load(.acquire) and os.now() < end) os.wait(&.{}, 10);
        }
    }

    // ---- connections ----

    fn dial(s: *Session, j: *Job, now: u64) !void {
        if (j.swarm.failed) return;
        var connecting: usize = 0;
        for (s.conns.items) |c| connecting += @intFromBool(c.outgoing and c.phase != .open);
        var i: usize = 0;
        while (i < j.targets.items.len) {
            const t = &j.targets.items[i];
            if (!t.fixed and !t.busy and (t.failures > 3 or s.isBanned(t.address))) {
                _ = j.targets.swapRemove(i);
                continue;
            }
            i += 1;
            if (connecting >= max_connecting or s.conns.items.len >= s.options.max_connections) return;
            if (t.busy or now < t.next_at or s.isBanned(t.address)) continue;
            var c: Conn = .{ .fd = -1, .phase = .connecting, .outgoing = true, .address = t.address, .job = j, .since = now };
            // One after the other: it may speak only one of them, or a firewall pass only one.
            // A port that is only there for the DHT is not for this.
            t.utp_next = s.options.utp and !t.utp_next;
            if (if (s.options.utp and !t.utp_next) s.portFor(t.address) else null) |p| {
                const x = p.mux.connect(t.address, os.micros()) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    later(t, now);
                    continue;
                };
                c.utp = .{ .port = p, .socket = x };
            } else c.fd = os.connect(t.address) catch {
                later(t, now);
                continue;
            };
            try s.newConn(c);
            t.busy = true;
            connecting += 1;
        }
    }

    fn later(t: *Target, now: u64) void {
        t.next_at = now + @min(@as(u64, 1000) << @min(t.failures, 6), 60_000);
        t.failures +|= 1;
    }

    /// Closes the socket if there is no memory for it.
    fn newConn(s: *Session, c: Conn) Allocator.Error!void {
        errdefer drop(&c);
        const p = try s.gpa.create(Conn);
        errdefer s.gpa.destroy(p);
        p.* = c;
        try s.conns.append(s.gpa, p);
    }

    fn isBanned(s: *const Session, a: Address) bool {
        const host = bt.address.withPort(a, 0);
        for (s.banned.items) |b| if (bt.address.eql(b.host, host)) return true;
        return false;
    }

    fn welcome(s: *const Session, a: Address) bool {
        if (s.isBanned(a)) return false;
        if (!s.options.closed) return true;
        const host = bt.address.withPort(a, 0);
        for (s.jobs.items) |j| for (j.targets.items) |t| if (bt.address.eql(bt.address.withPort(t.address, 0), host)) return true;
        return false;
    }

    fn accepted(s: *Session, new: Conn) !void {
        const from = new.address;
        if (!s.welcome(from) or s.conns.items.len >= s.options.max_connections) return drop(&new);
        // One host cannot take all the places.
        const host = bt.address.withPort(from, 0);
        var silent: usize = 0;
        var all: usize = 0;
        for (s.conns.items) |c| if (!c.outgoing and bt.address.eql(bt.address.withPort(c.address, 0), host)) {
            all += 1;
            silent += @intFromBool(c.phase != .open);
        };
        if (silent >= max_undecided / 8 or all >= @max(s.options.max_connections / 4, 1)) return drop(&new);
        try s.newConn(new);
        if (s.options.key != null) try s.secure(s.conns.items[s.conns.items.len - 1], .responder);
    }

    fn secure(s: *Session, c: *Conn, role: @import("zig_noise").Role) !void {
        var ephemeral: channel.Key = undefined;
        os.random.bytes(&ephemeral);
        defer std.crypto.secureZero(u8, &ephemeral);
        c.phase = .securing;
        c.channel = channel.Channel.init(s.gpa, role, s.options.key.?, s.options.trust, ephemeral) catch |e| {
            if (e == error.OutOfMemory) return e;
            c.dead = true;
            return;
        };
    }

    fn connected(s: *Session, c: *Conn, now: u64) !void {
        if (c.utp == null and !os.connected(c.fd)) {
            c.dead = true;
            return;
        }
        c.since = now;
        if (s.options.key != null) return s.secure(c, .initiator);
        try s.join(c, now);
    }

    /// The connection is one of a torrent's peers from here on.
    fn join(s: *Session, c: *Conn, now: u64) !void {
        _ = s;
        c.peer = c.job.?.swarm.add(c.outgoing, c.address, now) catch |e| switch (e) {
            error.TooManyPeers => {
                c.dead = true;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        c.phase = .open;
    }

    fn read(s: *Session, c: *Conn, now: u64) !void {
        if (c.ending != null or c.dead) return;
        switch (os.receive(c.fd, s.buffer)) {
            .wait => {},
            .closed => c.dead = true,
            .done => |n| try s.take(c, s.buffer[0..n], now),
        }
    }

    fn take(s: *Session, c: *Conn, bytes: []const u8, now: u64) !void {
        if (c.ending != null) return;
        const ch = &(c.channel orelse return s.understand(c, bytes, now));
        s.data.clearRetainingCapacity();
        ch.receive(s.gpa, bytes, &s.data) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            c.refused = true;
            c.dead = true;
            if (e == error.UntrustedKey) s.log("{f}: its key is not trusted", .{c.address});
            return;
        };
        if (c.phase == .securing and ch.open()) {
            c.since = now;
            if (c.outgoing) try s.join(c, now) else c.phase = .hello;
        }
        if (s.data.items.len != 0 and !c.dead) try s.understand(c, s.data.items, now);
    }

    fn understand(s: *Session, c: *Conn, bytes: []const u8, now: u64) !void {
        if (c.phase == .open) return c.job.?.swarm.receive(c.peer, bytes, now);
        try c.early.appendSlice(s.gpa, bytes);
        const b = c.early.items;
        bt.wire.Handshake.checkStart(b) catch {
            c.dead = true;
            return;
        };
        if (b.len < 48) return;
        c.job = for (s.jobs.items) |j| {
            if (j.swarm.accepts(b[28..48]) and !j.swarm.failed) break j;
        } else {
            c.dead = true;
            return;
        };
        try s.join(c, now);
        if (c.dead) return;
        try c.job.?.swarm.receive(c.peer, b, now);
        c.early.clearAndFree(s.gpa);
    }

    fn flush(s: *Session, c: *Conn, now: u64) !void {
        if (c.dead or c.full or c.phase == .connecting) return;
        // No more than this for one while others wait.
        var budget: usize = 1 << 20;
        while (budget != 0) {
            const swarm = if (c.phase == .open) &c.job.?.swarm else null;
            if (c.channel) |*ch| {
                if (swarm) |w| while (ch.out.items.len - c.sealed_start < 256 << 10) {
                    const plain = w.output(c.peer);
                    if (plain.len == 0) break;
                    const n = @min(plain.len, channel.max_data);
                    ch.send(s.gpa, plain[0..n]) catch |e| {
                        if (e == error.OutOfMemory) return error.OutOfMemory;
                        c.dead = true;
                        return;
                    };
                    try w.sent(c.peer, n, now);
                };
            }
            const out = if (c.channel) |*ch| ch.out.items[c.sealed_start..] else if (swarm) |w| w.output(c.peer) else "";
            if (out.len == 0) {
                if (c.ending != null) c.dead = true;
                return;
            }
            const part = out[0..@min(out.len, budget)];
            const result: os.Result = if (c.utp) |u| switch (try u.socket.send(s.gpa, part)) {
                0 => .wait,
                else => |n| .{ .done = n },
            } else os.send(c.fd, part);
            switch (result) {
                .wait => {
                    c.full = true;
                    return;
                },
                .closed => {
                    c.dead = true;
                    return;
                },
                .done => |n| {
                    budget -= n;
                    if (c.channel) |*ch| {
                        c.sealed_start += n;
                        const rest = ch.out.items[c.sealed_start..];
                        if (c.sealed_start < 256 << 10 and rest.len != 0) continue;
                        std.mem.copyForwards(u8, ch.out.items, rest);
                        ch.out.shrinkRetainingCapacity(rest.len);
                        c.sealed_start = 0;
                    } else try swarm.?.sent(c.peer, n, now);
                },
            }
        }
        // There is more; poll says at once that there is room.
        c.full = true;
    }

    fn events(s: *Session, now: u64) !void {
        for (s.jobs.items) |j| while (j.swarm.nextEvent()) |e| switch (e) {
            .piece => {},
            .metadata => {
                s.log("{s}: metadata received", .{j.name()});
                // The DHT can be told of it now, if it is not private.
                j.dht_at = 0;
                try s.fetch(j);
            },
            .complete => try s.finish(j),
            .failed => |why| return j.failure orelse switch (why) {
                .storage => error.StorageFailed,
                .metadata => error.UnusableTorrent,
            },
            .found => |a| try s.found(j, a),
            .dht_node => |a| for (s.ports.items) |x| if (x.dht) |*d| try d.addStart(a),
            .close => |x| for (s.conns.items) |c| {
                if (c.job != j or c.phase != .open or c.peer != x.peer) continue;
                c.ending = x.reason;
                c.ending_at = now;
                if (x.reason == .bad_data) {
                    s.log("{f}: sent wrong data; not used for ten minutes", .{c.address});
                    try s.banned.append(s.gpa, .{ .host = bt.address.withPort(c.address, 0), .until = now + ban_time });
                }
            },
        };
    }

    /// A peer named another. A stranger's word is no reason to knock at this machine's own doors.
    fn found(s: *Session, j: *Job, a: Address) !void {
        if (s.options.closed or j.targets.items.len >= max_targets) return;
        const own = switch (a) {
            .ip4 => |x| x.bytes[0] == 127,
            .ip6 => |x| std.mem.allEqual(u8, x.bytes[0..15], 0),
        };
        if (own) return;
        for (j.targets.items) |t| if (bt.address.eql(t.address, a)) return;
        for (s.conns.items) |c| if (c.job == j and c.phase == .open) if (j.swarm.info(c.peer)) |i| {
            if (i.listening) |l| if (bt.address.eql(l, a)) return;
        };
        try j.targets.append(s.gpa, .{ .address = a, .fixed = false });
    }

    fn sweep(s: *Session, now: u64) !void {
        var i: usize = 0;
        while (i < s.conns.items.len) {
            const c = s.conns.items[i];
            if (!c.dead) {
                i += 1;
                continue;
            }
            _ = s.conns.swapRemove(i);
            defer s.free(c);
            drop(c);
            const j = c.job orelse continue;
            var worked = false;
            if (c.phase == .open) {
                if (j.swarm.info(c.peer)) |x| worked = x.shaken;
                try j.swarm.remove(c.peer, now);
            }
            if (!c.outgoing) continue;
            for (j.targets.items) |*t| if (t.busy and bt.address.eql(t.address, c.address)) {
                t.busy = false;
                if (worked and c.ending == null and t.failures != std.math.maxInt(u6)) t.failures = 0;
                later(t, now);
                if (c.ending) |why| switch (why) {
                    .upgrade => t.next_at = now,
                    // Connected already, the other way round.
                    .duplicate => t.next_at = now + 60_000,
                    else => {},
                };
                break;
            };
        }
    }
};
