//! One torrent and the peers it is exchanged with. No sockets, no clock: the caller moves the
//! bytes and says what time it is, and this decides what to send. Nothing is stored, announced
//! or passed on before its hash has been checked.

const std = @import("std");
const bencode = @import("bencode.zig");
const merkle = @import("merkle.zig");
const metainfo = @import("metainfo.zig");
const wire = @import("wire.zig");
const address = @import("address.zig");
const dht = @import("dht.zig");
const limits = @import("limits.zig");
const Address = address.Address;
const Allocator = std.mem.Allocator;
const Metainfo = metainfo.Metainfo;
const block_length = wire.block_length;

/// Milliseconds on a clock that nobody sets.
pub const Time = u64;

/// Where the pieces are. `read` is only asked for pieces that have been checked.
pub const Storage = struct {
    ctx: *anyopaque,
    readFn: *const fn (*anyopaque, piece: u32, begin: u32, out: []u8) error{StorageFailed}!void,
    writeFn: *const fn (*anyopaque, piece: u32, data: []const u8) error{StorageFailed}!void,
};

pub const Options = struct {
    /// Sent to everyone; the caller makes it up at random.
    peer_id: [20]u8,
    /// Where others can connect to; zero when nowhere.
    listen_port: u16 = 0,
    max_peers: u32 = 128,
    /// Peers served at one time.
    upload_slots: u32 = 8,
    /// For pieces that are not complete yet. Two pieces are always allowed.
    piece_memory: usize = 64 << 20,
    /// Tell peers about peers (BEP 11). A private torrent never does.
    peer_exchange: bool = true,
    /// The UDP port of this program's DHT node, for peers (BEP 5). Zero if there is none.
    dht_port: u16 = 0,
    /// The largest info dictionary accepted from peers.
    max_metadata: u32 = 16 << 20,
};

pub const Reason = enum {
    /// The caller said so, or the other side is gone.
    disconnected,
    protocol_error,
    wrong_torrent,
    /// A connection to oneself, or a second one to the same peer.
    duplicate,
    timeout,
    /// It sent data that failed its check. Do not connect to it again.
    bad_data,
    /// Connect again: the torrent has turned out to be a hybrid, and its hashes are only to be
    /// had over version 2.
    upgrade,
};

pub const Event = union(enum) {
    /// Checked and stored.
    piece: u32,
    /// The info dictionary has arrived; call `start` with its storage.
    metadata,
    /// Every piece is there.
    complete,
    /// Close this connection when what it has left to send is out; then call `remove`.
    close: struct { peer: PeerId, reason: Reason },
    /// A peer that another peer knows.
    found: Address,
    /// A peer's DHT node.
    dht_node: Address,
    /// Nothing more will be exchanged.
    failed: enum {
        storage,
        /// The info dictionary is the right one, and one that this program refuses.
        metadata,
    },
};

pub const PeerId = enum(u32) { _ };

const extended_metadata = 1;
const extended_pex = 2;
/// Requests from one peer held at a time; it is told so.
const max_queue = 512;
/// Requests to one peer outstanding at a time.
const max_pipeline = 512;
const min_pipeline = 8;
/// Bytes waiting for one peer before no more are made.
const output_mark = 512 << 10;
const metadata_block = 16 << 10;
const max_early_haves = 4096;
const max_spare = 8;

const handshake_timeout = 20_000;
const silence_timeout = 180_000;
const keep_alive_interval = 90_000;
const request_timeout = 30_000;
/// Peers asked for one block at the same time.
const max_asked = 200;
const snub_timeout = 120_000;
const choke_interval = 10_000;
const optimistic_interval = 30_000;
/// Who takes nothing of what waits for it for this long needs no slot.
const stall_timeout = 5_000;
const hash_rest = 15_000;
const max_leaf_work = 64 << 20;
const pex_interval = 60_000;
const max_pex = 50;

const Bits = std.DynamicBitSetUnmanaged;

const Peer = struct {
    generation: u16 = 0,
    used: bool = false,
    closing: bool = false,
    outgoing: bool = false,
    shaken: bool = false,
    sent_handshake: bool = false,
    asked_v2: bool = false,
    /// The connection speaks version 2: hash messages, and truncated last pieces.
    v2: bool = false,
    fast: bool = false,
    extensions: bool = false,
    /// Sent its first message after the handshake, so no bitfield can follow.
    begun: bool = false,
    address: ?Address = null,
    /// Where it can be connected to.
    listening: ?Address = null,
    dht: bool = false,
    peer_id: [20]u8 = @splat(0),

    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    /// Something was taken since the last tick.
    moved: bool = false,
    /// Since when something waits for it and nothing is taken.
    still_since: ?Time = null,
    /// How often it lost its slot for that.
    stalls: u8 = 0,
    /// When it said that it wants something, or lost its slot.
    waits_since: Time = 0,

    choking_us: bool = true,
    choked: bool = true,
    interested_in_us: bool = false,
    interested: bool = false,

    have: Bits = .{},
    have_count: u32 = 0,
    /// What it said it has before we knew how many pieces there are.
    early_bitfield: []u8 = &.{},
    early_all: bool = false,
    early_haves: std.ArrayList(u32) = .empty,

    pending: std.ArrayList(Pending) = .empty,
    /// Requests that count: not cancelled.
    live: u32 = 0,
    queue: std.ArrayList(wire.Block) = .empty,
    hash_queue: std.ArrayList(wire.HashRange) = .empty,
    /// How many requests it holds at a time.
    reqq: u32 = 250,
    snubbed: bool = false,
    unasked: u32 = 0,
    rest_until: Time = 0,

    remote_metadata: u8 = 0,
    remote_pex: u8 = 0,
    metadata_size: u32 = 0,
    /// Whoever has waited longest is asked for metadata next.
    metadata_turn: Time = 0,
    metadata_tries: u6 = 0,
    /// Pieces it was to deliver alone and did not.
    late: u32 = 0,
    metadata_served: u32 = 0,
    hash_pending: ?wire.HashRange = null,
    hash_pending_at: Time = 0,
    /// It has just refused; not to be asked before this.
    hashes_rest_until: Time = 0,
    /// Bytes read to make leaf hashes for it since the last round.
    leaf_work: u64 = 0,

    connected_at: Time = 0,
    heard_at: Time = 0,
    sent_at: Time = 0,
    /// The last block that came, or when the first of the requests outstanding was sent.
    useful_at: Time = 0,
    snubbed_at: Time = 0,
    pex_at: Time = 0,
    pex_heard_at: ?Time = null,
    pex_told: std.ArrayList(Address) = .empty,

    downloaded: u64 = 0,
    uploaded: u64 = 0,
    window: u64 = 0,
    window_up: u64 = 0,
    /// Bytes a second, smoothed.
    rate: u64 = 0,
    rate_up: u64 = 0,

    fn deinit(p: *Peer, gpa: Allocator) void {
        p.in.deinit(gpa);
        p.out.deinit(gpa);
        p.have.deinit(gpa);
        gpa.free(p.early_bitfield);
        p.early_haves.deinit(gpa);
        p.pending.deinit(gpa);
        p.queue.deinit(gpa);
        p.hash_queue.deinit(gpa);
        p.pex_told.deinit(gpa);
        p.* = .{ .generation = p.generation +% 1 };
    }

    fn stalled(p: *const Peer, now: Time) bool {
        return now -| (p.still_since orelse return false) >= stall_timeout;
    }

    /// Whether every request gets an answer: the fast extension, and version 2.
    fn answers(p: *const Peer) bool {
        return p.fast or p.v2;
    }
};

const Pending = struct { block: wire.Block, cancelled: bool = false };

/// A piece on its way in.
const Active = struct {
    piece: u32,
    data: []u8,
    /// `data` and what is behind it, a whole piece.
    room: []u8,
    /// Requests outstanding for each block; `received` once it is there.
    blocks: []u8,
    received: u32 = 0,
    /// Blocks that nobody has been asked for.
    open: u32,
    /// The slot of the peer each block came from.
    from: []PeerId,
    /// Failed its check once: now all of it from one peer, so that the next failure has a name.
    solo: bool = false,
    solo_peer: ?PeerId = null,
    solo_at: Time = 0,
    solo_tries: u6 = 0,
    begun_at: Time,

    const received_mark = 0xff;

    fn blockLength(a: *const Active, block: usize) u32 {
        return @intCast(@min(block_length, a.data.len - block * block_length));
    }
};

const Metadata = struct {
    bytes: []u8,
    peer: PeerId,
    begun_at: Time,
    next_ask: u32 = 0,
    received: u32 = 0,
    have: Bits,
    progress_at: Time,
};

/// The upper part of a file's hash tree, from the piece layer to the root, for answering.
const Tree = struct {
    /// All layers one after another, whole ones, the piece layer first.
    hashes: []merkle.Hash,
    layers: usize,

    fn node(t: *const Tree, layer: usize, index: usize) merkle.Hash {
        var offset: usize = 0;
        for (0..layer) |l| offset += @as(usize, 1) << @intCast(t.layers - l);
        return t.hashes[offset + index];
    }
};

/// A piece layer that is being fetched.
const LayerFetch = struct {
    hashes: []u8,
    chunks: Bits,
    asked: Bits,
};

pub const Swarm = struct {
    gpa: Allocator,
    /// For what lives as long as the torrent: metadata and piece layers that came from peers.
    arena: std.heap.ArenaAllocator,
    random: std.Random,
    options: Options,
    v1: ?[20]u8,
    v2: ?merkle.Hash,
    m: ?Metainfo = null,
    storage: ?Storage = null,
    private: bool = false,

    have: Bits = .{},
    have_count: u32 = 0,
    /// Pieces being fetched, for picking without a search.
    in_progress: Bits = .{},
    /// Pieces that failed once.
    suspect: Bits = .{},
    availability: []u16 = &.{},
    active: std.ArrayList(*Active) = .empty,
    /// Room for whole pieces, to be used again.
    spare: std.ArrayList([]u8) = .empty,

    peers: []Peer,
    events: std.ArrayList(Event) = .empty,
    metadata: ?Metadata = null,
    /// Parallel to `m.files`, for the files whose piece layer is missing.
    fetches: []?LayerFetch = &.{},
    /// The files that have a hash tree, by its root, identical ones in their order.
    by_root: []u32 = &.{},
    /// Files whose piece layer is missing. None before `first_missing`.
    missing: usize = 0,
    first_missing: usize = 0,
    /// Pieces whose own hash is known. Only kept while layers are missing.
    known: Bits = .{},
    trees: []?Tree = &.{},
    scratch: []u8 = &.{},

    downloaded: u64 = 0,
    uploaded: u64 = 0,
    wasted: u64 = 0,
    /// An event has said why. Nothing more is asked for or served.
    failed: bool = false,
    second_at: Time = 0,
    choke_at: Time = 0,
    optimistic_at: Time = 0,
    optimistic: ?PeerId = null,

    pub const Identity = union(enum) {
        /// A torrent whose info dictionary is known. The metainfo has to stay as long as the swarm.
        metainfo: Metainfo,
        hashes: struct { v1: ?[20]u8, v2: ?merkle.Hash },
    };

    /// `random` has to be good enough that peers cannot guess it. After a `.metainfo`, call `start`.
    pub fn init(gpa: Allocator, identity: Identity, options: Options, random: std.Random) Allocator.Error!Swarm {
        const peers = try gpa.alloc(Peer, @min(options.max_peers, std.math.maxInt(u16)));
        @memset(peers, .{});
        var s: Swarm = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .random = random,
            .options = options,
            .v1 = null,
            .v2 = null,
            .peers = peers,
        };
        switch (identity) {
            .metainfo => |m| {
                s.m = m;
                s.v1 = m.v1;
                s.v2 = m.v2;
                s.private = m.private;
            },
            .hashes => |h| {
                std.debug.assert(h.v1 != null or h.v2 != null);
                s.v1 = h.v1;
                s.v2 = h.v2;
            },
        }
        return s;
    }

    pub fn deinit(s: *Swarm) void {
        for (s.peers) |*p| if (p.used) p.deinit(s.gpa);
        s.gpa.free(s.peers);
        for (s.active.items) |a| s.freeActive(a);
        s.active.deinit(s.gpa);
        for (s.spare.items) |x| s.gpa.free(x);
        s.spare.deinit(s.gpa);
        s.dropMetadata();
        for (s.fetches) |*f| if (f.*) |*x| s.freeFetch(x);
        s.gpa.free(s.fetches);
        s.gpa.free(s.by_root);
        s.known.deinit(s.gpa);
        for (s.trees) |t| if (t) |x| s.gpa.free(x.hashes);
        s.gpa.free(s.trees);
        s.gpa.free(s.scratch);
        s.gpa.free(s.availability);
        s.have.deinit(s.gpa);
        s.in_progress.deinit(s.gpa);
        s.suspect.deinit(s.gpa);
        s.events.deinit(s.gpa);
        s.arena.deinit();
        s.* = undefined;
    }

    /// Begin to exchange pieces. `have` says which are stored and checked already.
    pub fn start(s: *Swarm, storage: Storage, have: *const Bits, now: Time) Allocator.Error!void {
        const m = &s.m.?;
        std.debug.assert(s.storage == null and have.bit_length == m.piece_count);
        s.have = try have.clone(s.gpa);
        s.have_count = @intCast(have.count());
        s.in_progress = try .initEmpty(s.gpa, m.piece_count);
        s.suspect = try .initEmpty(s.gpa, m.piece_count);
        s.availability = try s.gpa.alloc(u16, m.piece_count);
        @memset(s.availability, 0);
        s.fetches = try s.gpa.alloc(?LayerFetch, m.files.len);
        @memset(s.fetches, null);
        try s.indexFiles();
        s.trees = try s.gpa.alloc(?Tree, m.files.len);
        @memset(s.trees, null);
        s.scratch = try s.gpa.alloc(u8, @max(block_length, wire.max_hashes * 32 * 2));
        s.storage = storage;
        if (s.complete()) try s.events.append(s.gpa, .complete);
        for (s.peers) |*p| {
            if (!p.used or !p.shaken or p.closing) continue;
            // Asked for metadata only until here, so what it has was put aside.
            s.adoptEarly(p) catch |e| switch (e) {
                error.ProtocolError => {
                    try s.close(p, .protocol_error);
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            // Peers were told of no pieces when they connected.
            var it = s.have.iterator(.{});
            while (it.next()) |piece| try s.send(p, .{ .have = @intCast(piece) });
            try s.updateInterest(p);
            try s.fill(p, now);
        }
    }

    fn indexFiles(s: *Swarm) Allocator.Error!void {
        const m = &s.m.?;
        var n: usize = 0;
        for (m.files) |*f| n += @intFromBool(f.root != null);
        s.by_root = try s.gpa.alloc(u32, n);
        n = 0;
        for (m.files, 0..) |*f, i| {
            if (f.root == null) continue;
            s.by_root[n] = @intCast(i);
            n += 1;
            s.missing += @intFromBool(lacksLayer(m, f));
        }
        std.mem.sort(u32, s.by_root, m.files, struct {
            fn lessThan(files: []const metainfo.File, a: u32, b: u32) bool {
                return std.mem.order(u8, &files[a].root.?, &files[b].root.?) == .lt;
            }
        }.lessThan);
        if (s.missing == 0) return;
        s.known = try .initFull(s.gpa, m.piece_count);
        for (m.files) |*f| if (lacksLayer(m, f)) s.known.setRangeValue(piecesOf(m, f), false);
    }

    /// Of a file with a hash tree, which begins with a piece of its own.
    fn piecesOf(m: *const Metainfo, f: *const metainfo.File) std.bit_set.Range {
        const first: usize = @intCast(f.offset / m.piece_length);
        return .{ .start = first, .end = first + @as(usize, @intCast(merkle.parts(f.length, m.piece_length))) };
    }

    /// The files with this root.
    fn withRoot(s: *const Swarm, root: *const merkle.Hash) []const u32 {
        const Context = struct {
            files: []const metainfo.File,
            root: *const merkle.Hash,
            fn compare(c: @This(), i: u32) std.math.Order {
                return std.mem.order(u8, c.root, &c.files[i].root.?);
            }
        };
        const m = &(s.m orelse return &.{});
        const from, const to = std.sort.equalRange(u32, s.by_root, Context{ .files = m.files, .root = root }, Context.compare);
        return s.by_root[from..to];
    }

    pub fn complete(s: *const Swarm) bool {
        return s.storage != null and s.have_count == s.m.?.piece_count;
    }

    /// Bytes of data still wanted, for trackers.
    pub fn left(s: *const Swarm) u64 {
        const m = &(s.m orelse return 1);
        if (s.storage == null) return m.data_total;
        if (s.complete()) return 0;
        var n: u64 = 0;
        var it = s.have.iterator(.{ .kind = .unset });
        while (it.next()) |piece| n += m.pieceLength(@intCast(piece));
        return n;
    }

    pub fn nextEvent(s: *Swarm) ?Event {
        return if (s.events.items.len == 0) null else s.events.orderedRemove(0);
    }

    pub fn peerCount(s: *const Swarm) u32 {
        var n: u32 = 0;
        for (s.peers) |*p| n += @intFromBool(p.used and !p.closing);
        return n;
    }

    pub const Info = struct { address: ?Address, listening: ?Address, shaken: bool, v2: bool, downloaded: u64, uploaded: u64, rate: u64, rate_up: u64, pieces: u32, seed: bool };

    pub fn info(s: *const Swarm, id: PeerId) ?Info {
        const p = s.find(id) orelse return null;
        return .{ .address = p.address, .listening = p.listening, .shaken = p.shaken, .v2 = p.v2, .downloaded = p.downloaded, .uploaded = p.uploaded, .rate = p.rate, .rate_up = p.rate_up, .pieces = p.have_count, .seed = s.isSeed(p) };
    }

    /// Whether a handshake with this hash belongs here.
    pub fn accepts(s: *const Swarm, hash: *const [20]u8) bool {
        return s.versionOf(hash) != null;
    }

    const Version = enum { v1, v2 };
    fn versionOf(s: *const Swarm, hash: *const [20]u8) ?Version {
        if (s.v1) |*h| if (std.mem.eql(u8, h, hash)) return .v1;
        if (s.v2) |*h| if (std.mem.eql(u8, h[0..20], hash)) return .v2;
        return null;
    }

    // ---- connections ----

    fn idOf(s: *const Swarm, p: *const Peer) PeerId {
        const slot = (@intFromPtr(p) - @intFromPtr(s.peers.ptr)) / @sizeOf(Peer);
        return @fromBackingInt(@intCast(@as(u32, p.generation) << 16 | @as(u32, @intCast(slot))));
    }
    fn find(s: *const Swarm, id: PeerId) ?*Peer {
        const n = @backingInt(id);
        const slot = n & 0xffff;
        if (slot >= s.peers.len) return null;
        const p = &s.peers[slot];
        return if (p.used and p.generation == n >> 16) p else null;
    }

    /// A connection that is open. `where` is its other end, if there is such a thing.
    pub fn add(s: *Swarm, outgoing: bool, where: ?Address, now: Time) (Allocator.Error || error{TooManyPeers})!PeerId {
        const p = for (s.peers) |*p| {
            if (!p.used) break p;
        } else return error.TooManyPeers;
        p.* = .{
            .generation = p.generation,
            .used = true,
            .outgoing = outgoing,
            .address = where,
            .listening = if (outgoing) where else null,
            .connected_at = now,
            .heard_at = now,
            .sent_at = now,
            .useful_at = now,
            .metadata_turn = now,
            .pex_at = now,
        };
        errdefer p.deinit(s.gpa);
        // Version 1 peers know a hybrid by its version 1 hash only; piece layers come only by version 2.
        const layers = if (s.m) |*m| m.layersCompleteCached() else s.v2 == null;
        if (outgoing) try s.sendHandshake(p, if (s.v2 == null or (s.v1 != null and layers)) .v1 else .v2);
        return s.idOf(p);
    }

    /// The connection is gone.
    pub fn remove(s: *Swarm, id: PeerId, now: Time) Allocator.Error!void {
        const p = s.find(id) orelse return;
        s.release(p);
        s.forget(p);
        p.deinit(s.gpa);
        if (s.optimistic == id) s.optimistic = null;
        if (s.metadata) |md| if (md.peer == id) s.dropMetadata();
        try s.fillAll(now);
    }

    /// What it had is no longer available, and what it was asked for is open again.
    fn forget(s: *Swarm, p: *Peer) void {
        if (s.storage == null) return;
        if (p.have.bit_length != 0) {
            var it = p.have.iterator(.{});
            while (it.next()) |piece| s.availability[piece] -= 1;
            p.have.unsetAll();
            p.have_count = 0;
        }
    }

    fn close(s: *Swarm, p: *Peer, reason: Reason) Allocator.Error!void {
        if (p.closing) return;
        p.closing = true;
        s.release(p);
        s.forget(p);
        const id = s.idOf(p);
        if (s.metadata) |md| if (md.peer == id) s.dropMetadata();
        try s.events.append(s.gpa, .{ .close = .{ .peer = id, .reason = reason } });
    }

    fn fail(s: *Swarm, why: @FieldType(Event, "failed")) Allocator.Error!void {
        if (s.failed) return;
        s.failed = true;
        try s.events.append(s.gpa, .{ .failed = why });
    }

    /// Bytes to send to a peer; valid until the next call that changes something.
    pub fn output(s: *Swarm, id: PeerId) []const u8 {
        const p = s.find(id) orelse return "";
        return p.out.items[p.out_start..];
    }

    /// The first `n` of them are on their way.
    pub fn sent(s: *Swarm, id: PeerId, n: usize, now: Time) Allocator.Error!void {
        const p = s.find(id) orelse return;
        p.out_start += n;
        p.sent_at = now;
        if (n != 0) p.moved = true;
        if (p.out_start == p.out.items.len) {
            p.out.clearRetainingCapacity();
            p.out_start = 0;
        } else if (p.out_start > output_mark) {
            const rest = p.out.items[p.out_start..];
            std.mem.copyForwards(u8, p.out.items, rest);
            p.out.shrinkRetainingCapacity(rest.len);
            p.out_start = 0;
        }
        if (!p.closing) try s.serve(p);
    }

    fn waiting(p: *const Peer) usize {
        return p.out.items.len - p.out_start;
    }

    fn sendHandshake(s: *Swarm, p: *Peer, version: Version) Allocator.Error!void {
        const h: wire.Handshake = .{
            .reserved = .{ .extensions = true, .fast = true, .v2 = s.v2 != null and s.v1 != null, .dht = s.dhtAllowed() },
            .hash = switch (version) {
                .v1 => s.v1.?,
                .v2 => s.v2.?[0..20].*,
            },
            .peer_id = s.options.peer_id,
        };
        try p.out.appendSlice(s.gpa, &h.encode());
        p.sent_handshake = true;
        p.asked_v2 = version == .v2;
    }

    fn send(s: *Swarm, p: *Peer, m: wire.Message) Allocator.Error!void {
        const h = wire.encode(m);
        try p.out.appendSlice(s.gpa, h.slice());
        switch (m) {
            .bitfield => |b| try p.out.appendSlice(s.gpa, b),
            .piece => |x| try p.out.appendSlice(s.gpa, x.data),
            .extended => |x| try p.out.appendSlice(s.gpa, x.payload),
            .hashes => |x| try p.out.appendSlice(s.gpa, x.hashes),
            else => {},
        }
    }

    // ---- what comes in ----

    /// Bytes from a peer. A peer that breaks the rules is closed by an event, not by an error.
    pub fn receive(s: *Swarm, id: PeerId, bytes: []const u8, now: Time) Allocator.Error!void {
        const p = s.find(id) orelse return;
        if (p.closing or bytes.len == 0) return;
        p.heard_at = now;
        try p.in.appendSlice(s.gpa, bytes);
        s.consume(p, now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ProtocolError => try s.close(p, .protocol_error),
            error.WrongTorrent => try s.close(p, .wrong_torrent),
            error.Duplicate => try s.close(p, .duplicate),
        };
    }

    const PeerError = Allocator.Error || error{ ProtocolError, WrongTorrent, Duplicate };

    fn consume(s: *Swarm, p: *Peer, now: Time) PeerError!void {
        var used: usize = 0;
        defer if (!p.closing) {
            const rest = p.in.items[used..];
            std.mem.copyForwards(u8, p.in.items, rest);
            p.in.shrinkRetainingCapacity(rest.len);
        };
        if (!p.shaken) {
            try wire.Handshake.checkStart(p.in.items);
            if (p.in.items.len < wire.handshake_length) return;
            try s.shake(p, try .decode(p.in.items[0..wire.handshake_length]), now);
            used = wire.handshake_length;
        }
        const max = wire.maxMessage(if (s.m) |*m| m.piece_count else limits.max_pieces);
        while (try wire.decode(p.in.items[used..], max)) |d| {
            try s.handle(p, d.message, now);
            if (p.closing) return;
            used += d.len;
        }
        try s.serve(p);
        try s.fill(p, now);
    }

    fn shake(s: *Swarm, p: *Peer, h: wire.Handshake, now: Time) PeerError!void {
        const version = s.versionOf(&h.hash) orelse return error.WrongTorrent;
        if (std.mem.eql(u8, &h.peer_id, &s.options.peer_id)) return error.Duplicate;
        if (p.outgoing and p.asked_v2 and version == .v1) return error.WrongTorrent;
        for (s.peers) |*other| {
            if (other == p or !other.used or other.closing or !other.shaken or !std.mem.eql(u8, &other.peer_id, &h.peer_id)) continue;
            // Two that connect to each other at the same time have to give up the same connection.
            // Later, or from elsewhere, it may be someone who only uses the name.
            const crossed = other.outgoing != p.outgoing and now -| other.connected_at < handshake_timeout and sameHost(other.address, p.address);
            const mine_stays = std.mem.order(u8, &s.options.peer_id, &h.peer_id) == .gt;
            if (!crossed or p.outgoing != mine_stays) return error.Duplicate;
            try s.close(other, .duplicate);
        }
        p.peer_id = h.peer_id;
        p.fast = h.reserved.fast;
        p.extensions = h.reserved.extensions;
        p.dht = h.reserved.dht;
        p.v2 = version == .v2;
        if (!p.sent_handshake) {
            // Offered both, take the newer one.
            if (version == .v1 and h.reserved.v2 and s.v2 != null) p.v2 = true;
            try s.sendHandshake(p, if (p.v2) .v2 else .v1);
        }
        p.shaken = true;
        p.useful_at = now;
        if (s.storage != null) {
            p.have = try .initEmpty(s.gpa, s.m.?.piece_count);
            if (p.fast and s.complete()) {
                try s.send(p, .have_all);
            } else if (p.fast and s.have_count == 0) {
                try s.send(p, .have_none);
            } else if (s.have_count != 0) {
                const bytes = try s.gpa.alloc(u8, @intCast(merkle.parts(s.m.?.piece_count, 8)));
                defer s.gpa.free(bytes);
                @memset(bytes, 0);
                var it = s.have.iterator(.{});
                while (it.next()) |i| bytes[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
                try s.send(p, .{ .bitfield = bytes });
            }
        } else if (p.fast) try s.send(p, .have_none);
        if (p.extensions) try s.sendExtensions(p);
        if (p.dht and s.dhtAllowed()) try s.send(p, .{ .port = s.options.dht_port });
    }

    fn sameHost(a: ?Address, b: ?Address) bool {
        return a != null and b != null and address.eql(address.withPort(a.?, 0), address.withPort(b.?, 0));
    }

    fn sendExtensions(s: *Swarm, p: *Peer) Allocator.Error!void {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        s.writeExtensions(.{ .w = &w }) catch return error.OutOfMemory;
        try s.send(p, .{ .extended = .{ .id = 0, .payload = w.buffered() } });
    }

    fn writeExtensions(s: *Swarm, e: bencode.Encoder) std.Io.Writer.Error!void {
        try e.beginDict();
        try e.string("m");
        try e.beginDict();
        try e.keyInt("ut_metadata", extended_metadata);
        if (s.pexAllowed()) try e.keyInt("ut_pex", extended_pex);
        try e.end();
        if (s.m) |*m| try e.keyInt("metadata_size", @intCast(m.info.len));
        if (s.options.listen_port != 0) try e.keyInt("p", s.options.listen_port);
        try e.keyInt("reqq", max_queue);
        try e.keyString("v", "zig_bittorrent");
        try e.end();
    }

    fn pexAllowed(s: *const Swarm) bool {
        // Until the metadata is here, nobody knows whether the torrent is private.
        return s.options.peer_exchange and s.m != null and !s.private;
    }

    fn dhtAllowed(s: *const Swarm) bool {
        return s.options.dht_port != 0 and s.m != null and !s.private;
    }

    fn handle(s: *Swarm, p: *Peer, message: wire.Message, now: Time) PeerError!void {
        const first = !p.begun;
        switch (message) {
            .keep_alive => return,
            // Some send their extensions before their bitfield.
            .extended => {},
            else => p.begun = true,
        }
        switch (message) {
            .keep_alive, .unknown => {},
            // Once from each peer.
            .port => |n| if (p.dht and n != 0 and s.dhtAllowed()) if (p.address) |a| {
                p.dht = false;
                try s.events.append(s.gpa, .{ .dht_node = address.withPort(a, n) });
            },
            .choke => {
                p.choking_us = true;
                // Without the fast extension everything asked for is off.
                if (!p.answers()) return s.release(p);
                // The rest comes back as rejections, but others can begin now.
                const id = s.idOf(p);
                for (s.active.items) |a| if (a.solo_peer == id) {
                    p.late +|= 1;
                    s.restart(a);
                };
            },
            .unchoke => {
                p.choking_us = false;
                if (p.live == 0) p.useful_at = now;
            },
            .interested => {
                try keepsUp(p);
                if (!p.interested_in_us) p.waits_since = now;
                p.interested_in_us = true;
                try s.fillSlots(now);
            },
            .not_interested => {
                p.interested_in_us = false;
                // Its slot goes to others, and it would count for nothing if it kept it.
                try s.choke(p);
            },
            .have => |piece| {
                if (s.storage == null) {
                    if (s.m) |*m| if (piece >= m.piece_count) return error.ProtocolError;
                    if (p.early_haves.items.len == max_early_haves) return error.ProtocolError;
                    return p.early_haves.append(s.gpa, piece);
                }
                if (piece >= p.have.bit_length) return error.ProtocolError;
                s.learn(p, piece);
                if (!p.interested and !s.have.isSet(piece)) try s.updateInterest(p);
            },
            .bitfield => |b| {
                if (!first) return error.ProtocolError;
                if (s.storage == null) {
                    p.early_bitfield = try s.gpa.dupe(u8, b);
                    return;
                }
                try s.learnBitfield(p, b);
                try s.updateInterest(p);
            },
            .have_all => {
                if (!p.fast or !first) return error.ProtocolError;
                if (s.storage == null) {
                    p.early_all = true;
                    return;
                }
                for (0..p.have.bit_length) |i| s.learn(p, @intCast(i));
                try s.updateInterest(p);
            },
            .have_none => if (!p.fast or !first) return error.ProtocolError,
            .suggest, .allowed_fast => if (!p.fast) return error.ProtocolError,
            .request => |b| try s.requested(p, b),
            .cancel => |b| {
                try keepsUp(p);
                for (p.queue.items, 0..) |q, i| if (q.eql(b)) {
                    _ = p.queue.orderedRemove(i);
                    if (p.answers()) try s.send(p, .{ .reject = b });
                    break;
                };
            },
            .reject => |b| {
                if (!p.answers()) return error.ProtocolError;
                const i = findPending(p, b) orelse return error.ProtocolError;
                // Asking again at once would only be refused again.
                if (!p.pending.items[i].cancelled and !p.choking_us) p.rest_until = now + 1000;
                s.unpend(p, i);
            },
            .piece => |x| try s.received(p, x.piece, x.begin, x.data, now),
            .extended => |x| if (p.extensions) try s.extended(p, x.id, x.payload, now) else return error.ProtocolError,
            .hash_request => |r| {
                if (!p.v2 or p.hash_queue.items.len == max_queue) return error.ProtocolError;
                try p.hash_queue.append(s.gpa, r);
            },
            .hashes => |x| try s.gotHashes(p, x.range, x.hashes, now),
            .hash_reject => |r| {
                const want = p.hash_pending orelse return error.ProtocolError;
                if (!want.eql(&r)) return error.ProtocolError;
                s.unaskHashes(p);
                p.hashes_rest_until = now + hash_rest;
            },
        }
    }

    fn learn(s: *Swarm, p: *Peer, piece: u32) void {
        if (p.have.isSet(piece)) return;
        p.have.set(piece);
        p.have_count += 1;
        s.availability[piece] += 1;
    }

    fn learnBitfield(s: *Swarm, p: *Peer, b: []const u8) (Allocator.Error || error{ProtocolError})!void {
        const n = s.m.?.piece_count;
        if (b.len != merkle.parts(n, 8)) return error.ProtocolError;
        const spare: u3 = @intCast(b.len * 8 - n);
        if (@as(u8, @truncate(b[b.len - 1] & (@as(u16, 1) << spare) - 1)) != 0) return error.ProtocolError;
        for (0..n) |i| if (b[i / 8] & @as(u8, 0x80) >> @intCast(i % 8) != 0) s.learn(p, @intCast(i));
    }

    fn adoptEarly(s: *Swarm, p: *Peer) (Allocator.Error || error{ProtocolError})!void {
        p.have = try .initEmpty(s.gpa, s.m.?.piece_count);
        if (p.early_all) for (0..p.have.bit_length) |i| s.learn(p, @intCast(i));
        if (p.early_bitfield.len != 0) {
            try s.learnBitfield(p, p.early_bitfield);
            s.gpa.free(p.early_bitfield);
            p.early_bitfield = &.{};
        }
        for (p.early_haves.items) |piece| {
            if (piece >= p.have.bit_length) return error.ProtocolError;
            s.learn(p, piece);
        }
        p.early_haves.clearAndFree(s.gpa);
    }

    // ---- fetching ----

    fn wants(s: *const Swarm, p: *const Peer) bool {
        if (s.storage == null or p.have.bit_length == 0 or s.complete()) return false;
        if (p.have_count == p.have.bit_length) return true;
        const n = (p.have.bit_length + @bitSizeOf(Bits.MaskInt) - 1) / @bitSizeOf(Bits.MaskInt);
        for (p.have.masks[0..n], s.have.masks[0..n]) |theirs, ours| if (theirs & ~ours != 0) return true;
        return false;
    }

    fn updateInterest(s: *Swarm, p: *Peer) Allocator.Error!void {
        const want = s.wants(p);
        if (want == p.interested) return;
        p.interested = want;
        try s.send(p, if (want) .interested else .not_interested);
    }

    fn findPending(p: *const Peer, b: wire.Block) ?usize {
        for (p.pending.items, 0..) |q, i| if (q.block.eql(b)) return i;
        return null;
    }

    fn findActive(s: *const Swarm, piece: u32) ?*Active {
        if (!s.in_progress.isSet(piece)) return null;
        for (s.active.items) |a| if (a.piece == piece) return a;
        unreachable;
    }

    /// One request less, whatever became of it.
    fn unpend(s: *Swarm, p: *Peer, i: usize) void {
        const q = p.pending.orderedRemove(i);
        if (!q.cancelled) s.unrequest(p, q.block);
    }

    fn unrequest(s: *Swarm, p: *Peer, b: wire.Block) void {
        p.live -= 1;
        const a = s.findActive(b.piece) orelse return;
        const n = &a.blocks[b.begin / block_length];
        if (n.* == Active.received_mark or n.* == 0) return;
        n.* -= 1;
        if (n.* == 0) a.open += 1;
    }

    /// Open everything this peer was asked for to others.
    fn release(s: *Swarm, p: *Peer) void {
        for (p.pending.items) |*q| if (!q.cancelled) {
            s.unrequest(p, q.block);
            q.cancelled = true;
        };
        if (!p.answers() or p.closing) p.pending.clearRetainingCapacity();
        const id = s.idOf(p);
        for (s.active.items) |a| if (a.solo_peer == id) {
            p.late +|= 1;
            s.restart(a);
        };
        s.unaskHashes(p);
    }

    /// A piece that one peer was to deliver whole has to begin again with another.
    fn restart(s: *Swarm, a: *Active) void {
        a.solo_peer = null;
        a.received = 0;
        for (a.blocks, 0..) |*b, i| if (b.* == Active.received_mark) {
            b.* = 0;
            a.open += 1;
            s.wasted += a.blockLength(i);
        };
    }

    fn pipeline(p: *const Peer) u32 {
        if (p.snubbed) return 1;
        // Three seconds' worth.
        const wanted = min_pipeline + p.rate * 3 / block_length;
        return @intCast(@min(wanted, max_pipeline, @max(p.reqq, 1)));
    }

    fn fillAll(s: *Swarm, now: Time) Allocator.Error!void {
        for (s.peers) |*p| if (p.used) try s.fill(p, now);
    }

    /// Ask a peer for as much as it should be working on.
    fn fill(s: *Swarm, p: *Peer, now: Time) Allocator.Error!void {
        if (p.closing or !p.shaken or s.failed) return;
        if (s.m == null) return s.askMetadata(p, now);
        if (s.storage == null or s.complete()) return;
        try s.askHashes(p, now);
        if (p.choking_us or !p.interested or now < p.rest_until) return;
        const most = pipeline(p);
        // Cancelled requests are answered too; they take room at the other side.
        if (p.pending.items.len >= max_pipeline * 2) return;
        while (p.live < most) {
            const b = try s.pick(p, now) orelse break;
            if (p.live == 0) p.useful_at = now;
            try p.pending.append(s.gpa, .{ .block = b });
            p.live += 1;
            try s.send(p, .{ .request = b });
        }
    }

    /// The next block to ask `p` for, counted as requested.
    fn pick(s: *Swarm, p: *Peer, now: Time) Allocator.Error!?wire.Block {
        const id = s.idOf(p);
        for (s.active.items) |a| {
            if (a.open == 0 or !p.have.isSet(a.piece) or !mayAsk(a, id)) continue;
            if (a.solo and a.solo_peer == null and !s.isFirstChoice(p, a.piece, now)) continue;
            for (a.blocks, 0..) |*n, i| if (n.* == 0) return take(a, i, id, now);
        }
        while (try s.beginPiece(p, now)) |a| if (!a.solo or s.isFirstChoice(p, a.piece, now)) return take(a, 0, id, now);
        // The end: what others are slow with is asked for again.
        if (s.have_count + s.active.items.len != s.m.?.piece_count) return null;
        const first = s.random.uintLessThan(usize, @max(s.active.items.len, 1));
        for (0..s.active.items.len) |k| {
            const a = s.active.items[(first + k) % s.active.items.len];
            if (a.solo or !p.have.isSet(a.piece)) continue;
            for (a.blocks, 0..) |*n, i| {
                if (n.* == Active.received_mark) continue;
                // Of three, unless those three are all slow.
                if (n.* >= @as(u8, if (now -| a.begun_at > request_timeout) max_asked else 3)) continue;
                const b: wire.Block = .{ .piece = a.piece, .begin = @intCast(i * block_length), .length = a.blockLength(i) };
                if (findPending(p, b) != null) continue;
                return take(a, i, id, now);
            }
        }
        return null;
    }

    /// Whether nobody is a better choice to deliver a whole piece: first those that were not late
    /// before, then those that have sent most. A new connection comes last.
    fn isFirstChoice(s: *Swarm, p: *Peer, piece: u32, now: Time) bool {
        for (s.peers) |*q| {
            if (q == p or !couldDeliver(q, piece, now)) continue;
            if (p.snubbed) return false;
            if (q.late != p.late) {
                if (q.late < p.late) return false;
            } else if (q.downloaded != p.downloaded) {
                if (q.downloaded > p.downloaded) return false;
            } else if (@intFromPtr(q) < @intFromPtr(p)) return false;
        }
        return true;
    }

    fn couldDeliver(q: *const Peer, piece: u32, now: Time) bool {
        return q.used and q.shaken and !q.closing and !q.choking_us and !q.snubbed and q.interested and
            now >= q.rest_until and q.pending.items.len < max_pipeline * 2 and q.have.isSet(piece);
    }

    /// Longer with each try, for pieces that take everyone long.
    fn patience(tries: u6) Time {
        return @as(Time, request_timeout) << @min(tries, 10);
    }

    /// Take a piece from the one that is to deliver it alone and takes too long, if there is another.
    fn hurrySolo(s: *Swarm, now: Time) Allocator.Error!void {
        for (s.active.items) |a| {
            const id = a.solo_peer orelse continue;
            if (now -| a.solo_at <= patience(a.solo_tries)) continue;
            const p = s.find(id) orelse continue;
            for (s.peers) |*q| {
                if (q != p and couldDeliver(q, a.piece, now)) break;
            } else continue;
            p.late +|= 1;
            a.solo_tries +|= 1;
            var i: usize = 0;
            while (i < p.pending.items.len) {
                const x = &p.pending.items[i];
                if (x.cancelled or x.block.piece != a.piece) {
                    i += 1;
                    continue;
                }
                const b = x.block;
                s.unrequest(p, b);
                if (p.answers()) {
                    x.cancelled = true;
                    i += 1;
                } else _ = p.pending.orderedRemove(i);
                try s.send(p, .{ .cancel = b });
            }
            s.restart(a);
        }
    }

    fn mayAsk(a: *const Active, id: PeerId) bool {
        return !a.solo or a.solo_peer == null or a.solo_peer == id;
    }

    fn take(a: *Active, i: usize, id: PeerId, now: Time) wire.Block {
        if (a.solo and a.solo_peer == null) {
            a.solo_peer = id;
            a.solo_at = now;
        }
        if (a.blocks[i] == 0) a.open -= 1;
        a.blocks[i] += 1;
        return .{ .piece = a.piece, .begin = @intCast(i * block_length), .length = a.blockLength(i) };
    }

    /// Start on the rarest piece that `p` has.
    fn beginPiece(s: *Swarm, p: *Peer, now: Time) Allocator.Error!?*Active {
        const m = &s.m.?;
        const most = @max(2, s.options.piece_memory / m.piece_length);
        const piece = s.rarest(p) orelse return null;
        if (s.active.items.len >= most and !s.dropIdle()) return null;
        const length = m.pieceLength(piece);
        const blocks: usize = @intCast(merkle.parts(length, block_length));
        const a = try s.gpa.create(Active);
        errdefer s.gpa.destroy(a);
        const room = s.spare.pop() orelse try s.gpa.alloc(u8, m.piece_length);
        errdefer s.gpa.free(room);
        const states = try s.gpa.alloc(u8, blocks);
        errdefer s.gpa.free(states);
        @memset(states, 0);
        const from = try s.gpa.alloc(PeerId, blocks);
        errdefer s.gpa.free(from);
        a.* = .{ .piece = piece, .data = room[0..length], .room = room, .blocks = states, .open = @intCast(blocks), .from = from, .solo = s.suspect.isSet(piece), .begun_at = now };
        try s.active.append(s.gpa, a);
        s.in_progress.set(piece);
        return a;
    }

    fn rarest(s: *Swarm, p: *const Peer) ?u32 {
        const size = @bitSizeOf(Bits.MaskInt);
        const words = (p.have.bit_length + size - 1) / size;
        const first = s.random.uintLessThan(usize, words);
        var best: ?u32 = null;
        var least: u32 = std.math.maxInt(u32);
        var ties: u32 = 0;
        var seen: usize = 0;
        for (0..words) |k| {
            const w = (first + k) % words;
            var bits = p.have.masks[w] & ~s.have.masks[w] & ~s.in_progress.masks[w];
            if (s.missing != 0) bits &= s.known.masks[w];
            while (bits != 0) : (bits &= bits - 1) {
                const piece: u32 = @intCast(w * size + @ctz(bits));
                seen += 1;
                const n = s.availability[piece];
                if (n > least) continue;
                ties = if (n < least) 1 else ties + 1;
                least = n;
                // One of the rarest, each as likely as the others.
                if (s.random.uintLessThan(u32, ties) == 0) best = piece;
            }
            // Among this many the choice is good enough.
            if (seen > 4096) break;
        }
        return best;
    }

    /// Give up the least advanced piece that nobody is working on.
    fn dropIdle(s: *Swarm) bool {
        var worst: ?usize = null;
        for (s.active.items, 0..) |a, i| {
            for (a.blocks) |b| {
                if (b != 0 and b != Active.received_mark) break;
            } else if (worst == null or a.received < s.active.items[worst.?].received) worst = i;
        }
        const i = worst orelse return false;
        s.endActive(s.active.items[i]);
        return true;
    }

    fn endActive(s: *Swarm, a: *Active) void {
        const i = std.mem.indexOfScalar(*Active, s.active.items, a).?;
        _ = s.active.swapRemove(i);
        s.in_progress.unset(a.piece);
        s.freeActive(a);
    }

    fn freeActive(s: *Swarm, a: *Active) void {
        if (s.spare.items.len < max_spare) {
            s.spare.append(s.gpa, a.room) catch s.gpa.free(a.room);
        } else s.gpa.free(a.room);
        s.gpa.free(a.blocks);
        s.gpa.free(a.from);
        s.gpa.destroy(a);
    }

    fn received(s: *Swarm, p: *Peer, piece: u32, begin: u32, data: []const u8, now: Time) PeerError!void {
        const b: wire.Block = .{ .piece = piece, .begin = begin, .length = @intCast(data.len) };
        p.window += data.len;
        const i = findPending(p, b) orelse {
            s.wasted += data.len;
            // Without the fast extension a block can cross a choke or a cancel.
            p.unasked += 1;
            if (p.answers() or p.unasked > max_pipeline) return error.ProtocolError;
            return;
        };
        const cancelled = p.pending.items[i].cancelled;
        s.unpend(p, i);
        p.useful_at = now;
        p.snubbed = false;
        const a = if (s.storage != null) s.findActive(piece) else null;
        const block = begin / block_length;
        // Something else may have finished it, or begun it again for one peer alone.
        if (a == null or a.?.blocks[block] == Active.received_mark or !mayAsk(a.?, s.idOf(p)) or (a.?.solo and cancelled)) {
            s.wasted += data.len;
            return;
        }
        p.downloaded += data.len;
        s.downloaded += data.len;
        const active = a.?;
        @memcpy(active.data[begin..][0..data.len], data);
        const others = active.blocks[block] != 0;
        if (!others) active.open -= 1;
        active.blocks[block] = Active.received_mark;
        active.from[block] = s.idOf(p);
        active.received += 1;
        if (others) try s.cancelOthers(b);
        if (active.received == active.blocks.len) try s.finish(active, now);
    }

    fn cancelOthers(s: *Swarm, b: wire.Block) Allocator.Error!void {
        for (s.peers) |*o| {
            if (!o.used or o.closing) continue;
            const i = findPending(o, b) orelse continue;
            if (o.pending.items[i].cancelled) continue;
            o.live -= 1;
            if (o.answers()) o.pending.items[i].cancelled = true else _ = o.pending.orderedRemove(i);
            try s.send(o, .{ .cancel = b });
        }
    }

    fn finish(s: *Swarm, a: *Active, now: Time) PeerError!void {
        const piece = a.piece;
        if (s.m.?.check(piece, a.data) != .good) {
            s.downloaded -= a.data.len;
            s.wasted += a.data.len;
            const culprit = for (a.from) |f| {
                if (f != a.from[0]) break null;
            } else a.from[0];
            s.endActive(a);
            // With several there is no telling who it was; next time one delivers it all.
            s.suspect.set(piece);
            if (culprit) |id| if (s.find(id)) |p| try s.close(p, .bad_data);
            return s.fillAll(now);
        }
        const st = s.storage.?;
        st.writeFn(st.ctx, piece, a.data) catch {
            s.endActive(a);
            return s.fail(.storage);
        };
        s.endActive(a);
        s.have.set(piece);
        s.have_count += 1;
        try s.events.append(s.gpa, .{ .piece = piece });
        for (s.peers) |*p| {
            if (!p.used or p.closing or !p.shaken) continue;
            try s.send(p, .{ .have = piece });
            if (p.interested) try s.updateInterest(p);
        }
        if (s.complete()) try s.events.append(s.gpa, .complete);
    }

    // ---- serving ----

    fn requested(s: *Swarm, p: *Peer, b: wire.Block) PeerError!void {
        const m = &(s.m orelse return error.ProtocolError);
        if (s.storage == null) return s.refuse(p, b);
        if (b.piece >= m.piece_count) return error.ProtocolError;
        // Version 1 peers may ask for padding too.
        const length = if (m.v1 != null) m.pieceLengthV1(b.piece) else m.pieceLength(b.piece);
        if (b.begin >= length or b.length > length - b.begin) return error.ProtocolError;
        if (p.choked or !s.have.isSet(b.piece) or s.failed) return s.refuse(p, b);
        if (p.queue.items.len == max_queue) return error.ProtocolError;
        try p.queue.append(s.gpa, b);
    }

    /// A peer that keeps asking for answers and reads none would fill the memory.
    fn keepsUp(p: *const Peer) error{ProtocolError}!void {
        if (waiting(p) > output_mark * 2) return error.ProtocolError;
    }

    fn refuse(s: *Swarm, p: *Peer, b: wire.Block) PeerError!void {
        try keepsUp(p);
        if (p.answers()) try s.send(p, .{ .reject = b });
    }

    /// Answer what was asked, as long as the peer takes it.
    fn serve(s: *Swarm, p: *Peer) Allocator.Error!void {
        if (p.closing or s.storage == null) return;
        var done: usize = 0;
        while (done < p.hash_queue.items.len and waiting(p) < output_mark) : (done += 1) try s.serveHashes(p, p.hash_queue.items[done]);
        p.hash_queue.replaceRangeAssumeCapacity(0, done, &.{});
        done = 0;
        while (done < p.queue.items.len and waiting(p) < output_mark) : (done += 1) {
            const b = p.queue.items[done];
            const data = s.scratch[0..b.length];
            const st = s.storage.?;
            st.readFn(st.ctx, b.piece, b.begin, data) catch {
                try s.fail(.storage);
                if (p.answers()) try s.send(p, .{ .reject = b });
                continue;
            };
            try s.send(p, .{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data } });
            p.uploaded += b.length;
            p.window_up += b.length;
            s.uploaded += b.length;
        }
        p.queue.replaceRangeAssumeCapacity(0, done, &.{});
    }

    fn choke(s: *Swarm, p: *Peer) Allocator.Error!void {
        if (p.choked) return;
        p.choked = true;
        try s.send(p, .choke);
        if (p.answers()) for (p.queue.items) |b| try s.send(p, .{ .reject = b });
        p.queue.clearRetainingCapacity();
    }

    fn unchoke(s: *Swarm, p: *Peer) Allocator.Error!void {
        if (!p.choked) return;
        p.choked = false;
        try s.send(p, .unchoke);
    }

    /// While there is room nobody waits for the next round. A slot goes to whose host has the
    /// fewest: else one that connects again and again would have them all.
    fn fillSlots(s: *Swarm, now: Time) Allocator.Error!void {
        while (true) {
            var busy: usize = 0;
            var best: ?*Peer = null;
            var best_rank: [3]u64 = undefined;
            for (s.peers) |*p| {
                if (!p.used or p.closing or !p.interested_in_us) continue;
                if (!p.choked) {
                    busy += 1;
                    if (busy >= s.options.upload_slots) return;
                    continue;
                }
                if (p.stalled(now)) continue;
                var own: u64 = 0;
                if (p.address) |a| for (s.peers) |*o| {
                    if (!o.used or o.closing or o.choked) continue;
                    own += @intFromBool(address.sameParty(a, o.address orelse continue));
                };
                const rank: [3]u64 = .{ own, p.stalls, p.waits_since };
                if (best == null or std.mem.order(u64, &rank, &best_rank) == .lt) {
                    best = p;
                    best_rank = rank;
                }
            }
            if (s.options.upload_slots == 0) return;
            try s.unchoke(best orelse return);
        }
    }

    /// Those who do not read lose their slots.
    fn chokeStalled(s: *Swarm, now: Time) Allocator.Error!void {
        for (s.peers) |*p| {
            if (!p.used) continue;
            if (waiting(p) == 0) p.still_since = null else if (p.moved or p.still_since == null) p.still_since = now;
            p.moved = false;
            if (p.closing or p.choked or !p.stalled(now)) continue;
            try s.choke(p);
            p.stalls +|= 1;
            p.waits_since = now;
        }
    }

    fn round(s: *Swarm, now: Time) Allocator.Error!void {
        const slots = @max(s.options.upload_slots, 1);
        if (now - s.optimistic_at >= optimistic_interval or s.optimistic == null) {
            s.optimistic_at = now;
            // Someone whose turn would not come by its rate.
            var n: u32 = 0;
            s.optimistic = null;
            for (s.peers) |*p| {
                if (!p.used or p.closing or !p.choked or !p.interested_in_us or p.stalled(now)) continue;
                n += 1;
                if (s.random.uintLessThan(u32, n) == 0) s.optimistic = s.idOf(p);
            }
        }
        const seeding = s.complete();
        for (s.peers) |*p| {
            if (!p.used or p.closing or !p.shaken) continue;
            p.leaf_work = 0;
            var better: u32 = 0;
            const mine = if (seeding) p.rate_up else p.rate;
            for (s.peers) |*o| {
                if (o == p or !o.used or o.closing or !o.interested_in_us or o.stalled(now)) continue;
                const theirs = if (seeding) o.rate_up else o.rate;
                better += @intFromBool(theirs > mine or (theirs == mine and @intFromPtr(o) < @intFromPtr(p)));
            }
            const chosen = p.interested_in_us and !p.stalled(now) and (better < slots - @intFromBool(s.optimistic != null and slots > 1) or s.optimistic == s.idOf(p));
            if (chosen) try s.unchoke(p) else if (p.interested_in_us) {
                if (!p.choked) p.waits_since = now;
                try s.choke(p);
            }
        }
    }

    // ---- extensions ----

    fn extended(s: *Swarm, p: *Peer, id: u8, payload: []const u8, now: Time) PeerError!void {
        var buffer: [32 << 10]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const parsed = bencode.parsePrefix(fixed.allocator(), payload, .{ .max_depth = 8, .max_values = 512 }) catch return error.ProtocolError;
        if (parsed.value != .dict) return error.ProtocolError;
        const d = parsed.value.dict;
        const rest = payload[parsed.len..];
        switch (id) {
            0 => {
                if (d.getDict("m")) |m| {
                    if (m.getInt("ut_metadata")) |n| p.remote_metadata = std.math.cast(u8, n) orelse return error.ProtocolError;
                    if (m.getInt("ut_pex")) |n| p.remote_pex = std.math.cast(u8, n) orelse return error.ProtocolError;
                }
                if (d.getInt("metadata_size")) |n| p.metadata_size = std.math.cast(u32, n) orelse 0;
                if (d.getInt("reqq")) |n| if (n > 0) {
                    p.reqq = @intCast(@min(n, max_pipeline));
                };
                if (d.getInt("p")) |n| if (std.math.cast(u16, n)) |port| if (port != 0) if (p.address) |a| {
                    if (!p.outgoing) p.listening = address.withPort(a, port);
                };
            },
            extended_metadata => try s.gotMetadata(p, d, rest, now),
            extended_pex => {
                if (!s.pexAllowed()) return;
                // Once a minute, and a little grace.
                if (p.pex_heard_at) |t| if (now - t < pex_interval / 2) return error.ProtocolError;
                p.pex_heard_at = now;
                try s.gotPeers(p.address, d.getString("added") orelse "", address.v4_length);
                try s.gotPeers(p.address, d.getString("added6") orelse "", address.v6_length);
            },
            else => {},
        }
    }

    fn gotPeers(s: *Swarm, from: ?Address, bytes: []const u8, comptime size: usize) PeerError!void {
        if (bytes.len % size != 0) return error.ProtocolError;
        for (0..@min(bytes.len / size, max_pex)) |i| {
            const b = bytes[i * size ..][0..size];
            const a = if (size == address.v4_length) address.fromV4(b) else address.fromV6(b);
            const may = if (from) |f| dht.mayName(f, a) else !dht.isLocal(a);
            if (may and address.plausible(a)) try s.events.append(s.gpa, .{ .found = a });
        }
    }

    fn tellPeers(s: *Swarm, p: *Peer, now: Time) Allocator.Error!void {
        p.pex_at = now;
        var current: std.ArrayList(Address) = .empty;
        defer current.deinit(s.gpa);
        for (s.peers) |*o| {
            if (o == p or !o.used or o.closing or !o.shaken) continue;
            const a = o.listening orelse continue;
            if (address.plausible(a) and !contains(current.items, a)) try current.append(s.gpa, a);
        }
        var lists: [4]std.ArrayList(u8) = @splat(.empty);
        defer for (&lists) |*l| l.deinit(s.gpa);
        var changes: usize = 0;
        var i: usize = 0;
        while (i < p.pex_told.items.len and changes < max_pex) {
            const a = p.pex_told.items[i];
            if (contains(current.items, a)) {
                i += 1;
                continue;
            }
            _ = p.pex_told.swapRemove(i);
            try s.addCompact(&lists[if (a == .ip4) 2 else 3], a);
            changes += 1;
        }
        var added: usize = 0;
        for (current.items) |a| {
            if (added == max_pex) break;
            if (contains(p.pex_told.items, a)) continue;
            try p.pex_told.append(s.gpa, a);
            try s.addCompact(&lists[if (a == .ip4) 0 else 1], a);
            added += 1;
        }
        if (added + changes == 0) return;
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        writePex(.{ .w = &w.writer }, &lists) catch return error.OutOfMemory;
        try s.send(p, .{ .extended = .{ .id = p.remote_pex, .payload = w.written() } });
    }

    fn writePex(e: bencode.Encoder, lists: *const [4]std.ArrayList(u8)) std.Io.Writer.Error!void {
        try e.beginDict();
        for ([_][]const u8{ "added", "added6", "dropped", "dropped6" }, lists) |key, l| {
            if (l.items.len != 0) try e.keyString(key, l.items);
        }
        try e.end();
    }

    fn addCompact(s: *Swarm, list: *std.ArrayList(u8), a: Address) Allocator.Error!void {
        var b: [address.v6_length]u8 = undefined;
        try list.appendSlice(s.gpa, address.compact(a, &b));
    }

    fn contains(list: []const Address, a: Address) bool {
        for (list) |x| if (address.eql(x, a)) return true;
        return false;
    }

    // ---- metadata (BEP 9) ----

    fn metadataMessage(s: *Swarm, p: *Peer, kind: i64, piece: u32, data: []const u8) Allocator.Error!void {
        const total: ?usize = if (kind == 1) s.m.?.info.len else null;
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        writeMetadata(.{ .w = &w.writer }, kind, piece, total, data) catch return error.OutOfMemory;
        try s.send(p, .{ .extended = .{ .id = p.remote_metadata, .payload = w.written() } });
    }

    fn writeMetadata(e: bencode.Encoder, kind: i64, piece: u32, total: ?usize, data: []const u8) std.Io.Writer.Error!void {
        try e.beginDict();
        try e.keyInt("msg_type", kind);
        try e.keyInt("piece", piece);
        if (total) |n| try e.keyInt("total_size", @intCast(n));
        try e.end();
        try e.w.writeAll(data);
    }

    fn askMetadata(s: *Swarm, p: *Peer, now: Time) Allocator.Error!void {
        const id = s.idOf(p);
        if (s.metadata == null) {
            // One peer at a time: if the hash is wrong it is clear whose fault it is.
            if (!s.offersMetadata(p)) return;
            for (s.peers) |*q| if (s.offersMetadata(q) and q.metadata_turn < p.metadata_turn) return;
            const bytes = try s.gpa.alloc(u8, p.metadata_size);
            errdefer s.gpa.free(bytes);
            const count: usize = @intCast(merkle.parts(bytes.len, metadata_block));
            const have: Bits = try .initEmpty(s.gpa, count);
            s.metadata = .{ .bytes = bytes, .peer = id, .have = have, .begun_at = now, .progress_at = now };
        }
        const md = &s.metadata.?;
        if (md.peer != id) return;
        while (md.next_ask < md.have.bit_length and md.next_ask < md.received + 8) : (md.next_ask += 1) try s.metadataMessage(p, 0, md.next_ask, "");
    }

    fn offersMetadata(s: *const Swarm, p: *const Peer) bool {
        return p.used and p.shaken and !p.closing and p.remote_metadata != 0 and p.metadata_size != 0 and p.metadata_size <= s.options.max_metadata;
    }

    /// Ask another peer for the metadata if this one sends nothing, or takes long as a whole.
    fn hurryMetadata(s: *Swarm, now: Time) void {
        const md = &(s.metadata orelse return);
        const p = s.find(md.peer) orelse return;
        if (now -| md.progress_at <= request_timeout) {
            if (now -| md.begun_at <= patience(p.metadata_tries)) return;
            for (s.peers) |*q| {
                if (q != p and s.offersMetadata(q)) break;
            } else return;
        }
        p.metadata_turn = now;
        p.metadata_tries +|= 1;
        s.dropMetadata();
    }

    fn dropMetadata(s: *Swarm) void {
        if (s.metadata) |*md| {
            s.gpa.free(md.bytes);
            md.have.deinit(s.gpa);
        }
        s.metadata = null;
    }

    fn gotMetadata(s: *Swarm, p: *Peer, d: bencode.Dict, rest: []const u8, now: Time) PeerError!void {
        const kind = d.getInt("msg_type") orelse return error.ProtocolError;
        const piece = std.math.cast(u32, d.getInt("piece") orelse return error.ProtocolError) orelse return error.ProtocolError;
        switch (kind) {
            0 => {
                if (p.remote_metadata == 0) return;
                if (waiting(p) > output_mark * 2) return error.ProtocolError;
                const m = &(s.m orelse return s.metadataMessage(p, 2, piece, ""));
                const count: usize = @intCast(merkle.parts(m.info.len, metadata_block));
                // Everything twice is enough for anyone.
                if (piece >= count or p.metadata_served >= 2 * count or waiting(p) > output_mark) return s.metadataMessage(p, 2, piece, "");
                p.metadata_served += 1;
                const from = @as(usize, piece) * metadata_block;
                try s.metadataMessage(p, 1, piece, m.info[from..@min(from + metadata_block, m.info.len)]);
            },
            1 => {
                const md = &(s.metadata orelse return);
                if (md.peer != s.idOf(p)) return;
                if (piece >= md.next_ask) return error.ProtocolError;
                const from = @as(usize, piece) * metadata_block;
                if (rest.len != @min(metadata_block, md.bytes.len - from)) return error.ProtocolError;
                if (md.have.isSet(piece)) return;
                @memcpy(md.bytes[from..][0..rest.len], rest);
                md.have.set(piece);
                md.received += 1;
                md.progress_at = now;
                if (md.received == md.have.bit_length) try s.finishMetadata(p, now);
            },
            2 => {
                const md = &(s.metadata orelse return);
                if (md.peer != s.idOf(p)) return;
                p.remote_metadata = 0;
                s.dropMetadata();
                try s.fillAll(now);
            },
            else => {},
        }
    }

    fn finishMetadata(s: *Swarm, p: *Peer, now: Time) PeerError!void {
        const a = s.arena.allocator();
        const bytes = try a.dupe(u8, s.metadata.?.bytes);
        s.dropMetadata();
        var h1: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(bytes, &h1, .{});
        var h2: merkle.Hash = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h2, .{});
        const right = (if (s.v1) |*h| std.mem.eql(u8, h, &h1) else true) and (if (s.v2) |*h| std.mem.eql(u8, h, &h2) else true);
        if (!right) {
            _ = s.arena.reset(.free_all);
            try s.close(p, .bad_data);
            return s.fillAll(now);
        }
        const m = metainfo.parseInfo(a, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // The right bytes, but no torrent this program can handle, from whoever they come.
            else => return s.fail(.metadata),
        };
        s.m = m;
        s.v1 = m.v1;
        s.v2 = m.v2;
        s.private = m.private;
        try s.events.append(s.gpa, .metadata);
        for (s.peers) |*o| {
            if (!o.used or !o.shaken or o.closing) continue;
            if (o.outgoing and !o.v2 and !s.m.?.layersCompleteCached()) {
                try s.close(o, .upgrade);
            } else if (o.extensions) try s.sendExtensions(o);
        }
    }

    // ---- hashes (BEP 52) ----

    /// Hashes in one request for this file's piece layer.
    fn chunkLength(layer_length: u64) u32 {
        const whole = @as(u64, 1) << @intCast(merkle.layersAbove(layer_length));
        return @intCast(@min(wire.max_hashes, whole));
    }

    fn askHashes(s: *Swarm, p: *Peer, now: Time) Allocator.Error!void {
        const m = &s.m.?;
        if (!p.v2 or p.hash_pending != null or now < p.hashes_rest_until or s.missing == 0 or p.have_count == 0) return;
        const base = m.pieceLayer();
        while (s.first_missing < m.files.len and !lacksLayer(m, &m.files[s.first_missing])) s.first_missing += 1;
        for (m.files[s.first_missing..], s.fetches[s.first_missing..]) |*f, *slot| {
            if (!lacksLayer(m, f)) continue;
            const n = merkle.layerLength(f.length, base);
            const chunk = chunkLength(n);
            if (slot.* == null) {
                const count: usize = @intCast(merkle.parts(n, chunk));
                const hashes = try s.gpa.alloc(u8, @intCast(n * 32));
                errdefer s.gpa.free(hashes);
                var chunks: Bits = try .initEmpty(s.gpa, count);
                errdefer chunks.deinit(s.gpa);
                const asked: Bits = try .initEmpty(s.gpa, count);
                slot.* = .{ .hashes = hashes, .chunks = chunks, .asked = asked };
            }
            const fetch = &slot.*.?;
            for (0..fetch.chunks.bit_length) |i| {
                if (fetch.chunks.isSet(i) or fetch.asked.isSet(i)) continue;
                // It has to have a piece of the range to have the hashes for sure.
                const first: usize = @intCast(f.offset / m.piece_length + i * chunk);
                const last = @min(first + chunk, first - i * chunk + @as(usize, @intCast(n)));
                const has = for (first..last) |piece| {
                    if (p.have.isSet(piece)) break true;
                } else false;
                if (!has) continue;
                const r: wire.HashRange = .{
                    .root = f.root.?,
                    .base = @intCast(base),
                    .index = @intCast(i * chunk),
                    .length = chunk,
                    .proof_layers = @intCast(merkle.layersAbove(n) - 1),
                };
                fetch.asked.set(i);
                p.hash_pending = r;
                p.hash_pending_at = now;
                return s.send(p, .{ .hash_request = r });
            }
        }
        // Looking through all files again for each of its messages would cost too much.
        p.hashes_rest_until = now + 1000;
    }

    fn lacksLayer(m: *const Metainfo, f: *const metainfo.File) bool {
        return f.root != null and f.length > m.piece_length and f.layer.len == 0;
    }

    fn unaskHashes(s: *Swarm, p: *Peer) void {
        const r = p.hash_pending orelse return;
        p.hash_pending = null;
        if (s.fetches.len == 0) return;
        for (s.withRoot(&r.root)) |i| if (s.fetches[i]) |*x| x.asked.unset(r.index / r.length);
    }

    fn freeFetch(s: *Swarm, x: *LayerFetch) void {
        s.gpa.free(x.hashes);
        x.chunks.deinit(s.gpa);
        x.asked.deinit(s.gpa);
    }

    fn gotHashes(s: *Swarm, p: *Peer, r: wire.HashRange, hashes: []const u8, now: Time) PeerError!void {
        const want = p.hash_pending orelse return error.ProtocolError;
        if (!want.eql(&r)) return error.ProtocolError;
        s.unaskHashes(p);
        const own = hashes[0 .. r.length * 32];
        const top = merkle.rootOfLayer(own, r.base);
        if (!merkle.proves(top, r.index / r.length, hashes[own.len..], &r.root)) return s.close(p, .bad_data);
        const m = &s.m.?;
        const same = s.withRoot(&r.root);
        for (same) |file| {
            const x = &(s.fetches[file] orelse continue);
            const from = r.index * 32;
            if (from >= x.hashes.len) return error.ProtocolError;
            const n = @min(own.len, x.hashes.len - from);
            @memcpy(x.hashes[from..][0..n], own[0..n]);
            x.chunks.set(r.index / r.length);
            if (x.chunks.count() != x.chunks.bit_length) continue;
            const layer = try s.arena.allocator().dupe(u8, x.hashes);
            m.setLayerOf(same, layer) catch return error.ProtocolError;
            // Identical files share the layer, and their requests end with it.
            for (same) |i| {
                const f = &m.files[i];
                if (f.length <= m.piece_length) continue;
                s.missing -= 1;
                s.known.setRangeValue(piecesOf(m, f), true);
                if (s.fetches[i]) |*y| s.freeFetch(y);
                s.fetches[i] = null;
            }
            break;
        }
        try s.fillAll(now);
    }

    fn serveHashes(s: *Swarm, p: *Peer, r: wire.HashRange) Allocator.Error!void {
        const out = s.collectHashes(p, &r) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return s.send(p, .{ .hash_reject = r }),
        };
        defer s.gpa.free(out);
        try s.send(p, .{ .hashes = .{ .range = r, .hashes = out } });
    }

    fn collectHashes(s: *Swarm, p: *Peer, r: *const wire.HashRange) (Allocator.Error || error{Refused})![]u8 {
        const m = &s.m.?;
        const same = s.withRoot(&r.root);
        if (same.len == 0) return error.Refused;
        const file = same[0];
        const f = &m.files[file];
        const piece_layer = m.pieceLayer();
        const height = merkle.layersAbove(merkle.blockCount(f.length));
        const range_layers = @ctz(r.length);
        if (r.base + range_layers > height) return error.Refused;
        const width = @as(u64, 1) << @intCast(height - r.base);
        if (r.index >= width) return error.Refused;
        // More layers than there are, the root's own among them.
        if (r.base + r.proof_layers >= height) return error.Refused;
        const count = r.length + r.uncles();
        const out = try s.gpa.alloc(u8, @as(usize, count) * 32);
        errdefer s.gpa.free(out);

        if (r.base == piece_layer and f.length > m.piece_length) {
            const tree = try s.treeOf(file) orelse return error.Refused;
            for (0..r.length) |i| out[i * 32 ..][0..32].* = tree.node(0, r.index + i);
            uncles(tree, out[r.length * 32 ..], range_layers, r.index >> @intCast(range_layers));
            return out;
        }
        if (r.base != 0) return error.Refused;
        // Leaves are not kept. Making them costs reading the blocks, so only for whom it is served.
        if (p.choked) return error.Refused;
        const top: usize = @min(height, piece_layer);
        const first_piece: u32 = @intCast(f.offset / m.piece_length);
        const per_piece = m.piece_length / block_length;
        const leaves = try s.gpa.alloc(merkle.Hash, @max(r.length, @as(usize, 1) << @intCast(top)));
        defer s.gpa.free(leaves);
        if (p.leaf_work > max_leaf_work) return error.Refused;
        p.leaf_work += leaves.len * block_length;
        // The leaves of the range, and of the rest of its piece for the uncles below the piece layer.
        const from = r.index - r.index % @as(u32, @intCast(leaves.len));
        const blocks = merkle.blockCount(f.length);
        for (leaves, from..) |*leaf, i| {
            if (i >= blocks) {
                leaf.* = merkle.zero;
                continue;
            }
            const piece = first_piece + @as(u32, @intCast(i / per_piece));
            if (!s.have.isSet(piece)) return error.Refused;
            const begin: u32 = @intCast(i % per_piece * block_length);
            const data = s.scratch[0..@intCast(@min(block_length, m.pieceLength(piece) - begin))];
            const st = s.storage.?;
            st.readFn(st.ctx, piece, begin, data) catch {
                try s.fail(.storage);
                return error.Refused;
            };
            leaf.* = merkle.leaf(data);
        }
        @memcpy(out[0 .. r.length * 32], std.mem.sliceAsBytes(leaves[r.index - from ..][0..r.length]));
        var rest: []u8 = out[r.length * 32 ..];
        var n = leaves.len;
        var layer: usize = 0;
        while (layer < top and n > 1) : (layer += 1) {
            if (layer >= range_layers and rest.len != 0) {
                const at = (r.index >> @intCast(layer)) - (from >> @intCast(layer));
                rest[0..32].* = leaves[at ^ 1];
                rest = rest[32..];
            }
            for (0..n / 2) |i| leaves[i] = merkle.parent(&leaves[2 * i], &leaves[2 * i + 1]);
            n /= 2;
        }
        if (rest.len != 0) {
            const tree = try s.treeOf(file) orelse return error.Refused;
            const at = @max(range_layers, piece_layer);
            uncles(tree, rest, at - piece_layer, r.index >> @intCast(at));
        }
        return out;
    }

    fn uncles(tree: *const Tree, out: []u8, from_layer: usize, from_index: usize) void {
        var index = from_index;
        for (0..out.len / 32) |k| {
            out[k * 32 ..][0..32].* = tree.node(from_layer + k, index ^ 1);
            index >>= 1;
        }
    }

    fn treeOf(s: *Swarm, file: usize) Allocator.Error!?*const Tree {
        const m = &s.m.?;
        const f = &m.files[file];
        if (f.length <= m.piece_length or f.layer.len == 0) return null;
        if (s.trees[file] == null) {
            const n = f.layer.len / 32;
            const layers = merkle.layersAbove(n);
            const width = @as(usize, 1) << @intCast(layers);
            const hashes = try s.gpa.alloc(merkle.Hash, 2 * width - 1);
            @memcpy(std.mem.sliceAsBytes(hashes[0..n]), f.layer);
            @memset(hashes[n..width], merkle.padding(m.pieceLayer()));
            var below = hashes[0..width];
            var above = hashes[width..];
            while (below.len > 1) {
                const half = below.len / 2;
                for (0..half) |i| above[i] = merkle.parent(&below[2 * i], &below[2 * i + 1]);
                below = above[0..half];
                above = above[half..];
            }
            s.trees[file] = .{ .hashes = hashes, .layers = layers };
        }
        return &s.trees[file].?;
    }

    // ---- time ----

    fn isSeed(s: *const Swarm, p: *const Peer) bool {
        return s.storage != null and p.have.bit_length != 0 and p.have_count == p.have.bit_length;
    }

    /// Call this about once a second.
    pub fn tick(s: *Swarm, now: Time) Allocator.Error!void {
        const passed = now -| s.second_at;
        if (passed >= 1000) {
            s.second_at = now;
            for (s.peers) |*p| if (p.used) {
                p.rate = (p.rate * 3 + p.window * 1000 / passed) / 4;
                p.rate_up = (p.rate_up * 3 + p.window_up * 1000 / passed) / 4;
                p.window = 0;
                p.window_up = 0;
            };
        }
        s.hurryMetadata(now);
        try s.hurrySolo(now);
        for (s.peers) |*p| {
            if (!p.used or p.closing) continue;
            if (!p.shaken) {
                if (now -| p.connected_at > handshake_timeout) try s.close(p, .timeout);
                continue;
            }
            if (now -| p.heard_at > silence_timeout or (waiting(p) != 0 and now -| p.sent_at > silence_timeout)) {
                try s.close(p, .timeout);
                continue;
            }
            if (p.hash_pending != null and now -| p.hash_pending_at > request_timeout) {
                s.unaskHashes(p);
                p.hashes_rest_until = now + hash_rest;
            }
            if (p.live != 0 and now -| p.useful_at > request_timeout) {
                if (!p.snubbed) p.snubbed_at = now;
                p.snubbed = true;
                p.useful_at = now;
                s.release(p);
            }
            if (p.snubbed and now -| p.snubbed_at > snub_timeout) {
                try s.close(p, .timeout);
                continue;
            }
            if (now -| p.sent_at > keep_alive_interval and waiting(p) == 0) try s.send(p, .keep_alive);
            if (p.remote_pex != 0 and s.pexAllowed() and now -| p.pex_at > pex_interval and waiting(p) < output_mark) try s.tellPeers(p, now);
        }
        try s.chokeStalled(now);
        if (now -| s.choke_at >= choke_interval) {
            s.choke_at = now;
            try s.round(now);
        }
        try s.fillSlots(now);
        try s.fillAll(now);
    }
};
