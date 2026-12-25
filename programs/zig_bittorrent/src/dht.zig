//! A node of a distributed hash table: BEP 5, with identities bound to addresses (BEP 42),
//! read-only nodes (BEP 43) and stored items (BEP 44). One address family for each node; with IPv6
//! its contacts are those of BEP 32. No sockets and no clock. It knows nobody by itself: the caller
//! names the first nodes.

const std = @import("std");
const bencode = @import("bencode.zig");
const address = @import("address.zig");
const Address = address.Address;
const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha1 = std.crypto.hash.Sha1;

/// Milliseconds on a clock that nobody sets.
pub const Time = u64;
pub const Id = [20]u8;
pub const Sink = @import("utp.zig").Sink;

/// Nodes in a bucket, in an answer, and that something is stored on.
pub const k = 8;
/// Questions of one search at a time.
const parallel = 4;
const max_packet = 1400;
const max_queries = 256;
const max_searches = 32;
const max_candidates = 64;
const max_starts = 32;
const max_events = 1000;
const max_token = 64;
pub const max_value = 1000;
pub const max_salt = 64;

const minute = 60_000;
const query_timeout = 3_000;
const good_for = 15 * minute;
const token_time = 5 * minute;
const peer_time = 30 * minute;
const item_time = 120 * minute;
const start_again = 15_000;
/// How long an address that has answered counts as one that asks for itself.
const proof_time = 10 * minute;
const max_proofs = 512;
/// Questions kept until the one who asks has answered.
const max_held = 64;
const max_held_each = 4;
/// Longer answers than questions for one address in a second. What it answered once does not prove
/// that every question with its address is its own.
const each_rate = 4 << 10;
/// Questions of a read-only node, which nobody asks back, are as long as the answers they want.
const padded = 1300;

pub const Node = struct { id: Id, address: Address };

fn closer(target: *const Id, a: *const Id, b: *const Id) bool {
    for (target, a, b) |t, x, y| {
        if (x != y) return x ^ t < y ^ t;
    }
    return false;
}

fn commonBits(a: *const Id, b: *const Id) usize {
    for (a, b, 0..) |x, y, i| if (x != y) return i * 8 + @clz(x ^ y);
    return 160;
}

fn sameHost(a: Address, b: Address) bool {
    return address.eql(address.withPort(a, 0), address.withPort(b, 0));
}

// ---- BEP 42 ----

/// Addresses that are not unique in the world, which identities are not bound to.
pub fn isLocal(a: Address) bool {
    return switch (a) {
        .ip4 => |x| switch (x.bytes[0]) {
            10, 127 => true,
            169 => x.bytes[1] == 254,
            172 => x.bytes[1] & 0xf0 == 16,
            192 => x.bytes[1] == 168,
            else => false,
        },
        .ip6 => |x| x.bytes[0] & 0xfe == 0xfc or (x.bytes[0] == 0xfe and x.bytes[1] & 0xc0 == 0x80) or
            (std.mem.allEqual(u8, x.bytes[0..15], 0) and x.bytes[15] == 1),
    };
}

fn isLoopback(a: Address) bool {
    return switch (a) {
        .ip4 => |x| x.bytes[0] == 127,
        .ip6 => |x| std.mem.allEqual(u8, x.bytes[0..15], 0) and x.bytes[15] == 1,
    };
}

fn prefix(a: Address, r: u8) [3]u8 {
    var b: [8]u8 = undefined;
    const n: usize = switch (a) {
        .ip4 => |x| n: {
            for (b[0..4], x.bytes, [4]u8{ 0x03, 0x0f, 0x3f, 0xff }) |*out, in, mask| out.* = in & mask;
            break :n 4;
        },
        .ip6 => |x| n: {
            for (&b, x.bytes[0..8], [8]u8{ 0x01, 0x03, 0x07, 0x0f, 0x1f, 0x3f, 0x7f, 0xff }) |*out, in, mask| out.* = in & mask;
            break :n 8;
        },
    };
    b[0] |= (r & 7) << 5;
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc, std.hash.crc.@"CRC-32/ISCSI".hash(b[0..n]), .big);
    return crc[0..3].*;
}

/// An identity for a node that others see at `a`.
pub fn idFor(a: Address, random: std.Random) Id {
    var id: Id = undefined;
    random.bytes(&id);
    const p = prefix(a, id[19]);
    id[0] = p[0];
    id[1] = p[1];
    id[2] = (p[2] & 0xf8) | (id[2] & 7);
    return id;
}

pub fn idFits(id: *const Id, a: Address) bool {
    if (isLocal(a)) return true;
    const p = prefix(a, id[19]);
    return id[0] == p[0] and id[1] == p[1] and (id[2] ^ p[2]) & 0xf8 == 0;
}

// ---- BEP 44 ----

pub const Signed = struct {
    key: [32]u8,
    seq: i64,
    signature: [64]u8,
};

/// What is signed: the salt, the number and the value, each with its key.
fn signedBytes(buffer: *[max_value + max_salt + 64]u8, salt: []const u8, seq: i64, value: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    // Sizes are checked by every caller.
    if (salt.len != 0) w.print("4:salt{d}:{s}", .{ salt.len, salt }) catch return "";
    w.print("3:seqi{d}e1:v{s}", .{ seq, value }) catch return "";
    return w.buffered();
}

/// `value` is bencoded.
pub fn sign(keys: Ed25519.KeyPair, salt: []const u8, seq: i64, value: []const u8) error{ TooLong, SigningFailed }!Signed {
    if (salt.len > max_salt or value.len > max_value) return error.TooLong;
    var buffer: [max_value + max_salt + 64]u8 = undefined;
    const s = keys.sign(signedBytes(&buffer, salt, seq, value), null) catch return error.SigningFailed;
    return .{ .key = keys.public_key.toBytes(), .seq = seq, .signature = s.toBytes() };
}

pub fn verify(s: *const Signed, salt: []const u8, value: []const u8) bool {
    if (salt.len > max_salt or value.len > max_value or s.seq < 0) return false;
    var buffer: [max_value + max_salt + 64]u8 = undefined;
    const key = Ed25519.PublicKey.fromBytes(s.key) catch return false;
    Ed25519.Signature.fromBytes(s.signature).verify(signedBytes(&buffer, salt, s.seq, value), key) catch return false;
    return true;
}

/// Where a signed item is.
pub fn targetOf(key: *const [32]u8, salt: []const u8) Id {
    var h: Sha1 = .init(.{});
    h.update(key);
    h.update(salt);
    return h.finalResult();
}

/// Where a plain item is.
pub fn targetOfValue(value: []const u8) Id {
    var id: Id = undefined;
    Sha1.hash(value, &id, .{});
    return id;
}

/// `value` is bencoded; both slices are the caller's.
pub const Item = struct {
    value: []const u8,
    salt: []const u8 = "",
    signed: ?Signed = null,

    pub fn target(i: *const Item) Id {
        return if (i.signed) |*s| targetOf(&s.key, i.salt) else targetOfValue(i.value);
    }
};

// ---- the node ----

pub const Options = struct {
    ip6: bool = false,
    /// Ask, but do not answer (BEP 43).
    read_only: bool = false,
    /// Do without nodes whose identity does not fit their address (BEP 42).
    enforce: bool = true,
    /// Nodes and peers may have addresses of this machine and its network.
    local: bool = false,
    max_torrents: usize = 1000,
    max_peers: usize = 200,
    max_items: usize = 500,
    /// Bytes of answers in a second. Senders' addresses may be lies, and answers longer than questions.
    answer_rate: usize = 64 << 10,
};

pub const Event = union(enum) {
    /// Someone has the torrent.
    peer: struct { search: u32, address: Address },
    /// The search is over. `stored`: how many were asked to keep what was to be stored.
    done: struct { search: u32, answered: usize, stored: usize },
};

const Contact = struct {
    node: Node,
    heard_at: Time,
    fails: u8 = 0,

    fn good(c: *const Contact, now: Time) bool {
        return c.fails == 0 and now -| c.heard_at < good_for;
    }
};

const Bucket = struct {
    list: [k]Contact = undefined,
    len: u8 = 0,
    changed_at: Time = 0,

    fn items(b: *Bucket) []Contact {
        return b.list[0..b.len];
    }
};

const Method = enum { ping, find_node, get_peers, announce_peer, get, put };

const Query = struct {
    tid: [4]u8,
    to: Address,
    /// Who should answer, if that is known.
    id: ?Id,
    method: Method,
    search: ?u32,
    at: Time,
};

const Candidate = struct {
    node: Node,
    state: enum { new, asked, answered, failed } = .new,
    token: [max_token]u8 = undefined,
    token_len: u8 = 0,
};

const Search = struct {
    number: u32,
    method: Method,
    target: Id,
    /// Nearest first.
    list: std.ArrayList(Candidate) = .empty,
    open: usize = 0,
    /// Say afterwards that this port has the torrent.
    port: ?u16 = null,
    /// To be stored afterwards.
    put: bool = false,
    salt: []u8 = &.{},
    /// The best that was found, or what is to be stored.
    value: []u8 = &.{},
    signed: ?Signed = null,

    fn deinit(s: *Search, gpa: Allocator) void {
        s.list.deinit(gpa);
        gpa.free(s.salt);
        gpa.free(s.value);
        s.* = undefined;
    }
};

const Proof = struct { address: Address, at: Time, sent: usize = 0, sent_at: Time };

const Held = struct { from: Address, at: Time, bytes: []u8 };

const Stored = struct {
    value: []u8,
    signed: ?Signed,
    owner: Address,
    at: Time,
};

const Swarm = struct {
    peers: std.ArrayList(struct { address: Address, at: Time }) = .empty,
    owner: Address,
};

pub const Dht = struct {
    gpa: Allocator,
    random: std.Random,
    options: Options,
    id: Id,
    buckets: [160]Bucket = @splat(.{}),
    queries: std.ArrayList(Query) = .empty,
    searches: std.ArrayList(Search) = .empty,
    next_search: u32 = 1,
    starts: std.ArrayList(Address) = .empty,
    started_at: ?Time = null,
    start_wait: Time = start_again,
    /// When to look for this node's neighbours again, and how long to wait after that.
    neighbours_at: Time = 0,
    neighbours_wait: Time = 10_000,
    torrents: std.AutoHashMapUnmanaged(Id, Swarm) = .empty,
    items: std.AutoHashMapUnmanaged(Id, Stored) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// The newest and the one before.
    secrets: [2][32]u8,
    secret_at: Time,
    budget: usize,
    budget_at: Time,
    swept_at: Time,
    /// What others say this node's address is.
    votes: [16]?struct { voter: Address, says: Address } = @splat(null),
    vote_count: usize = 0,
    /// The addresses that answered, the oldest replaced first.
    proofs: std.ArrayList(Proof) = .empty,
    next_proof: usize = 0,
    held: std.ArrayList(Held) = .empty,
    /// When any node answered last.
    heard_at: Time = 0,
    scratch: std.heap.ArenaAllocator,

    /// `own` is this node's address, if it is known. `random` has to be one that nobody can predict.
    pub fn init(gpa: Allocator, own: ?Address, options: Options, random: std.Random, now: Time) Dht {
        var d: Dht = .{
            .gpa = gpa,
            .random = random,
            .options = options,
            .id = undefined,
            .secrets = undefined,
            .secret_at = now,
            .budget = options.answer_rate,
            .budget_at = now,
            .swept_at = now,
            .scratch = .init(gpa),
        };
        if (own) |a| d.id = idFor(a, random) else random.bytes(&d.id);
        for (&d.secrets) |*s| random.bytes(s);
        return d;
    }

    pub fn deinit(d: *Dht) void {
        d.queries.deinit(d.gpa);
        for (d.searches.items) |*s| s.deinit(d.gpa);
        d.searches.deinit(d.gpa);
        d.starts.deinit(d.gpa);
        d.proofs.deinit(d.gpa);
        for (d.held.items) |x| d.gpa.free(x.bytes);
        d.held.deinit(d.gpa);
        var t = d.torrents.valueIterator();
        while (t.next()) |x| x.peers.deinit(d.gpa);
        d.torrents.deinit(d.gpa);
        var i = d.items.valueIterator();
        while (i.next()) |x| d.gpa.free(x.value);
        d.items.deinit(d.gpa);
        d.events.deinit(d.gpa);
        d.scratch.deinit();
        d.* = undefined;
    }

    /// A node to begin with, or one that a peer runs.
    pub fn addStart(d: *Dht, a: Address) Allocator.Error!void {
        if (!d.usable(a)) return;
        for (d.starts.items) |x| if (address.eql(x, a)) return;
        // The first ones are those that the user named.
        if (d.starts.items.len >= max_starts) _ = d.starts.orderedRemove(max_starts / 2);
        try d.starts.append(d.gpa, a);
        if (d.nodeCount() < k) d.started_at = null;
    }

    pub fn nodeCount(d: *const Dht) usize {
        var n: usize = 0;
        for (&d.buckets) |*b| n += b.len;
        return n;
    }

    pub fn nextEvent(d: *Dht) ?Event {
        return if (d.events.items.len == 0) null else d.events.orderedRemove(0);
    }

    fn usable(d: *const Dht, a: Address) bool {
        return address.plausible(a) and (a == .ip6) == d.options.ip6 and (d.options.local or address.isPublic(a));
    }

    // ---- searches ----

    pub const SearchError = Allocator.Error || error{TooManySearches};

    /// Look for peers of a torrent, and with `port` tell the nearest nodes of this one.
    pub fn findPeers(d: *Dht, hash: Id, port: ?u16) SearchError!u32 {
        const s = try d.begin(.get_peers, hash);
        s.port = port;
        return s.number;
    }

    /// Look for an item. `found` has it when the search is over.
    pub fn getItem(d: *Dht, target: Id, salt: []const u8) SearchError!u32 {
        const own = try d.gpa.dupe(u8, salt);
        errdefer d.gpa.free(own);
        const s = try d.begin(.get, target);
        s.salt = own;
        return s.number;
    }

    /// Store an item with the nearest nodes. A signed one that is known there with a higher number
    /// stays; they say so in their answers, and `found` shows it.
    pub fn putItem(d: *Dht, item: *const Item) (SearchError || error{InvalidItem})!u32 {
        if (item.value.len > max_value or item.salt.len > max_salt) return error.InvalidItem;
        if (item.signed) |*x| if (!verify(x, item.salt, item.value)) return error.InvalidItem;
        const value = try d.gpa.dupe(u8, item.value);
        errdefer d.gpa.free(value);
        const salt = try d.gpa.dupe(u8, item.salt);
        errdefer d.gpa.free(salt);
        const s = try d.begin(.get, item.target());
        s.put = true;
        s.value = value;
        s.salt = salt;
        s.signed = item.signed;
        return s.number;
    }

    /// The item of a search that is over, until the next call of `forget`.
    pub fn found(d: *Dht, number: u32) ?Item {
        const s = d.search(number) orelse return null;
        if (s.value.len == 0) return null;
        return .{ .value = s.value, .salt = s.salt, .signed = s.signed };
    }

    /// The caller has seen the end of the search.
    pub fn forget(d: *Dht, number: u32) void {
        for (d.searches.items, 0..) |*s, i| if (s.number == number) {
            s.deinit(d.gpa);
            _ = d.searches.swapRemove(i);
            return;
        };
    }

    fn search(d: *Dht, number: u32) ?*Search {
        for (d.searches.items) |*s| if (s.number == number) return s;
        return null;
    }

    fn begin(d: *Dht, method: Method, target: Id) SearchError!*Search {
        if (d.searches.items.len >= max_searches) return error.TooManySearches;
        var s: Search = .{ .number = d.next_search, .method = method, .target = target };
        errdefer s.list.deinit(d.gpa);
        var near: [k * 2]Node = undefined;
        for (d.nearest(&target, &near)) |n| try d.consider(&s, n);
        try d.searches.append(d.gpa, s);
        d.next_search +%= 1;
        return &d.searches.items[d.searches.items.len - 1];
    }

    /// Keep a node in mind for a search, if it is near enough.
    fn consider(d: *Dht, s: *Search, n: Node) Allocator.Error!void {
        if (!d.usable(n.address) or std.mem.eql(u8, &n.id, &d.id)) return;
        if (d.options.enforce and !idFits(&n.id, n.address)) return;
        var at = s.list.items.len;
        for (s.list.items, 0..) |*c, i| {
            // One voice for each identity, and for each host in the world.
            if (std.mem.eql(u8, &c.node.id, &n.id) or address.eql(c.node.address, n.address)) return;
            if (!isLocal(n.address) and sameHost(c.node.address, n.address)) return;
            if (at == s.list.items.len and closer(&s.target, &n.id, &c.node.id)) at = i;
        }
        if (s.list.items.len >= max_candidates) {
            if (at == s.list.items.len) return;
            const last = s.list.items[s.list.items.len - 1];
            if (last.state == .asked) s.open -= 1;
            s.list.items.len -= 1;
        }
        try s.list.insert(d.gpa, at, .{ .node = n });
    }

    /// Ask the next ones, or end the search.
    fn advance(d: *Dht, s: *Search, sink: Sink, now: Time) Allocator.Error!void {
        var counted: usize = 0;
        for (s.list.items) |*c| {
            if (counted == k) break;
            switch (c.state) {
                .failed => continue,
                .new => {
                    if (s.open >= parallel) return;
                    if (!try d.ask(s.method, c.node.address, c.node.id, s, sink, now)) return;
                    c.state = .asked;
                    s.open += 1;
                },
                else => {},
            }
            counted += 1;
        }
        // Some of the nearest have not answered yet.
        counted = 0;
        for (s.list.items) |*c| {
            if (counted == k) break;
            if (c.state == .asked) return;
            counted += @intFromBool(c.state == .answered);
        }
        if (!d.waitsForStart(s)) try d.finish(s, sink, now);
    }

    fn finish(d: *Dht, s: *Search, sink: Sink, now: Time) Allocator.Error!void {
        var heard: usize = 0;
        var stored: usize = 0;
        for (s.list.items) |*c| {
            if (c.state != .answered) continue;
            heard += 1;
            if (heard > k) continue;
            if (c.token_len == 0) continue;
            const how: Method = if (s.port != null) .announce_peer else if (s.put) .put else continue;
            var buffer: [max_packet]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buffer);
            const q = d.newQuery(how, c.node.address, c.node.id, null, now) orelse break;
            d.writeStore(&w, &q, s, c.token[0..c.token_len]) catch continue;
            try d.queries.append(d.gpa, q);
            _ = sink.sendFn(sink.ctx, c.node.address, w.buffered());
            stored += 1;
        }
        s.open = std.math.maxInt(usize);
        // Nobody but this node waits for the others.
        if (s.method != .find_node) try d.tell(.{ .done = .{ .search = s.number, .answered = heard, .stored = stored } });
    }

    fn over(s: *const Search) bool {
        return s.open == std.math.maxInt(usize);
    }

    fn tell(d: *Dht, e: Event) Allocator.Error!void {
        // A peer more or less; the end of a search is always told.
        if (e == .peer and d.events.items.len >= max_events) return;
        try d.events.append(d.gpa, e);
    }

    // ---- questions ----

    fn newQuery(d: *Dht, method: Method, to: Address, id: ?Id, number: ?u32, now: Time) ?Query {
        if (d.queries.items.len >= max_queries) return null;
        var q: Query = .{ .tid = undefined, .to = to, .id = id, .method = method, .search = number, .at = now };
        d.random.bytes(&q.tid);
        return q;
    }

    /// False when too many questions are open.
    fn ask(d: *Dht, method: Method, to: Address, id: ?Id, s: ?*const Search, sink: Sink, now: Time) Allocator.Error!bool {
        const q = d.newQuery(method, to, id, if (s) |x| x.number else null, now) orelse return false;
        try d.queries.append(d.gpa, q);
        var buffer: [max_packet]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        d.writeQuery(&w, &q, if (s) |x| &x.target else &d.id) catch return true;
        _ = sink.sendFn(sink.ctx, to, w.buffered());
        return true;
    }

    const E = std.Io.Writer.Error;

    fn writeQuery(d: *const Dht, w: *std.Io.Writer, q: *const Query, target: *const Id) E!void {
        const e: bencode.Encoder = .{ .w = w };
        try e.beginDict();
        try e.string("a");
        try e.beginDict();
        try e.keyString("id", &d.id);
        switch (q.method) {
            .get_peers => try e.keyString("info_hash", target),
            .find_node, .get => try e.keyString("target", target),
            else => {},
        }
        try e.end();
        if (d.options.read_only and q.method != .ping) {
            const zeros: [padded]u8 = @splat(0);
            try e.keyString("pad", zeros[0 .. padded - w.end - 60]);
        }
        try d.endQuery(e, q);
    }

    fn endQuery(d: *const Dht, e: bencode.Encoder, q: *const Query) E!void {
        try e.keyString("q", @tagName(q.method));
        if (d.options.read_only) try e.keyInt("ro", 1);
        try e.keyString("t", &q.tid);
        try e.keyString("y", "q");
        try e.end();
    }

    fn writeStore(d: *const Dht, w: *std.Io.Writer, q: *const Query, s: *const Search, permit: []const u8) E!void {
        const e: bencode.Encoder = .{ .w = w };
        try e.beginDict();
        try e.string("a");
        try e.beginDict();
        try e.keyString("id", &d.id);
        if (q.method == .announce_peer) {
            try e.keyString("info_hash", &s.target);
            try e.keyInt("port", s.port.?);
            try e.keyString("token", permit);
        } else {
            if (s.signed) |*x| {
                try e.keyString("k", &x.key);
                if (s.salt.len != 0) try e.keyString("salt", s.salt);
                try e.keyInt("seq", x.seq);
                try e.keyString("sig", &x.signature);
            }
            try e.keyString("token", permit);
            try e.string("v");
            try w.writeAll(s.value);
        }
        try e.end();
        try d.endQuery(e, q);
    }

    // ---- the table ----

    fn bucketOf(d: *Dht, id: *const Id) *Bucket {
        return &d.buckets[@min(commonBits(&d.id, id), 159)];
    }

    /// Nobody outside sends this node to its own network.
    fn mayName(from: Address, a: Address) bool {
        if (isLoopback(a)) return isLoopback(from);
        return isLocal(from) or !isLocal(a);
    }

    /// A node answered. Only those get into the table: their address is no lie.
    fn learn(d: *Dht, n: Node, sink: Sink, now: Time) Allocator.Error!void {
        if (std.mem.eql(u8, &n.id, &d.id) or !d.usable(n.address)) return;
        if (d.options.enforce and !idFits(&n.id, n.address)) return;
        const b = d.bucketOf(&n.id);
        for (b.items()) |*c| if (std.mem.eql(u8, &c.node.id, &n.id)) {
            // Nobody takes over the identity of one that is there.
            if (!address.eql(c.node.address, n.address)) {
                if (c.good(now)) return;
                c.node.address = n.address;
            }
            c.heard_at = now;
            c.fails = 0;
            b.changed_at = now;
            return;
        };
        for (&d.buckets) |*x| for (x.items(), 0..) |*c, i| {
            if (address.eql(c.node.address, n.address)) {
                // It has a new identity.
                x.len -= 1;
                x.list[i] = x.list[x.len];
                break;
            }
            if (!isLocal(n.address) and sameHost(c.node.address, n.address)) return;
        };
        const new: Contact = .{ .node = n, .heard_at = now };
        if (b.len < k) {
            b.list[b.len] = new;
            b.len += 1;
            b.changed_at = now;
            return;
        }
        var oldest: *Contact = &b.list[0];
        for (b.items()) |*c| {
            if (c.fails >= 2) {
                c.* = new;
                b.changed_at = now;
                return;
            }
            if (c.heard_at < oldest.heard_at) oldest = c;
        }
        if (!oldest.good(now) and !d.isAsked(oldest.node.address)) _ = try d.ask(.ping, oldest.node.address, oldest.node.id, null, sink, now);
    }

    fn isAsked(d: *const Dht, a: Address) bool {
        for (d.queries.items) |q| if (address.eql(q.to, a)) return true;
        return false;
    }

    fn silent(d: *Dht, id: *const Id, a: Address, now: Time) void {
        // When nobody answers, it is this node that is cut off.
        if (now -| d.heard_at > 3 * query_timeout) return;
        const b = d.bucketOf(id);
        for (b.items(), 0..) |*c, i| if (std.mem.eql(u8, &c.node.id, id) and address.eql(c.node.address, a)) {
            c.fails +|= 1;
            if (c.fails > 4) {
                b.len -= 1;
                b.list[i] = b.list[b.len];
            }
            return;
        };
    }

    /// The nearest nodes that have not failed, nearest first.
    pub fn nearest(d: *Dht, target: *const Id, out: []Node) []Node {
        var n: usize = 0;
        for (&d.buckets) |*b| for (b.items()) |*c| {
            if (c.fails != 0) continue;
            var at = n;
            while (at > 0 and closer(target, &c.node.id, &out[at - 1].id)) at -= 1;
            if (at == out.len) continue;
            if (n < out.len) n += 1;
            std.mem.copyBackwards(Node, out[at + 1 .. n], out[at .. n - 1]);
            out[at] = c.node;
        };
        return out[0..n];
    }

    // ---- packets ----

    /// A datagram that begins with "d".
    pub fn receive(d: *Dht, from: Address, bytes: []const u8, sink: Sink, now: Time) Allocator.Error!void {
        if (!d.usable(from)) return;
        _ = d.scratch.reset(.{ .retain_with_limit = 64 << 10 });
        const value = bencode.parse(d.scratch.allocator(), bytes, .{ .max_depth = 32, .max_values = 1100 }) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else {};
        if (value != .dict) return;
        const m = value.dict;
        const t = m.getString("t") orelse return;
        const y = m.getString("y") orelse return;
        if (t.len > 32 or y.len != 1) return;
        switch (y[0]) {
            'q' => try d.answer(from, &m, t, bytes, sink, now),
            'r', 'e' => {
                try d.answered(from, &m, t, sink, now);
                if (d.proof(from, now) != null) try d.answerHeld(from, sink, now);
            },
            else => {},
        }
    }

    fn answered(d: *Dht, from: Address, m: *const bencode.Dict, t: []const u8, sink: Sink, now: Time) Allocator.Error!void {
        const i = for (d.queries.items, 0..) |*q, i| {
            if (std.mem.eql(u8, &q.tid, t) and address.eql(q.to, from)) break i;
        } else return;
        const q = d.queries.swapRemove(i);
        d.heard_at = now;
        try d.prove(from, now);
        if (m.getString("ip")) |ip| d.vote(from, ip);
        const r = m.getDict("r") orelse return d.fail(&q, sink, now);
        const id = (r.getString("id") orelse return d.fail(&q, sink, now));
        if (id.len != 20) return d.fail(&q, sink, now);
        const node: Node = .{ .id = id[0..20].*, .address = from };
        if (q.id) |*x| if (!std.mem.eql(u8, x, &node.id)) {
            // Someone else lives there.
            d.silent(x, from, now);
            return d.fail(&q, sink, now);
        };
        try d.learn(node, sink, now);
        const s = d.search(q.search orelse return) orelse return;
        if (over(s)) return;
        try d.contacts(s, &r, from);
        if (q.id == null) {
            try d.consider(s, node);
            return d.advance(s, sink, now);
        }
        const c = for (s.list.items) |*c| {
            if (c.state == .asked and std.mem.eql(u8, &c.node.id, &node.id)) break c;
        } else return;
        c.state = .answered;
        s.open -= 1;
        if (r.getString("token")) |x| if (x.len <= max_token) {
            @memcpy(c.token[0..x.len], x);
            c.token_len = @intCast(x.len);
        };
        if (s.method == .get_peers) if (r.getList("values")) |list| for (list) |v| {
            const a = switch (v) {
                .string => |x| switch (x.len) {
                    address.v4_length => address.fromV4(x[0..address.v4_length]),
                    address.v6_length => address.fromV6(x[0..address.v6_length]),
                    else => continue,
                },
                else => continue,
            };
            if (d.usable(a) and mayName(from, a)) try d.tell(.{ .peer = .{ .search = s.number, .address = a } });
        };
        if (s.method == .get) try d.gotItem(s, &r);
        try d.advance(s, sink, now);
    }

    fn contacts(d: *Dht, s: *Search, r: *const bencode.Dict, from: Address) Allocator.Error!void {
        const length: usize = 20 + @as(usize, if (d.options.ip6) address.v6_length else address.v4_length);
        const list = r.getString(if (d.options.ip6) "nodes6" else "nodes") orelse return;
        if (list.len % length != 0) return;
        for (0..@min(list.len / length, 2 * k)) |i| {
            const x = list[i * length ..][0..length];
            const a = if (d.options.ip6) address.fromV6(x[20..][0..address.v6_length]) else address.fromV4(x[20..][0..address.v4_length]);
            if (mayName(from, a)) try d.consider(s, .{ .id = x[0..20].*, .address = a });
        }
    }

    fn gotItem(d: *Dht, s: *Search, r: *const bencode.Dict) Allocator.Error!void {
        const v = r.get("v") orelse return;
        var buffer: [max_value]u8 = undefined;
        const value = encoded(v, &buffer) orelse return;
        const x = signedOf(r) catch return;
        if (x) |*y| {
            if (!std.mem.eql(u8, &targetOf(&y.key, s.salt), &s.target) or !verify(y, s.salt, value)) return;
            if (s.signed) |old| if (old.seq >= y.seq) return;
            if (s.signed == null and s.value.len != 0) return;
        } else if (!std.mem.eql(u8, &targetOfValue(value), &s.target)) return;
        const own = try d.gpa.dupe(u8, value);
        d.gpa.free(s.value);
        s.value = own;
        s.signed = x;
    }

    fn fail(d: *Dht, q: *const Query, sink: Sink, now: Time) Allocator.Error!void {
        const s = d.search(q.search orelse return) orelse return;
        if (over(s)) return;
        if (q.id) |*id| for (s.list.items) |*c| if (c.state == .asked and std.mem.eql(u8, &c.node.id, id)) {
            c.state = .failed;
            s.open -= 1;
        };
        try d.advance(s, sink, now);
    }

    // ---- answers ----

    const Code = enum(i64) {
        protocol = 203,
        unknown = 204,
        too_big = 205,
        signature = 206,
        salt = 207,
        changed = 301,
        old = 302,
        full = 202,

        fn text(c: Code) []const u8 {
            return switch (c) {
                .protocol => "invalid arguments",
                .unknown => "method unknown",
                .too_big => "value too big",
                .signature => "invalid signature",
                .salt => "salt too big",
                .changed => "the sequence number is another",
                .old => "sequence number not higher than the current one",
                .full => "no room",
            };
        }
    };

    const Reply = struct {
        nodes: ?*const Id = null,
        token: bool = false,
        peers: ?*const Swarm = null,
        item: ?*const Stored = null,
        /// The one who asks has this one or a newer.
        has: ?i64 = null,
        most_nodes: usize = k,
        most_values: usize = 100,
        ip: bool = true,

        /// Leave out what can be done without best. False when there is nothing left.
        fn shorten(r: *Reply) bool {
            if (r.nodes != null and r.most_nodes > 0) {
                r.most_nodes -= 1;
            } else if (r.peers != null and r.most_values > 0) {
                r.most_values -= @min(r.most_values, 5);
            } else if (r.item != null) {
                r.item = null;
            } else if (r.ip) {
                r.ip = false;
            } else return false;
            return true;
        }
    };

    fn proof(d: *Dht, a: Address, now: Time) ?*Proof {
        for (d.proofs.items) |*x| if (address.eql(x.address, a)) return if (now -| x.at <= proof_time) x else null;
        return null;
    }

    fn prove(d: *Dht, a: Address, now: Time) Allocator.Error!void {
        for (d.proofs.items) |*x| if (address.eql(x.address, a)) {
            x.at = now;
            return;
        };
        const new: Proof = .{ .address = a, .at = now, .sent_at = now };
        if (d.proofs.items.len < max_proofs) return d.proofs.append(d.gpa, new);
        d.proofs.items[d.next_proof] = new;
        d.next_proof = (d.next_proof + 1) % max_proofs;
    }

    /// Keep a question, and ask whether it came from there. False if there is no room.
    fn hold(d: *Dht, from: Address, bytes: []const u8, sink: Sink, now: Time) Allocator.Error!bool {
        // What is sent instead of the answer is no longer either: with an identity and a target,
        // these questions have more bytes than a ping.
        if (bytes.len > 512) return false;
        if (d.held.items.len >= max_held or d.queries.items.len >= max_queries / 2) return false;
        var own: usize = 0;
        for (d.held.items) |*x| own += @intFromBool(address.eql(x.from, from));
        if (own >= max_held_each) return false;
        {
            const copy = try d.gpa.dupe(u8, bytes);
            errdefer d.gpa.free(copy);
            try d.held.append(d.gpa, .{ .from = from, .at = now, .bytes = copy });
        }
        if (!d.isAsked(from)) {
            d.budget -|= ping_length;
            _ = try d.ask(.ping, from, null, null, sink, now);
        }
        return true;
    }

    const ping_length = "d1:ad2:id20:iiiiiiiiiiiiiiiiiiiie1:q4:ping1:t4:tttt1:y1:qe".len;

    fn answerHeld(d: *Dht, from: Address, sink: Sink, now: Time) Allocator.Error!void {
        var i: usize = 0;
        while (i < d.held.items.len) {
            if (!address.eql(d.held.items[i].from, from)) {
                i += 1;
                continue;
            }
            const x = d.held.orderedRemove(i);
            defer d.gpa.free(x.bytes);
            try d.receive(from, x.bytes, sink, now);
        }
    }

    /// How long an answer may be. Whoever is not known to have asked gets no more bytes than came.
    fn room(d: *Dht, from: Address, question: usize, now: Time) usize {
        const x = d.proof(from, now) orelse return question;
        if (now -| x.sent_at >= 1000) {
            x.sent_at = now;
            x.sent = 0;
        }
        return if (x.sent + max_packet > each_rate) question else max_packet;
    }

    fn answer(d: *Dht, from: Address, m: *const bencode.Dict, t: []const u8, bytes: []const u8, sink: Sink, now: Time) Allocator.Error!void {
        if (d.options.read_only) return;
        d.refill(now);
        if (d.budget < max_packet) return;
        const most = d.room(from, bytes.len, now);
        const a = m.getDict("a") orelse return d.refuse(from, t, .protocol, most, sink);
        const id = a.getString("id") orelse return d.refuse(from, t, .protocol, most, sink);
        if (id.len != 20) return d.refuse(from, t, .protocol, most, sink);
        const method = std.meta.stringToEnum(Method, m.getString("q") orelse return d.refuse(from, t, .protocol, most, sink)) orelse
            return d.refuse(from, t, .unknown, most, sink);
        const target: ?Id = switch (method) {
            .ping, .put => null,
            else => x: {
                const x = a.getString(if (method == .find_node or method == .get) "target" else "info_hash") orelse return d.refuse(from, t, .protocol, most, sink);
                if (x.len != 20) return d.refuse(from, t, .protocol, most, sink);
                break :x x[0..20].*;
            },
        };
        const read_only = (m.getInt("ro") orelse 0) != 0;
        switch (method) {
            // One that says that it answers nothing cannot be asked.
            .find_node, .get_peers, .get => if (!read_only and d.proof(from, now) == null and try d.hold(from, bytes, sink, now)) return,
            else => {},
        }
        var r: Reply = .{};
        switch (method) {
            .ping => {},
            .find_node => r.nodes = &target.?,
            .get_peers => r = .{ .nodes = &target.?, .token = true, .peers = d.torrents.getPtr(target.?) },
            .get => r = .{ .nodes = &target.?, .token = true, .item = d.items.getPtr(target.?), .has = a.getInt("seq") },
            .announce_peer => {
                if (!d.tokenRight(from, a.getString("token"))) return d.refuse(from, t, .protocol, most, sink);
                const implied = (a.getInt("implied_port") orelse 0) != 0;
                const port = if (implied) address.port(from) else std.math.cast(u16, a.getInt("port") orelse 0) orelse 0;
                if (port == 0) return d.refuse(from, t, .protocol, most, sink);
                if (!try d.keepPeer(&target.?, address.withPort(from, port), now)) return d.refuse(from, t, .full, most, sink);
            },
            .put => {
                if (!d.tokenRight(from, a.getString("token"))) return d.refuse(from, t, .protocol, most, sink);
                // A signature costs time.
                d.budget -= max_packet / 2;
                if (try d.keepItem(&a, from, now)) |why| return d.refuse(from, t, why, most, sink);
            },
        }
        var buffer: [max_packet + 100]u8 = undefined;
        while (true) {
            var w: std.Io.Writer = .fixed(&buffer);
            if (d.writeReply(&w, from, t, &r, now)) |_| {
                if (w.end <= most) {
                    d.send(from, w.buffered(), bytes.len, sink, now);
                    break;
                }
            } else |_| {}
            if (!r.shorten()) return;
        }
        for (d.bucketOf(id[0..20]).items()) |*c| {
            if (std.mem.eql(u8, &c.node.id, id) and address.eql(c.node.address, from)) c.heard_at = @max(c.heard_at, now);
        }
    }

    fn refill(d: *Dht, now: Time) void {
        const more = @as(u64, d.options.answer_rate) * @min(now -| d.budget_at, 1000) / 1000;
        if (more == 0) return;
        d.budget = @min(d.budget + @as(usize, @intCast(more)), d.options.answer_rate);
        d.budget_at = now;
    }

    fn send(d: *Dht, to: Address, bytes: []const u8, question: usize, sink: Sink, now: Time) void {
        d.budget -|= bytes.len;
        if (bytes.len > question) if (d.proof(to, now)) |x| {
            x.sent += bytes.len;
        };
        _ = sink.sendFn(sink.ctx, to, bytes);
    }

    fn refuse(d: *Dht, to: Address, t: []const u8, why: Code, most: usize, sink: Sink) void {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        d.writeError(&w, to, t, why) catch return;
        if (w.end > most) return;
        d.budget -|= w.end;
        _ = sink.sendFn(sink.ctx, to, w.buffered());
    }

    fn writeError(_: *const Dht, w: *std.Io.Writer, to: Address, t: []const u8, why: Code) E!void {
        const e: bencode.Encoder = .{ .w = w };
        try e.beginDict();
        try e.string("e");
        try e.beginList();
        try e.int(@backingInt(why));
        try e.string(why.text());
        try e.end();
        try ending(e, to, t, "e");
    }

    /// The address that the question came from (BEP 42) belongs to every answer.
    fn ending(e: bencode.Encoder, to: Address, t: []const u8, y: []const u8) E!void {
        if (y[0] == 'e') try writeIp(e, to);
        try e.keyString("t", t);
        try e.keyString("y", y);
        try e.end();
    }

    fn writeIp(e: bencode.Encoder, to: Address) E!void {
        var c: [address.v6_length]u8 = undefined;
        try e.keyString("ip", address.compact(to, &c));
    }

    fn writeReply(d: *Dht, w: *std.Io.Writer, to: Address, t: []const u8, r: *const Reply, now: Time) E!void {
        const e: bencode.Encoder = .{ .w = w };
        try e.beginDict();
        if (r.ip) try writeIp(e, to);
        try e.string("r");
        try e.beginDict();
        try e.keyString("id", &d.id);
        var item = r.item;
        const signed: ?*const Signed = if (item) |x| if (x.signed) |*s| s else null else null;
        if (signed) |s| if (r.has) |n| if (n >= s.seq) {
            item = null;
        };
        if (item != null) if (signed) |s| try e.keyString("k", &s.key);
        if (r.nodes) |target| {
            var near: [k]Node = undefined;
            const list = d.nearest(target, near[0..r.most_nodes]);
            try e.string(if (d.options.ip6) "nodes6" else "nodes");
            try e.stringHeader(list.len * (20 + @as(usize, if (d.options.ip6) address.v6_length else address.v4_length)));
            for (list) |n| {
                var c: [address.v6_length]u8 = undefined;
                try w.writeAll(&n.id);
                try w.writeAll(address.compact(n.address, &c));
            }
        }
        if (signed) |s| {
            try e.keyInt("seq", s.seq);
            if (item != null) try e.keyString("sig", &s.signature);
        }
        if (r.token) try e.keyString("token", &d.token(to, 0));
        if (item) |x| {
            try e.string("v");
            try w.writeAll(x.value);
        }
        if (r.peers) |x| {
            // As many as fit, not always the same.
            const all = x.peers.items;
            const n = @min(all.len, r.most_values);
            const first = if (n == 0) 0 else d.random.uintLessThan(usize, all.len);
            try e.string("values");
            try e.beginList();
            for (0..n) |i| {
                const p = &all[(first + i) % all.len];
                var c: [address.v6_length]u8 = undefined;
                if (now -| p.at < peer_time) try e.string(address.compact(p.address, &c));
            }
            try e.end();
        }
        try e.end();
        try ending(e, to, t, "r");
    }

    // ---- what is kept for others ----

    fn token(d: *const Dht, a: Address, age: usize) [8]u8 {
        var mac: std.crypto.auth.hmac.sha2.HmacSha256 = .init(&d.secrets[age]);
        switch (a) {
            inline else => |x| mac.update(&x.bytes),
        }
        var out: [32]u8 = undefined;
        mac.final(&out);
        return out[0..8].*;
    }

    fn tokenRight(d: *const Dht, from: Address, given: ?[]const u8) bool {
        const g = given orelse return false;
        if (g.len != 8) return false;
        const new = std.crypto.timing_safe.eql([8]u8, d.token(from, 0), g[0..8].*);
        const old = std.crypto.timing_safe.eql([8]u8, d.token(from, 1), g[0..8].*);
        return new or old;
    }

    pub fn keepPeer(d: *Dht, hash: *const Id, a: Address, now: Time) Allocator.Error!bool {
        if (d.torrents.getPtr(hash.*) == null) {
            if (d.torrents.count() >= d.options.max_torrents) return false;
            // Nobody takes all the room.
            var own: usize = 0;
            var it = d.torrents.valueIterator();
            while (it.next()) |x| own += @intFromBool(sameHost(x.owner, a));
            if (own >= d.options.max_torrents / 4) return false;
            try d.torrents.put(d.gpa, hash.*, .{ .owner = a });
        }
        const list = &d.torrents.getPtr(hash.*).?.peers;
        var own: usize = 0;
        for (list.items) |*p| {
            if (address.eql(p.address, a)) {
                p.at = now;
                return true;
            }
            own += @intFromBool(sameHost(p.address, a));
        }
        if (own >= 8 or list.items.len >= d.options.max_peers) return false;
        try list.append(d.gpa, .{ .address = a, .at = now });
        return true;
    }

    /// Why not, if not.
    pub fn keepItem(d: *Dht, a: *const bencode.Dict, from: Address, now: Time) Allocator.Error!?Code {
        var buffer: [max_value]u8 = undefined;
        const value = encoded(a.get("v") orelse return .protocol, &buffer) orelse return .too_big;
        const x = signedOf(a) catch return .protocol;
        const salt = a.getString("salt") orelse "";
        if (salt.len > max_salt) return .salt;
        if (x) |*y| if (!verify(y, salt, value)) return .signature;
        const target = if (x) |*y| targetOf(&y.key, salt) else targetOfValue(value);
        if (d.items.getPtr(target)) |old| {
            if (x) |*y| {
                const z = &(old.signed orelse return .protocol);
                if (a.get("cas") != null and a.getInt("cas") != z.seq) return .changed;
                if (y.seq < z.seq or (y.seq == z.seq and !std.mem.eql(u8, old.value, value))) return .old;
            } else if (old.signed != null) return .protocol;
            const own = try d.gpa.dupe(u8, value);
            d.gpa.free(old.value);
            old.value = own;
            old.signed = x;
            old.at = now;
            return null;
        }
        if (d.items.count() >= d.options.max_items) return .full;
        var own: usize = 0;
        var it = d.items.valueIterator();
        while (it.next()) |y| own += @intFromBool(sameHost(y.owner, from));
        if (own >= d.options.max_items / 4) return .full;
        const copy = try d.gpa.dupe(u8, value);
        errdefer d.gpa.free(copy);
        try d.items.put(d.gpa, target, .{ .value = copy, .signed = x, .owner = from, .at = now });
        return null;
    }

    // ---- this node's own address ----

    fn vote(d: *Dht, from: Address, ip: []const u8) void {
        const says = switch (ip.len) {
            address.v4_length => address.fromV4(ip[0..address.v4_length]),
            address.v6_length => address.fromV6(ip[0..address.v6_length]),
            else => return,
        };
        if (!d.usable(address.withPort(says, 1))) return;
        for (&d.votes) |*v| if (v.*) |*x| if (sameHost(x.voter, from)) {
            x.says = says;
            return;
        };
        d.votes[d.vote_count % d.votes.len] = .{ .voter = from, .says = says };
        d.vote_count +%= 1;
    }

    /// What most say, if enough do.
    pub fn ownAddress(d: *const Dht) ?Address {
        var all: usize = 0;
        for (d.votes) |v| all += @intFromBool(v != null);
        for (d.votes) |v| {
            const says = (v orelse continue).says;
            var n: usize = 0;
            for (d.votes) |x| if (x) |y| {
                n += @intFromBool(sameHost(y.says, says));
            };
            if (n >= 4 and n * 2 > all) return address.withPort(says, 0);
        }
        return null;
    }

    fn checkOwnId(d: *Dht) void {
        const a = d.ownAddress() orelse return;
        if (idFits(&d.id, a)) return;
        d.id = idFor(a, d.random);
        // The buckets are about the distance from it.
        var old = d.buckets;
        d.buckets = @splat(.{});
        for (&old) |*b| for (b.items()) |c| {
            const x = d.bucketOf(&c.node.id);
            if (x.len == k) continue;
            x.list[x.len] = c;
            x.len += 1;
            x.changed_at = b.changed_at;
        };
        d.started_at = null;
        d.neighbours_at = 0;
        d.neighbours_wait = 10_000;
    }

    // ---- time ----

    /// About every second.
    pub fn tick(d: *Dht, sink: Sink, now: Time) Allocator.Error!void {
        var i: usize = 0;
        while (i < d.queries.items.len) {
            if (now -| d.queries.items[i].at < query_timeout) {
                i += 1;
                continue;
            }
            const q = d.queries.swapRemove(i);
            if (q.id) |*id| d.silent(id, q.to, now);
            try d.fail(&q, sink, now);
        }
        if (now -| d.secret_at >= token_time) {
            d.secret_at = now;
            d.secrets[1] = d.secrets[0];
            d.random.bytes(&d.secrets[0]);
        }
        while (d.held.items.len != 0 and now -| d.held.items[0].at >= query_timeout) d.gpa.free(d.held.orderedRemove(0).bytes);
        d.checkOwnId();
        // A lost packet is no reason to forget a node, so it is asked again.
        for (&d.buckets) |*b| for (b.items()) |*c| {
            if (c.fails != 0 and d.queries.items.len < max_queries / 2 and !d.isAsked(c.node.address)) _ = try d.ask(.ping, c.node.address, c.node.id, null, sink, now);
        };
        try d.start(sink, now);
        if (now >= d.neighbours_at and d.nodeCount() != 0) {
            // Those that came later, or whose packets were lost, are not known yet.
            if (d.neighbours_at != 0) _ = d.begin(.find_node, d.id) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            d.neighbours_at = now + d.neighbours_wait;
            d.neighbours_wait = @min(d.neighbours_wait * 2, 10 * minute);
        }
        for (d.searches.items) |*s| if (!over(s)) try d.advance(s, sink, now);
        if (now -| d.swept_at >= minute) {
            d.swept_at = now;
            d.expire(now);
            try d.refresh(now);
        }
        i = 0;
        while (i < d.searches.items.len) {
            const s = &d.searches.items[i];
            if (s.method == .find_node and over(s)) d.forget(s.number) else i += 1;
        }
    }

    /// Ask the first nodes for those near this one.
    fn start(d: *Dht, sink: Sink, now: Time) Allocator.Error!void {
        if (d.starts.items.len == 0) return;
        // Again and again: nodes that only know each other look like the whole network to themselves.
        if (d.started_at) |t| if (now -| t < d.start_wait) return;
        d.start_wait = if (d.started_at == null) start_again else @min(d.start_wait * 2, @as(Time, if (d.nodeCount() == 0) minute else 10 * minute));
        d.started_at = now;
        const s = d.begin(.find_node, d.id) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else {};
        const number = s.number;
        for (d.starts.items) |a| {
            const x = d.search(number) orelse return;
            _ = try d.ask(.find_node, a, null, x, sink, now);
        }
    }

    fn waitsForStart(d: *const Dht, s: *const Search) bool {
        for (d.queries.items) |*q| if (q.id == null and q.search == s.number) return true;
        return false;
    }

    /// Search in one part of the table that nothing was heard of for long.
    fn refresh(d: *Dht, now: Time) Allocator.Error!void {
        var deepest: usize = 0;
        for (&d.buckets, 0..) |*b, i| if (b.len != 0) {
            deepest = i;
        };
        if (d.nodeCount() == 0) return;
        for (d.buckets[0..@min(deepest + 2, 160)], 0..) |*b, i| {
            if (now -| b.changed_at < good_for) continue;
            b.changed_at = now;
            // The same bits as this node's identity up to there, then another.
            var target: Id = undefined;
            d.random.bytes(&target);
            for (0..i + 1) |bit| {
                const mask = @as(u8, 0x80) >> @intCast(bit % 8);
                const own = d.id[bit / 8] & mask;
                target[bit / 8] = (target[bit / 8] & ~mask) | (if (bit == i) own ^ mask else own);
            }
            _ = d.begin(.find_node, target) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            return;
        }
    }

    fn expire(d: *Dht, now: Time) void {
        // Removing makes the iterator useless: one of them each time round.
        while (true) {
            var it = d.torrents.iterator();
            const dead = while (it.next()) |e| {
                const list = &e.value_ptr.peers;
                var i: usize = 0;
                while (i < list.items.len) {
                    if (now -| list.items[i].at >= peer_time) _ = list.swapRemove(i) else i += 1;
                }
                if (list.items.len == 0) break e.key_ptr.*;
            } else break;
            if (d.torrents.fetchRemove(dead)) |e| {
                var list = e.value.peers;
                list.deinit(d.gpa);
            }
        }
        while (true) {
            var it = d.items.iterator();
            const dead = while (it.next()) |e| {
                if (now -| e.value_ptr.at >= item_time) break e.key_ptr.*;
            } else break;
            if (d.items.fetchRemove(dead)) |e| d.gpa.free(e.value.value);
        }
    }
};

/// The bytes of a value, which has only one encoding. Null if there are too many.
fn encoded(v: bencode.Value, buffer: *[max_value]u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    const e: bencode.Encoder = .{ .w = &w };
    e.value(v) catch return null;
    return w.buffered();
}

/// Null for a plain item.
fn signedOf(x: *const bencode.Dict) error{Invalid}!?Signed {
    const key = x.get("k") orelse return null;
    const signature = x.getString("sig") orelse return error.Invalid;
    if (key != .string or key.string.len != 32 or signature.len != 64) return error.Invalid;
    return .{ .key = key.string[0..32].*, .signature = signature[0..64].*, .seq = x.getInt("seq") orelse return error.Invalid };
}
