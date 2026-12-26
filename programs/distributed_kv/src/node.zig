//! A node: sockets, the file and a clock around a `Replica`, in one thread.
//!
//! It calls each peer and sends its messages on that connection; what the peers send comes on theirs. A message
//! that can't be sent is dropped, since Raft does without. Clients call and are answered.

const std = @import("std");
const builtin = @import("builtin");
const raft = @import("raft.zig");
const wal = @import("wal.zig");
const kv = @import("kv.zig");
const wire = @import("wire.zig");
const disk = @import("disk.zig");
const secure = @import("secure.zig");
const replica = @import("replica.zig");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;
const c = std.c;
const log = std.log.scoped(.kv);

pub const Peer = struct { id: raft.NodeId, address: net.Address };

pub const Config = struct {
    id: raft.NodeId,
    listen: net.Address,
    /// The other nodes.
    peers: []const Peer,
    data_dir: [:0]const u8,
    /// Make a new, empty node; the directory may not have one yet.
    create: bool = false,
    /// Without keys only 127.0.0.0/8 is spoken to.
    peer_key: ?secure.Key = null,
    client_key: ?secure.Key = null,
    max_log_bytes: usize = 256 << 20,
    heartbeat_ms: u32 = 100,
    election_ms: u32 = 1000,
    /// Of all answers and messages that wait to be sent, and of requests that aren't whole yet.
    max_out: usize = 512 << 20,
    /// A peer that takes nothing of what is sent for so long is called again.
    stuck_ms: u32 = 3000,
    /// Who doesn't prove to know a key for so long is sent away.
    stranger_ms: u32 = 5000,
};

/// How many connections there may be, for each kind.
pub const Places = struct {
    clients: usize = 448,
    /// Who has not proved to know a key.
    strangers: usize = 64,

    const peers = 4 * raft.max_nodes;
    /// The log, the standard streams, and what the process has open besides.
    const others = 32;
    pub const files = 448 + 64 + peers + others;

    /// As the system allows. Taken by clients to the last, there would be no file left to speak to the other nodes.
    pub fn of(limit: u64) error{TooFewFiles}!Places {
        if (limit >= files) return .{};
        if (limit < peers + others + 32) return error.TooFewFiles;
        const free: usize = @intCast(limit - peers - others);
        return .{ .clients = free - free / 4, .strangers = free / 4 };
    }
    fn all(p: Places) usize {
        return p.clients + p.strangers + peers;
    }
};
/// Between two messages about the same trouble.
const tell_ms = 10_000;
const max_request = 8 + 64 + 2 * kv.max_key + kv.max_value;
/// A message has at most this, or one entry.
const append_bytes = 1 << 20;
const max_peer_message = append_bytes + max_request + 1024;
/// For one connection: a peer's messages beyond are dropped, a client isn't read from meanwhile.
const max_out_peer = 8 << 20;
const max_out_client = 1 << 20;
/// Requests of one client that may wait for their answers.
const max_open_requests = 64;
const read_size = 64 * 1024;

const State = enum { connecting, hello, ready, closed };

const Conn = struct {
    number: u64,
    fd: c.fd_t,
    state: State,
    /// Of a connection this node made: to whom.
    to: ?usize,
    role: secure.Role,
    /// Whose it is, as it says; believed from the first frame on.
    id: u64 = 0,
    proved: bool = false,
    since: u64,
    /// When something came last, and when the other side last took something or had nothing to take.
    heard: u64,
    moved: u64,
    /// Bytes that it took.
    taken: u64 = 0,
    written: u64 = 0,
    secret: secure.Secret,
    own_hello: [secure.hello_size]u8,
    channel: secure.Channel = undefined,
    in: std.ArrayListUnmanaged(u8) = .empty,
    out: std.ArrayListUnmanaged(u8) = .empty,
    sent: usize = 0,
    open_requests: u32 = 0,
    /// There are requests in `in` that had to wait for answers to others.
    held: bool = false,

    fn pending(x: *const Conn) usize {
        return x.out.items.len - x.sent;
    }
    fn memory(x: *const Conn) usize {
        return x.in.capacity + x.out.capacity;
    }
    fn wantsRead(x: *const Conn) bool {
        return x.state != .connecting and (x.role == .peer or (x.open_requests < max_open_requests and x.pending() < max_out_client));
    }
};

fn drop(list: *std.ArrayListUnmanaged(u8), n: usize) void {
    std.mem.copyForwards(u8, list.items, list.items[n..]);
    list.items.len -= n;
}

const Link = struct { peer: Peer, conn: ?u64 = null, try_at: u64 = 0, pause: u64 = 50 };
const Asked = struct { conn: u64, id: u64 };

pub const Node = struct {
    gpa: Allocator,
    config: Config,
    dir: disk.Dir,
    log: wal.Log,
    replica: replica.Replica,
    ids: []raft.NodeId,
    places: Places,
    listener: c.fd_t,
    /// Where it listens, with the port that the system chose if none was asked for.
    address: net.Address,
    links: []Link,
    conns: std.AutoArrayHashMapUnmanaged(u64, *Conn) = .empty,
    next_conn: u64 = 1,
    asked: std.AutoArrayHashMapUnmanaged(replica.Token, Asked) = .empty,
    next_token: replica.Token = 1,
    polls: std.ArrayListUnmanaged(c.pollfd) = .empty,
    scratch: std.Io.Writer.Allocating,
    stopping: std.atomic.Value(bool) = .init(false),
    was: raft.Role = .follower,
    now: u64 = 0,
    accept_after: u64 = 0,
    /// Memory of all connections, or less: small growth is counted at the end of a turn.
    queued: usize = 0,
    most_queued: usize = 0,
    tell_after: u64 = 0,
    /// Peers that called and have another list of nodes.
    refused_lists: u64 = 0,

    /// The node stays where it is made.
    pub fn create(gpa: Allocator, config: Config) !*Node {
        if (config.id == 0) return error.InvalidId;
        for (config.peers) |p| if (p.id == 0) return error.InvalidId;
        var local = config.listen.isLoopback();
        if (config.client_key == null and !local) return error.KeyNeeded;
        for (config.peers) |p| local = local and p.address.isLoopback();
        if (config.peer_key == null and !local) return error.KeyNeeded;
        if (config.peer_key != null and config.client_key != null and
            std.crypto.timing_safe.eql(secure.Key, config.peer_key.?, config.client_key.?)) return error.SameKey;

        const places: Places = try .of(net.fileLimit());
        const self = try gpa.create(Node);
        errdefer gpa.destroy(self);
        const ids = try gpa.alloc(raft.NodeId, config.peers.len + 1);
        errdefer gpa.free(ids);
        ids[0] = config.id;
        const links = try gpa.alloc(Link, config.peers.len);
        errdefer gpa.free(links);
        for (config.peers, links, ids[1..]) |p, *l, *id| {
            l.* = .{ .peer = p };
            id.* = p.id;
        }
        const listener, const address = try net.listen(config.listen);
        errdefer _ = c.close(listener);

        self.* = .{
            .gpa = gpa,
            .config = config,
            .dir = try .open(config.data_dir, config.create, config.id, ids, net.random(16)),
            .log = undefined,
            .replica = undefined,
            .ids = ids,
            .places = places,
            .listener = listener,
            .address = address,
            .links = links,
            .scratch = .init(gpa),
        };
        errdefer self.dir.close();
        var restored: raft.Raft.Restored = .{};
        self.log = try .open(gpa, self.dir.file(), config.id, ids, &restored);
        errdefer self.log.deinit();
        if (self.log.set_aside > 0) log.warn("the log ended in the middle of a write: {d} bytes were set aside", .{self.log.set_aside});
        errdefer {
            for (restored.log.items) |e| gpa.free(e.data);
            restored.log.deinit(gpa);
        }
        self.replica = try .init(gpa, .{
            .id = config.id,
            .nodes = ids,
            .heartbeat_ms = config.heartbeat_ms,
            .election_ms = config.election_ms,
            .max_append_bytes = append_bytes,
            .max_log_bytes = config.max_log_bytes,
            .seed = std.mem.readInt(u64, &net.random(8), .little),
        }, self.log.storage(), restored, net.monotonicMs());
        return self;
    }

    pub fn destroy(self: *Node) void {
        const gpa = self.gpa;
        for (self.conns.values()) |x| self.free(x);
        self.conns.deinit(gpa);
        self.asked.deinit(gpa);
        self.polls.deinit(gpa);
        self.scratch.deinit();
        self.replica.deinit();
        self.log.deinit();
        self.dir.close();
        _ = c.close(self.listener);
        gpa.free(self.links);
        gpa.free(self.ids);
        gpa.destroy(self);
    }

    /// From any thread, or a signal.
    pub fn stop(self: *Node) void {
        self.stopping.store(true, .release);
    }

    /// Until `stop`, or an error after which this node can't go on.
    pub fn run(self: *Node) !void {
        while (!self.stopping.load(.acquire)) try self.turn(10);
    }

    /// Waits for `wait_ms` at most, and does what there is.
    pub fn turn(self: *Node, wait_ms: i32) !void {
        const gpa = self.gpa;
        self.polls.clearRetainingCapacity();
        // While there is no room `poll` would return at once, for nothing.
        try self.polls.append(gpa, .{ .fd = self.listener, .events = if (self.now >= self.accept_after) c.POLL.IN else 0, .revents = 0 });
        var wait = if (self.replica.more) 0 else wait_ms;
        for (self.conns.values()) |x| {
            var events: i16 = 0;
            if (x.held and x.wantsRead()) wait = 0;
            if (x.wantsRead()) events |= c.POLL.IN;
            if (x.state == .connecting or x.pending() > 0) events |= c.POLL.OUT;
            try self.polls.append(gpa, .{ .fd = x.fd, .events = events, .revents = 0 });
        }
        const count = self.conns.count();
        _ = c.poll(self.polls.items.ptr, @intCast(self.polls.items.len), wait);

        const now = net.monotonicMs();
        self.now = now;
        self.replica.raft.now = @max(self.replica.raft.now, now);
        self.replica.raft.wall_ms = net.wallMs();
        for (self.conns.values()[0..count], self.polls.items[1..]) |x, p| {
            if (x.held and x.wantsRead()) try self.process(x);
            if (p.revents == 0 or x.state == .closed) continue;
            if (x.state == .connecting) {
                if (net.connected(x.fd)) self.greet(x) else x.state = .closed;
            } else if (p.revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) try self.receive(x);
        }
        // After what has come: a long sync may have kept this node from reading that others are there.
        try self.replica.raft.tick(now);
        if (self.polls.items[0].revents != 0) self.accept(now);
        self.call(now);

        try self.replica.flush(.{ .ctx = self, .send = send }, .{ .ctx = self, .reply = reply });
        const role = self.replica.raft.role;
        if (role != self.was and (role == .leader or self.was == .leader)) log.info("{t} in term {d}", .{ role, self.replica.raft.term });
        self.was = role;
        if (self.replica.unreadable > 0 and now >= self.tell_after) {
            self.tell_after = now + tell_ms;
            log.warn("the leader sends entries that this version can't read: they are not taken", .{});
        }
        if (self.replica.raft.lost_by) |id| {
            self.replica.raft.lost_by = null;
            log.warn("node {d} has less in its log than it confirmed; it is sent again", .{id});
        }

        self.queued = 0;
        for (self.conns.values()) |x| {
            self.transmit(x);
            if (!x.proved and now - x.since > self.config.stranger_ms) x.state = .closed;
            // After a break of the network TCP may wait for minutes before it tries again.
            if (x.to != null and now - x.moved > self.config.stuck_ms) x.state = .closed;
            self.queued += x.memory();
        }
        self.shed();
        var i = self.conns.count();
        while (i > 0) {
            i -= 1;
            const x = self.conns.values()[i];
            if (x.state != .closed) continue;
            self.conns.swapRemoveAt(i);
            if (x.to) |l| {
                self.links[l].conn = null;
                // One that is refused at once is not called more and more often.
                if (now - x.since > 5000) self.links[l].pause = 50;
            }
            self.free(x);
        }
    }

    // ---- connections ----

    fn free(self: *Node, x: *Conn) void {
        _ = c.close(x.fd);
        std.crypto.secureZero(u8, std.mem.asBytes(&x.channel));
        std.crypto.secureZero(u8, std.mem.asBytes(&x.secret));
        x.in.deinit(self.gpa);
        x.out.deinit(self.gpa);
        self.gpa.destroy(x);
    }

    fn add(self: *Node, fd: c.fd_t, to: ?usize, now: u64) !*Conn {
        const x = try self.gpa.create(Conn);
        errdefer self.gpa.destroy(x);
        const secret: secure.Secret = try .from(net.random(32));
        x.* = .{
            .number = self.next_conn,
            .fd = fd,
            .state = if (to != null) .connecting else .hello,
            .to = to,
            .role = .peer,
            .since = now,
            .heard = now,
            .moved = now,
            .secret = secret,
            .own_hello = (secure.Hello{ .role = .peer, .id = self.config.id, .public = secret.public }).bytes(),
        };
        try self.conns.put(self.gpa, x.number, x);
        self.next_conn += 1;
        return x;
    }

    fn accept(self: *Node, now: u64) void {
        for (0..32) |_| {
            const fd = (net.accept(self.listener) catch {
                self.accept_after = now + 100;
                return;
            }) orelse return;
            var strangers: usize = 0;
            var oldest: ?*Conn = null;
            for (self.conns.values()) |x| if (!x.proved and x.to == null and x.state != .closed) {
                strangers += 1;
                if (oldest == null or x.since < oldest.?.since) oldest = x;
            };
            // Who doesn't prove anything can't keep others out.
            if (strangers >= self.places.strangers) oldest.?.state = .closed;
            if (self.conns.count() >= self.places.all()) {
                _ = c.close(fd);
                continue;
            }
            _ = self.add(fd, null, now) catch {
                _ = c.close(fd);
            };
        }
    }

    fn call(self: *Node, now: u64) void {
        for (self.links, 0..) |*l, i| {
            if (l.conn != null or now < l.try_at) continue;
            l.try_at = now + l.pause;
            l.pause = @min(l.pause * 2, 1000);
            const fd = net.connect(l.peer.address) orelse continue;
            const x = self.add(fd, i, now) catch {
                _ = c.close(fd);
                continue;
            };
            l.conn = x.number;
        }
    }

    fn greet(self: *Node, x: *Conn) void {
        x.state = .hello;
        x.out.appendSlice(self.gpa, &x.own_hello) catch {
            x.state = .closed;
        };
    }

    fn receive(self: *Node, x: *Conn) !void {
        x.in.ensureUnusedCapacity(self.gpa, read_size) catch {
            x.state = .closed;
            return;
        };
        const n = net.read(x.fd, x.in.unusedCapacitySlice()) catch {
            x.state = .closed;
            return;
        } orelse return;
        x.in.items.len += n;
        x.heard = self.now;
        try self.process(x);
        if (x.role == .peer and x.proved and x.to == null and x.in.items.len > 0) self.replica.raft.receiving(x.id) catch |err| {
            if (err != error.OutOfMemory) return err;
        };
    }

    fn process(self: *Node, x: *Conn) !void {
        x.held = false;
        var used: usize = 0;
        while (x.state != .closed) {
            const rest = x.in.items[used..];
            if (x.state == .hello) {
                if (rest.len < secure.hello_size) break;
                self.meet(x, rest[0..secure.hello_size]) catch {
                    x.state = .closed;
                };
                used += secure.hello_size;
                continue;
            }
            // Whoever is called has nothing to say on this connection.
            if (x.to != null) {
                if (rest.len > 0) x.state = .closed;
                break;
            }
            if (!x.wantsRead()) {
                x.held = rest.len > 0;
                break;
            }
            const f = (x.channel.open(rest, if (x.role == .peer) max_peer_message else max_request) catch {
                x.state = .closed;
                break;
            }) orelse break;
            used += f.used;
            if (!x.proved and x.role == .peer) {
                // Two groups that share some nodes could each have a majority.
                if (f.message.len != 8 or std.mem.readInt(u64, f.message[0..8], .little) != wal.members(self.ids)) {
                    self.refused_lists += 1;
                    if (self.now >= self.tell_after) log.warn("node {d} has another list of nodes than this one, and is not spoken to", .{x.id});
                    self.tell_after = self.now + tell_ms;
                    x.state = .closed;
                    // With an empty log it is this one that is new, or both are: then neither may help to elect a
                    // leader, since each list could find a majority of its own.
                    if (self.replica.raft.lastIndex() == 0) return error.OtherList;
                    break;
                }
                self.prove(x);
                continue;
            }
            if (!x.proved) self.prove(x);
            try self.handle(x, f.message);
        }
        drop(&x.in, used);
        if (x.in.items.len == 0 and x.in.capacity > 4 * read_size) x.in.clearAndFree(self.gpa);
    }

    fn meet(self: *Node, x: *Conn, bytes: *const [secure.hello_size]u8) !void {
        const h = try secure.Hello.parse(bytes);
        if (x.to) |l| {
            if (h.role != .peer or h.id != self.links[l].peer.id) {
                if (self.now >= self.tell_after) log.warn("the node at the address of {d} says that it is {d}", .{ self.links[l].peer.id, h.id });
                self.tell_after = self.now + tell_ms;
                return error.OtherNode;
            }
            x.channel = try .init(self.config.peer_key orelse secure.no_key, x.secret, &x.own_hello, bytes, true);
            // That it knows the key would show only in an answer, and there is none; without it, it can't read either.
            x.proved = true;
            // Strangers learn nothing of the nodes: this is encrypted, and comes from whoever calls.
            try x.channel.seal(self.gpa, &x.out, &.{&std.mem.toBytes(std.mem.nativeToLittle(u64, wal.members(self.ids)))});
            self.replica.raft.reconnected(h.id);
        } else {
            x.role = h.role;
            x.id = h.id;
            if (h.role == .peer and std.mem.indexOfScalar(raft.NodeId, self.ids[1..], h.id) == null) return error.UnknownNode;
            const key = if (h.role == .peer) self.config.peer_key else self.config.client_key;
            x.channel = try .init(key orelse secure.no_key, x.secret, bytes, &x.own_hello, false);
            try x.out.appendSlice(self.gpa, &x.own_hello);
        }
        x.state = .ready;
    }

    fn prove(self: *Node, x: *Conn) void {
        x.proved = true;
        if (x.role == .client) return self.makeRoom(x);
        // A peer that calls again has lost the connection before.
        for (self.conns.values()) |other| {
            if (other != x and other.to == null and other.proved and other.role == .peer and other.id == x.id) other.state = .closed;
        }
    }

    /// A client too many: the one silent for longest goes, before others one that waits for nothing.
    fn makeRoom(self: *Node, new: *Conn) void {
        var clients: usize = 0;
        var idlest: ?*Conn = null;
        for (self.conns.values()) |x| {
            if (x.role != .client or !x.proved or x.state == .closed) continue;
            clients += 1;
            if (x == new) continue;
            const i = idlest orelse {
                idlest = x;
                continue;
            };
            const waits = x.open_requests > 0;
            const other_waits = i.open_requests > 0;
            if (if (waits == other_waits) x.heard < i.heard else other_waits) idlest = x;
        }
        if (clients > self.places.clients) idlest.?.state = .closed;
    }

    fn handle(self: *Node, x: *Conn, message: []const u8) !void {
        if (x.role == .peer) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const m = wire.decode(arena.allocator(), message) catch |err| {
                if (err == error.Invalid) x.state = .closed;
                return;
            };
            if (m.from != x.id) {
                x.state = .closed;
                return;
            }
            self.replica.step(m) catch |err| if (err != error.OutOfMemory) return err;
            return;
        }
        if (message.len < 8) {
            x.state = .closed;
            return;
        }
        const token = self.next_token;
        self.asked.put(self.gpa, token, .{ .conn = x.number, .id = std.mem.readInt(u64, message[0..8], .little) }) catch {
            x.state = .closed;
            return;
        };
        self.next_token += 1;
        x.open_requests += 1;
        try self.replica.request(token, message[8..], net.wallMs(), .{ .ctx = self, .reply = reply });
    }

    fn send(ctx: *anyopaque, m: raft.Message) void {
        const self: *Node = @ptrCast(@alignCast(ctx));
        const link = for (self.links) |*l| {
            if (l.peer.id == m.to) break l;
        } else return;
        const x = self.conns.get(link.conn orelse return) orelse return;
        if (x.state != .ready or x.pending() > max_out_peer) return;
        self.scratch.clearRetainingCapacity();
        wire.encode(m, &self.scratch.writer) catch return;
        x.channel.seal(self.gpa, &x.out, &.{self.scratch.written()}) catch return;
    }

    fn reply(ctx: *anyopaque, to: replica.Token, r: replica.Reply) void {
        const self: *Node = @ptrCast(@alignCast(ctx));
        const asked = (self.asked.fetchSwapRemove(to) orelse return).value;
        const x = self.conns.get(asked.conn) orelse return;
        if (x.state == .closed) return;
        x.open_requests -= 1;
        self.scratch.clearRetainingCapacity();
        var id: [8]u8 = undefined;
        std.mem.writeInt(u64, &id, asked.id, .little);
        wire.encodeReply(r, &self.scratch.writer) catch {
            x.state = .closed;
            return;
        };
        const before = x.out.capacity;
        x.channel.seal(self.gpa, &x.out, &.{ &id, self.scratch.written() }) catch {
            x.state = .closed;
        };
        self.queued += x.out.capacity - before;
        self.shed();
    }

    fn transmit(self: *Node, x: *Conn) void {
        if (x.state == .closed or x.state == .connecting) return;
        while (x.pending() > 0) {
            const n = net.write(x.fd, x.out.items[x.sent..]) catch {
                x.state = .closed;
                return;
            } orelse break;
            x.sent += n;
            x.written += n;
        }
        // What the system keeps for it has not arrived: a few bytes always fit there, whether anybody is left or not.
        const kept = if (x.to != null) net.unacknowledged(x.fd) else 0;
        const taken = x.written -| kept;
        if (taken > x.taken or (kept == 0 and x.pending() == 0)) x.moved = self.now;
        x.taken = @max(x.taken, taken);
        if (x.pending() == 0) {
            x.sent = 0;
            if (x.out.capacity > max_out_client) x.out.clearAndFree(self.gpa) else x.out.clearRetainingCapacity();
        } else if (x.sent > x.out.items.len / 2) {
            drop(&x.out, x.sent);
            x.sent = 0;
        }
    }

    /// Whoever takes most of the memory pays when there is too much of it in use.
    fn shed(self: *Node) void {
        self.most_queued = @max(self.most_queued, self.queued);
        while (self.queued > self.config.max_out) {
            var worst: ?*Conn = null;
            for (self.conns.values()) |x| {
                if (x.state != .closed and (worst == null or x.memory() > worst.?.memory())) worst = x;
            }
            const x = worst orelse break;
            x.state = .closed;
            self.queued -|= x.memory();
            // `in` may be being read, and goes with the connection.
            x.out.clearAndFree(self.gpa);
            x.sent = 0;
        }
    }
};
