//! One link: responder and querier of RFC 6762, services of RFC 6763. No I/O, no clock: the
//! caller hands in packets and the time, and sends what `poll` returns.
//!
//! Times are milliseconds on a clock that never goes back.

const std = @import("std");
const name = @import("name.zig");
const message = @import("message.zig");
const cache_mod = @import("cache.zig");
const address = @import("address.zig");
const txt = @import("txt.zig");

const Address = address.Address;
const Assigned = address.Assigned;
const Cache = cache_mod.Cache;
const Label = name.Label;
const Message = message.Message;
const Name = name.Name;
const Record = message.Record;
const Scratch = message.Scratch;
const ServiceType = name.ServiceType;
const Type = message.Type;
const Writer = message.Writer;
const never = cache_mod.never;

pub const port = 5353;
/// Records of ours compared with one message, for its questions, its known answers and its answers.
const max_looks = 8192;
pub const max_addresses = 16;
pub const max_subtypes = 8;

pub const Options = struct {
    services: usize = 64,
    questions: usize = 64,
    cache: cache_mod.Limits = .{},
    /// Largest message sent: what an Ethernet packet holds beside the IPv6 and UDP headers.
    payload: usize = 1452,
    /// Unsolicited responses after a name is claimed, 2 to 8, at doubling intervals.
    announcements: u8 = 2,
    /// Ask for unicast answers where the RFC suggests it. Off when another program on this
    /// machine is bound to the port too, as it may get them (section 15.1).
    unicast: bool = true,
};

pub const Packet = struct {
    source: Address,
    source_port: u16,
    /// Sent to 224.0.0.251 or ff02::fb.
    multicast: bool,
    /// IP TTL or hop limit; null when the system did not say.
    hops: ?u8,
    bytes: []const u8,
};

pub const Outgoing = struct {
    /// Port 5353 of the multicast groups when null. Send with IP TTL 255 from port 5353.
    to: ?struct { address: Address, port: u16 },
    bytes: []const u8,
};

pub const Service = struct {
    /// What people read. Any UTF-8, at most 63 bytes.
    instance: []const u8,
    type: ServiceType,
    port: u16,
    /// Record data; `txt.build` makes it.
    txt: []const u8 = "\x00",
    subtypes: []const []const u8 = &.{},
    priority: u16 = 0,
    weight: u16 = 0,
};

pub const Owner = enum(u16) {
    host = 0,
    _,

    fn slot(o: Owner) usize {
        return @backingInt(o) - 1;
    }
};

pub const QuestionId = enum(u16) { _ };

pub const Event = union(enum) {
    /// A record that answers a question being asked. Good until the next call on the engine.
    added: Record,
    removed: Record,
    /// The name was found free and is now announced.
    claimed: Owner,
    /// Somebody else has the name; the next one is being tried. `label` tells it.
    renamed: Owner,
    /// The cache was full and a record that was `added` gave way without being `removed`.
    /// `answers` tells what is left.
    overflow,
};

pub const Stats = struct {
    received: u64 = 0,
    malformed: u64 = 0,
    /// Refused because of where they came from.
    strangers: u64 = 0,
    /// Unicast answers not sent because too many were asked for.
    unsent: u64 = 0,
};

const State = enum {
    idle,
    /// `at` is when the first probe goes out.
    waiting,
    probing,
    live,
};

const Claim = struct {
    state: State = .idle,
    hash: u32 = 0,
    at: i64 = never,
    probes: u8 = 0,
    announcements: u8 = 0,
    interval: i64 = 0,
    /// Others may have this name's shared records in their caches.
    published: bool = false,
    /// Too many conflicts: five seconds before each attempt (section 8.1).
    slow: bool = false,
    claimed: bool = false,
    renamed: bool = false,
    /// Serial of the last message that conflicted, and that probed for this name.
    conflicted: u32 = 0,
    contested: u32 = 0,
    /// Serial of the last message whose proposal was compared with ours.
    compared: u32 = 0,
};

/// What is known about one of our own records.
const Mine = struct {
    hash: u32 = 0,
    /// When it was last multicast.
    last: i64 = std.math.minInt(i64) / 2,
    /// When it is to be multicast.
    due: i64 = never,
    /// The querier that is still sending known answers (section 7.2).
    waits_for: ?Address = null,
    extended: u8 = 0,
    /// Defends the name against a probe.
    defends: bool = false,
    known: u32 = 0,
    packed_in: u32 = 0,
};

const Host = struct {
    label: Label = .{},
    addresses: [max_addresses]Assigned = undefined,
    count: usize = 0,
    /// This machine's addresses on other links.
    elsewhere: [2 * max_addresses]Address = undefined,
    elsewhere_count: usize = 0,
    claim: Claim = .{},
    mine: [2 * max_addresses + 1]Mine = @splat(.{}),
    /// Services have to announce the new target.
    changed: bool = true,

    const nsec = 2 * max_addresses;

    fn assigned(h: *const Host) []const Assigned {
        return h.addresses[0..h.count];
    }
};

const Offered = struct {
    used: bool = false,
    label: Label = .{},
    type: ServiceType = undefined,
    port: u16 = 0,
    priority: u16 = 0,
    weight: u16 = 0,
    txt: []u8 = &.{},
    subtypes: [max_subtypes]Label = undefined,
    subtype_count: usize = 0,
    claim: Claim = .{},
    mine: [first_subtype + max_subtypes]Mine = @splat(.{}),

    const srv = 0;
    const text = 1;
    const nsec = 2;
    const pointer = 3;
    const listing = 4;
    const first_subtype = 5;
};

const Ref = struct { owner: Owner, index: u8 };

const Rendered = struct {
    name: Name,
    type: Type,
    ttl: u32,
    unique: bool,
    rdata: []const u8,
    buf: [name.max_name + 16]u8,

    fn record(r: *const Rendered, ttl: u32) Record {
        return .{ .name = r.name.wireFormat(), .type = r.type, .flush = r.unique, .ttl = ttl, .rdata = r.rdata };
    }
};

const Asked = struct {
    users: u32 = 0,
    name: Name = .{},
    type: Type = .ANY,
    hash: u32 = 0,
    next: i64 = never,
    interval: i64 = 0,
    last: i64 = std.math.minInt(i64) / 2,
    last_unicast: i64 = std.math.minInt(i64) / 2,
    /// A record is about to expire, or the caller doubts it.
    refresh: bool = false,
    /// The next query may ask for unicast answers.
    unicast: bool = false,
    /// Somebody else's query stood in for our last one.
    skipped: bool = false,
    /// Serial of a message that asks this but does not know all we know.
    differs: u32 = 0,
    being_sent: bool = false,

    /// Whether a record answers this, or says that there is no answer.
    fn wants(q: *const Asked, name_hash: u32, r: Record) bool {
        return q.users != 0 and q.hash == name_hash and
            (q.type == r.type or q.type == .ANY or (r.type == .NSEC and message.nsecHas(r.rdata, q.type) == false)) and
            name.eql(q.name.wireFormat(), r.name);
    }

    /// Not more than one query per second, whatever others do to the cache.
    pub fn due(q: *const Asked) i64 {
        if (q.users == 0) return never;
        return @max(if (q.refresh) 0 else q.next, q.last + 1000);
    }
};

const Reply = struct {
    at: i64 = never,
    to: Address = undefined,
    port: u16 = 0,
    id: u16 = 0,
    /// Repeated in the answer to a legacy query.
    legacy: ?struct { name: Name, type: Type } = null,
    /// More known answers may follow.
    waits: bool = false,
    extended: u8 = 0,
    refs: [48]Ref = undefined,
    count: usize = 0,

    fn add(r: *Reply, ref: Ref) bool {
        for (r.refs[0..r.count]) |x| if (std.meta.eql(x, ref)) return true;
        if (r.count == r.refs.len) return false;
        r.refs[r.count] = ref;
        r.count += 1;
        return true;
    }
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    random: std.Random,
    options: Options,
    cache: Cache,
    host: Host = .{},
    offered: []Offered,
    asked: []Asked,
    replies: [8]Reply = @splat(.{}),
    /// Whole messages saying goodbye.
    farewells: std.ArrayList([]u8) = .empty,
    /// Unicast answers may go out once this is less than a second ahead.
    unicast_at: i64 = 0,
    conflicts: [15]i64 = @splat(std.math.minInt(i64) / 2),
    conflict_at: usize = 0,
    serial: u32 = 0,
    taken: ?cache_mod.Entry = null,
    stats: Stats = .{},

    pub const Error = error{ OutOfMemory, TooMany, TooLarge, Exists, BadTxt, BadPort } || name.Error;

    pub fn init(gpa: std.mem.Allocator, random: std.Random, options: Options) error{ OutOfMemory, BadOptions }!Engine {
        if (options.payload < 600 or options.payload > message.max_message or options.announcements < 2 or
            options.announcements > 8 or options.services > 512 or options.questions > 512 or options.cache.entries == 0) return error.BadOptions;
        var c = try Cache.init(gpa, options.cache, random.int(u64));
        errdefer c.deinit();
        const offered = try gpa.alloc(Offered, options.services);
        errdefer gpa.free(offered);
        @memset(offered, .{});
        const asked = try gpa.alloc(Asked, options.questions);
        errdefer gpa.free(asked);
        @memset(asked, .{});
        var farewells: std.ArrayList([]u8) = .empty;
        try farewells.ensureTotalCapacity(gpa, options.services + 8);
        return .{ .gpa = gpa, .random = random, .options = options, .cache = c, .offered = offered, .asked = asked, .farewells = farewells };
    }

    pub fn deinit(e: *Engine) void {
        e.drop();
        for (e.farewells.items) |f| e.gpa.free(f);
        e.farewells.deinit(e.gpa);
        for (e.offered) |s| if (s.used) e.gpa.free(s.txt);
        e.gpa.free(e.offered);
        e.gpa.free(e.asked);
        e.cache.deinit();
        e.* = undefined;
    }

    // ---- what this machine offers ----

    /// The addresses of this link's interface, all of them. They tell which others are on the
    /// link. With a label, `<label>.local` is claimed for them.
    pub fn setHost(e: *Engine, now: i64, wanted: ?[]const u8, addresses: []const Assigned) Error!void {
        const l: Label = if (wanted) |w| try .from(w) else .{};
        if (addresses.len > max_addresses) return error.TooMany;
        if (!std.mem.eql(u8, l.slice(), e.host.label.slice())) {
            if (e.host.claim.state == .live) e.leaveHost();
            e.host.label = l;
            e.host.claim = .{};
            e.host.changed = true;
            e.host.mine = @splat(.{});
        }
        e.setAddresses(now, addresses);
    }

    fn setAddresses(e: *Engine, now: i64, addresses: []const Assigned) void {
        const h = &e.host;
        if (h.claim.state == .live) {
            const same = h.count == addresses.len and for (h.assigned(), addresses) |a, b| {
                if (!a.address.eql(b.address)) break false;
            } else true;
            if (!same) {
                e.leaveAddresses(addresses);
                h.mine = @splat(.{});
                h.claim.announcements = e.options.announcements;
                h.claim.at = now;
                h.claim.interval = 1000;
            }
        }
        @memcpy(h.addresses[0..addresses.len], addresses);
        h.count = addresses.len;
        if (h.count == 0) {
            h.claim = .{};
            h.changed = true;
        } else if (h.claim.state == .idle and h.label.len != 0) e.begin(now, .host, 250);
        if (h.label.len != 0) e.rehash(.host);
    }

    /// This machine's addresses on its other links. Seeing one with our name is not a conflict:
    /// two of our interfaces may be on the same link.
    pub fn setElsewhere(e: *Engine, addresses: []const Address) void {
        const n = @min(addresses.len, e.host.elsewhere.len);
        @memcpy(e.host.elsewhere[0..n], addresses[0..n]);
        e.host.elsewhere_count = n;
    }

    /// Offer a service on this host. It is announced once both names are known to be free.
    pub fn offer(e: *Engine, now: i64, s: Service) Error!Owner {
        if (s.port == 0) return error.BadPort;
        if (!txt.valid(s.txt)) return error.BadTxt;
        if (s.subtypes.len > max_subtypes) return error.TooMany;
        const instance = try Label.from(s.instance);
        for (e.offered) |*o| if (o.used and o.type.eql(&s.type) and name.eql(o.label.slice(), s.instance)) return error.Exists;
        const slot = for (e.offered, 0..) |*o, i| {
            if (!o.used) break i;
        } else return error.TooMany;
        var o: Offered = .{ .used = true, .label = instance, .type = s.type, .port = s.port, .priority = s.priority, .weight = s.weight };
        if (!e.fits(&s.type, s.txt)) return error.TooLarge;
        for (s.subtypes) |sub| {
            _ = try s.type.subtype(sub);
            o.subtypes[o.subtype_count] = try Label.from(sub);
            o.subtype_count += 1;
        }
        o.txt = try e.gpa.dupe(u8, s.txt);
        e.offered[slot] = o;
        const owner: Owner = @fromBackingInt(@intCast(slot + 1));
        e.rehash(owner);
        e.begin(now, owner, 250);
        return owner;
    }

    /// One probe holds the question and both records, whatever the names become.
    fn fits(e: *const Engine, t: *const ServiceType, data: []const u8) bool {
        const type_name = t.name() catch return false;
        const longest = 1 + name.max_label;
        return 12 + (longest + type_name.len + 4) + (12 + 6 + longest + name.local.len) + (12 + data.len) <= e.options.payload;
    }

    pub fn updateTxt(e: *Engine, now: i64, owner: Owner, data: []const u8) Error!void {
        const o = &e.offered[owner.slot()];
        if (!o.used) return;
        if (!txt.valid(data)) return error.BadTxt;
        if (!e.fits(&o.type, data)) return error.TooLarge;
        const new = try e.gpa.dupe(u8, data);
        e.gpa.free(o.txt);
        o.txt = new;
        if (o.claim.state == .live) e.announce(now, owner);
    }

    pub fn withdraw(e: *Engine, owner: Owner) void {
        const o = &e.offered[owner.slot()];
        if (!o.used) return;
        if (o.claim.published) {
            var w: Farewell = .{ .e = e };
            w.addService(owner, o.claim.state == .live and e.host.claim.state == .live);
            w.flush();
        }
        e.gpa.free(o.txt);
        o.* = .{};
        e.dropReplies();
    }

    /// Say goodbye to everything offered. Send what `poll` returns before closing the sockets.
    pub fn withdrawAll(e: *Engine) void {
        for (e.offered, 0..) |*o, i| if (o.used) e.withdraw(@fromBackingInt(@intCast(i + 1)));
        if (e.host.claim.state == .live) e.leaveHost();
        e.host.claim = .{};
        e.host.changed = true;
        e.host.count = 0;
    }

    /// The name in use now, which differs from the one asked for after `Event.renamed`.
    pub fn label(e: *const Engine, owner: Owner) []const u8 {
        if (owner == .host) return e.host.label.slice();
        return e.offered[owner.slot()].label.slice();
    }

    /// The link went down and up, or the machine slept: verify every name again and forget what
    /// others said (sections 8 and 10.3).
    pub fn restart(e: *Engine, now: i64) void {
        for (e.cache.entries.items) |*c| {
            c.expires = now;
            c.refresh_at = never;
        }
        if (e.host.claim.state != .idle) e.begin(now, .host, 250);
        for (e.offered, 0..) |*o, i| if (o.used) e.begin(now, @fromBackingInt(@intCast(i + 1)), 250);
        for (e.replies[0..]) |*r| r.* = .{};
        for (e.asked) |*q| if (q.users != 0) {
            q.next = now + e.random.intRangeAtMost(i64, 20, 120);
            q.interval = 1000;
            q.unicast = e.options.unicast;
        };
    }

    // ---- questions ----

    /// Keep asking until `stop`. Answers come as events, also those that are known already.
    pub fn ask(e: *Engine, now: i64, wire: Name, t: Type) error{TooMany}!QuestionId {
        const h = e.cache.hash(wire.wireFormat());
        for (e.asked, 0..) |*q, i| if (q.users != 0 and q.type == t and q.hash == h and name.eql(q.name.wireFormat(), wire.wireFormat())) {
            q.users += 1;
            return @fromBackingInt(@intCast(i));
        };
        const i = for (e.asked, 0..) |*q, i| {
            if (q.users == 0) break i;
        } else return error.TooMany;
        e.asked[i] = .{
            .users = 1,
            .name = wire,
            .type = t,
            .hash = h,
            .next = now + e.random.intRangeAtMost(i64, 20, 120),
            .interval = 1000,
            .unicast = e.options.unicast,
        };
        for (e.cache.entries.items) |*c| if (e.asked[i].wants(c.name_hash, c.record(now))) {
            c.wanted = true;
        };
        return @fromBackingInt(@intCast(i));
    }

    pub fn stop(e: *Engine, id: QuestionId) void {
        const q = &e.asked[@backingInt(id)];
        if (q.users == 0) return;
        q.users -= 1;
        if (q.users != 0) return;
        for (e.cache.entries.items) |*c| if (c.wanted and !e.isWanted(c.name_hash, c.record(0))) {
            c.wanted = false;
            c.reported = false;
        };
    }

    /// What is in the cache for a name, in no order.
    pub fn answers(e: *const Engine, wire: []const u8, t: Type) Answers {
        return .{ .entries = e.cache.entries.items, .hash = e.cache.hash(wire), .wire = wire, .type = t };
    }

    pub const Answers = struct {
        entries: []const cache_mod.Entry,
        hash: u32,
        wire: []const u8,
        type: Type,

        /// `ttl` is what it was when received.
        pub fn next(it: *Answers) ?Record {
            while (it.entries.len != 0) {
                const c = &it.entries[0];
                it.entries = it.entries[1..];
                if (c.dead or c.name_hash != it.hash or (c.type != it.type and it.type != .ANY) or !name.eql(c.name(), it.wire)) continue;
                return c.record(c.received);
            }
            return null;
        }
    };

    /// Using this record failed. Ask for it twice, and drop it if nothing answers within ten
    /// seconds (section 10.4).
    pub fn reconfirm(e: *Engine, now: i64, wire: []const u8, t: Type) void {
        const h = e.cache.hash(wire);
        for (e.cache.entries.items) |*c| {
            if (c.dead or c.name_hash != h or c.type != t or !name.eql(c.name(), wire)) continue;
            if (!e.isWanted(h, c.record(now))) {
                c.expires = now;
                continue;
            }
            c.expires = @min(c.expires, now +| 10_000);
            // Two refreshes are left: at once, and three seconds later.
            c.refreshes = doubted;
            c.refresh_at = now;
        }
    }

    const doubted = 100;

    // ---- events ----

    /// Call until it returns null, after `receive` and `poll`.
    pub fn nextEvent(e: *Engine, now: i64) ?Event {
        e.drop();
        if (e.notice(&e.host.claim, .host)) |x| return x;
        for (e.offered, 0..) |*o, i| if (e.notice(&o.claim, @fromBackingInt(@intCast(i + 1)))) |x| return x;
        if (e.cache.lost) {
            e.cache.lost = false;
            return .overflow;
        }
        var i: usize = 0;
        while (i < e.cache.entries.items.len) {
            const c = &e.cache.entries.items[i];
            if (c.dead and !c.reported) {
                e.cache.remove(i);
                continue;
            }
            if (c.dead) {
                e.taken = e.cache.take(i);
                return .{ .removed = e.taken.?.record(now) };
            }
            if (c.wanted and !c.reported and c.expires > now) {
                c.reported = true;
                return .{ .added = c.record(now) };
            }
            i += 1;
        }
        return null;
    }

    fn notice(_: *Engine, c: *Claim, owner: Owner) ?Event {
        if (c.renamed) {
            c.renamed = false;
            return .{ .renamed = owner };
        }
        if (c.claimed) {
            c.claimed = false;
            return .{ .claimed = owner };
        }
        return null;
    }

    fn drop(e: *Engine) void {
        if (e.taken) |t| e.gpa.free(t.bytes);
        e.taken = null;
    }

    // ---- our own records ----

    fn claimOf(e: *Engine, owner: Owner) *Claim {
        return if (owner == .host) &e.host.claim else &e.offered[owner.slot()].claim;
    }

    fn mineOf(e: *Engine, ref: Ref) *Mine {
        return if (ref.owner == .host) &e.host.mine[ref.index] else &e.offered[ref.owner.slot()].mine[ref.index];
    }

    fn isLive(e: *const Engine, owner: Owner) bool {
        if (e.host.claim.state != .live) return false;
        return owner == .host or e.offered[owner.slot()].claim.state == .live;
    }

    /// Every record there is, whether its name is claimed yet or not.
    const Refs = struct {
        e: *const Engine,
        owner: usize = 0,
        index: usize = 0,

        fn next(it: *Refs) ?Ref {
            while (it.owner <= it.e.offered.len) {
                const owner: Owner = @fromBackingInt(@intCast(it.owner));
                const count: usize = if (owner == .host)
                    (if (it.e.host.count == 0 or it.e.host.label.len == 0) 0 else Host.nsec + 1)
                else if (it.e.offered[owner.slot()].used)
                    Offered.first_subtype + it.e.offered[owner.slot()].subtype_count
                else
                    0;
                if (it.index >= count) {
                    it.owner += 1;
                    it.index = 0;
                    continue;
                }
                const i = it.index;
                it.index += 1;
                if (owner == .host and i < Host.nsec and i % max_addresses >= it.e.host.count) continue;
                return .{ .owner = owner, .index = @intCast(i) };
            }
            return null;
        }
    };

    /// Live records with this name hash.
    fn matching(e: *Engine, it: *Refs, hash: u32) ?Ref {
        while (it.next()) |ref| {
            if (e.mineOf(ref).hash != hash or !e.isLive(ref.owner)) continue;
            if (ref.owner != .host and ref.index == Offered.listing and !e.isFirstOfType(ref.owner)) continue;
            return ref;
        }
        return null;
    }

    /// Services of one type share one record in the list of types.
    fn isFirstOfType(e: *const Engine, owner: Owner) bool {
        const t = &e.offered[owner.slot()].type;
        for (e.offered[0..owner.slot()]) |*o| if (o.used and o.claim.state == .live and o.type.eql(t)) return false;
        return true;
    }

    fn hostName(e: *const Engine) Name {
        return name.join(&.{e.host.label.slice()}, name.local) catch .{};
    }

    /// Everything rendered here was checked when it was offered or renamed, so names fit.
    fn render(e: *const Engine, ref: Ref, out: *Rendered) void {
        // Section 10: 120 seconds where a host name is involved, 75 minutes otherwise.
        const short = 120;
        const long = 75 * 60;
        out.unique = true;
        out.ttl = short;
        if (ref.owner == .host) {
            const h = &e.host;
            if (ref.index == Host.nsec) {
                out.name = e.hostName();
                out.type = .NSEC;
                var four = false;
                var six = false;
                for (h.assigned()) |a| if (a.address == .ip4) {
                    four = true;
                } else {
                    six = true;
                };
                out.rdata = nsec(out, if (six) &.{ if (four) 0x40 else 0, 0, 0, 0x08 } else &.{0x40});
                return;
            }
            const a = &h.addresses[ref.index % max_addresses].address;
            if (ref.index < max_addresses) {
                out.name = e.hostName();
                out.type = if (a.* == .ip4) .A else .AAAA;
                out.rdata = a.slice();
                return;
            }
            out.name = reverse(a.*);
            out.type = .PTR;
            const n = e.hostName();
            out.rdata = out.buf[0..n.len];
            @memcpy(out.buf[0..n.len], n.wireFormat());
            return;
        }
        const o = &e.offered[ref.owner.slot()];
        const instance = o.type.instance(o.label.slice()) catch Name{};
        switch (ref.index) {
            Offered.srv => {
                out.name = instance;
                out.type = .SRV;
                std.mem.writeInt(u16, out.buf[0..2], o.priority, .big);
                std.mem.writeInt(u16, out.buf[2..4], o.weight, .big);
                std.mem.writeInt(u16, out.buf[4..6], o.port, .big);
                const n = e.hostName();
                @memcpy(out.buf[6..][0..n.len], n.wireFormat());
                out.rdata = out.buf[0 .. 6 + @as(usize, n.len)];
            },
            Offered.text => {
                out.name = instance;
                out.type = .TXT;
                out.ttl = long;
                out.rdata = o.txt;
            },
            Offered.nsec => {
                out.name = instance;
                out.type = .NSEC;
                out.rdata = nsec(out, &.{ 0, 0, 0x80, 0, 0x40 });
            },
            else => {
                out.type = .PTR;
                out.ttl = long;
                out.unique = false;
                var points_to = instance;
                const own = o.type.name() catch Name{};
                out.name = switch (ref.index) {
                    Offered.pointer => own,
                    Offered.listing => blk: {
                        points_to = own;
                        break :blk name.join(&.{}, name.service_types) catch Name{};
                    },
                    else => o.type.subtype(o.subtypes[ref.index - Offered.first_subtype].slice()) catch Name{},
                };
                @memcpy(out.buf[0..points_to.len], points_to.wireFormat());
                out.rdata = out.buf[0..points_to.len];
            },
        }
    }

    /// The restricted form of section 6.1, with the record's own name as the next one.
    fn nsec(out: *Rendered, bitmap: []const u8) []const u8 {
        const n = out.name.len;
        @memcpy(out.buf[0..n], out.name.wireFormat());
        out.buf[n] = 0;
        out.buf[n + 1] = @intCast(bitmap.len);
        @memcpy(out.buf[n + 2 ..][0..bitmap.len], bitmap);
        return out.buf[0 .. n + 2 + bitmap.len];
    }

    fn reverse(a: Address) Name {
        var n: Name = .{};
        var at: usize = 0;
        switch (a) {
            .ip4 => |b| for (0..4) |i| {
                const digits = std.fmt.bufPrint(n.data[at + 1 ..], "{d}", .{b[3 - i]}) catch "";
                n.data[at] = @intCast(digits.len);
                at += 1 + digits.len;
            },
            .ip6 => |b| for (0..32) |i| {
                const byte = b[15 - i / 2];
                n.data[at] = 1;
                n.data[at + 1] = std.fmt.digitToChar(@intCast(if (i % 2 == 0) byte & 15 else byte >> 4), .lower);
                at += 2;
            },
        }
        const zone = if (a == .ip4) "\x07in-addr\x04arpa\x00" else "\x03ip6\x04arpa\x00";
        @memcpy(n.data[at..][0..zone.len], zone);
        n.len = @intCast(at + zone.len);
        return n;
    }

    fn rehash(e: *Engine, owner: Owner) void {
        var it: Refs = .{ .e = e, .owner = @backingInt(owner) };
        var r: Rendered = undefined;
        while (it.next()) |ref| {
            if (ref.owner != owner) break;
            e.render(ref, &r);
            e.mineOf(ref).hash = e.cache.hash(r.name.wireFormat());
        }
        e.claimOf(owner).hash = if (owner == .host) e.cache.hash(e.hostName().wireFormat()) else e.offered[owner.slot()].mine[Offered.srv].hash;
    }

    // ---- claiming names ----

    fn begin(e: *Engine, now: i64, owner: Owner, spread: i64) void {
        const c = e.claimOf(owner);
        c.state = .waiting;
        c.probes = 0;
        c.announcements = 0;
        c.at = now + if (c.slow) 5000 else e.random.intRangeAtMost(i64, 0, spread);
        // One probe for names that start together (section 8.1).
        if (!c.slow and owner != .host) for (e.offered) |*o| if (o.used and &o.claim != c and o.claim.state == .waiting and o.claim.at > now and o.claim.at < c.at) {
            c.at = o.claim.at;
        };
        if (owner == .host) {
            for (&e.host.mine) |*m| m.due = never;
        } else for (&e.offered[owner.slot()].mine) |*m| {
            m.due = never;
        }
    }

    fn conflict(e: *Engine, now: i64, c: *Claim) void {
        c.conflicted = e.serial;
        e.conflicts[e.conflict_at] = now;
        e.conflict_at = (e.conflict_at + 1) % e.conflicts.len;
        // Now the oldest of the last fifteen.
        if (now -| e.conflicts[e.conflict_at] < 10_000) c.slow = true;
    }

    /// Somebody else owns the name we were probing for.
    fn lost(e: *Engine, now: i64, owner: Owner) void {
        const c = e.claimOf(owner);
        e.conflict(now, c);
        if (owner == .host) {
            nextLabel(&e.host.label, .host);
            e.host.changed = true;
        } else {
            const o = &e.offered[owner.slot()];
            if (c.published) {
                var w: Farewell = .{ .e = e };
                w.addService(owner, false);
                w.flush();
                c.published = false;
            }
            // Ours have to differ from each other too.
            for (0..e.offered.len + 1) |_| {
                nextLabel(&o.label, .instance);
                for (e.offered) |*x| {
                    if (x != o and x.used and x.type.eql(&o.type) and name.eql(x.label.slice(), o.label.slice())) break;
                } else break;
            }
        }
        c.renamed = true;
        e.rehash(owner);
        e.begin(now, owner, 250);
    }

    pub const Style = enum { host, instance };

    /// "Name" becomes "Name (2)", "Name (3)" and so on; "host" becomes "host-2".
    pub fn nextLabel(l: *Label, style: Style) void {
        const text = l.slice();
        const open: []const u8, const close: []const u8 = if (style == .host) .{ "-", "" } else .{ " (", ")" };
        var stem = text;
        var number: u32 = 2;
        if (std.mem.endsWith(u8, text, close)) if (std.mem.lastIndexOf(u8, text, open)) |at| {
            const digits = text[at + open.len .. text.len - close.len];
            if (digits.len != 0 and digits.len <= 8 and digits[0] != '0' and at != 0) if (std.fmt.parseInt(u32, digits, 10)) |n| {
                if (n >= 2) {
                    stem = text[0..at];
                    number = n + 1;
                }
            } else |_| {};
        };
        var buf: [16]u8 = undefined;
        const suffix = std.fmt.bufPrint(&buf, "{s}{d}{s}", .{ open, number, close }) catch return;
        const room = name.max_label - suffix.len;
        var keep = @min(stem.len, room);
        // Not in the middle of a character.
        while (keep > 0 and keep < stem.len and stem[keep] & 0xc0 == 0x80) keep -= 1;
        @memcpy(l.buf[keep..][0..suffix.len], suffix);
        l.len = @intCast(keep + suffix.len);
    }

    fn advance(e: *Engine, now: i64) void {
        e.step(now, .host);
        if (e.host.claim.state != .live) return;
        for (e.offered, 0..) |*o, i| if (o.used) e.step(now, @fromBackingInt(@intCast(i + 1)));
    }

    fn step(e: *Engine, now: i64, owner: Owner) void {
        const c = e.claimOf(owner);
        if (c.at > now) return;
        if (c.state == .probing and c.probes == 3) {
            c.state = .live;
            c.slow = false;
            c.claimed = true;
            c.published = true;
            e.announce(now, owner);
            if (owner == .host and e.host.changed) {
                e.host.changed = false;
                for (e.offered, 0..) |*o, i| if (o.used and o.claim.state == .live) e.announce(now, @fromBackingInt(@intCast(i + 1)));
            }
        }
        if (c.state == .live and c.announcements != 0 and c.at <= now) {
            var it: Refs = .{ .e = e, .owner = @backingInt(owner) };
            while (it.next()) |ref| {
                if (ref.owner != owner) break;
                e.schedule(e.mineOf(ref), now, null, false);
            }
            c.announcements -= 1;
            c.at = if (c.announcements == 0) never else now + c.interval;
            c.interval *= 2;
        }
    }

    fn announce(e: *Engine, now: i64, owner: Owner) void {
        const c = e.claimOf(owner);
        c.announcements = e.options.announcements;
        c.interval = 1000;
        c.at = now;
    }

    /// Have a record multicast at `at`, or later if it was just sent (section 6).
    fn schedule(_: *Engine, m: *Mine, at: i64, waits_for: ?Address, defends: bool) void {
        const due = @max(at, m.last + if (defends) @as(i64, 250) else 1000);
        if (m.due == never) {
            m.due = due;
            m.waits_for = waits_for;
            m.extended = 0;
            m.defends = defends;
            return;
        }
        m.due = @min(m.due, due);
        m.defends = m.defends or defends;
        // Somebody else wants it as well, so no single querier can call it off.
        if (waits_for == null or m.waits_for == null or !m.waits_for.?.eql(waits_for.?)) m.waits_for = null;
    }

    // ---- receiving ----

    pub fn receive(e: *Engine, now: i64, p: Packet) void {
        e.stats.received += 1;
        const m = Message.parse(p.bytes) catch {
            e.stats.malformed += 1;
            return;
        };
        // Sections 18.3 and 18.11.
        if (m.header.flags.opcode != 0 or m.header.flags.rcode != 0) return;
        e.serial +%= 1;
        if (e.serial == 0) e.serial = 1;
        if (m.header.flags.qr) e.response(now, p, &m) else e.query(now, p, &m);
    }

    fn onLink(e: *const Engine, a: Address) bool {
        switch (a) {
            .ip4 => |b| if (b[0] == 0 or b[0] >= 224) return false,
            .ip6 => |b| {
                if (b[0] == 0xff or std.mem.allEqual(u8, &b, 0)) return false;
                if (b[0] == 0xfe and b[1] & 0xc0 == 0x80) return true;
            },
        }
        for (e.host.assigned()) |x| if (x.isBroadcast(a)) return false;
        for (e.host.assigned()) |x| if (x.covers(a)) return true;
        return false;
    }

    fn query(e: *Engine, now: i64, p: Packet, m: *const Message) void {
        const legacy = p.source_port != port;
        const near = p.source_port != 0 and e.onLink(p.source);
        if (!near and (legacy or !p.multicast)) {
            e.stats.strangers += 1;
            return;
        }
        const tc = m.header.flags.tc and !legacy;
        e.readKnown(now, m);
        if (!legacy) e.hearKnown(now, p, tc);

        const alone = m.header.qd_count == 1;
        const shared_delay = if (tc) e.random.intRangeAtMost(i64, 400, 500) else e.random.intRangeAtMost(i64, 20, 120);
        var reply: Reply = .{ .to = p.source, .port = p.source_port, .id = m.header.id, .waits = tc };
        // Repeating a question many times in one message does not get it more attention.
        var looks: usize = max_looks;
        var it = m.questions();
        while (it.next()) |q| {
            if (looks == 0) break;
            if (q.class != message.class_in and q.class != message.class_any) continue;
            const wire = q.name.wireFormat();
            const h = e.cache.hash(wire);
            if (!legacy) e.contend(now, m, h, wire);
            if (!legacy and p.multicast and !q.unicast and !tc) e.standIn(now, h, &q);
            var refs: Refs = .{ .e = e };
            var r: Rendered = undefined;
            var hit = false;
            while (e.matching(&refs, h)) |ref| {
                if (looks == 0) break;
                looks -= 1;
                const mine = e.mineOf(ref);
                e.render(ref, &r);
                if (!answersType(ref, r.type, q.type) or !name.eql(r.name.wireFormat(), wire)) continue;
                hit = true;
                if (e.isKnown(ref, r.type)) continue;
                const defends = r.unique and e.claimOf(ref.owner).contested == e.serial and !legacy;
                const delay = if (defends or (r.unique and alone and !tc)) 0 else shared_delay;
                const waits_for: ?Address = if (tc and !defends) p.source else null;
                if (legacy) {
                    _ = reply.add(ref);
                    reply.at = @min(reply.at, now + delay);
                    continue;
                }
                var by_multicast = true;
                if (near and (q.unicast or !p.multicast)) {
                    const recent = now -| mine.last <= @as(i64, r.ttl) * 250;
                    if ((recent or defends) and e.mayUnicast(now) and reply.add(ref)) {
                        reply.at = @min(reply.at, now + delay);
                        by_multicast = !recent;
                    }
                }
                if (by_multicast) e.schedule(mine, now + delay, waits_for, defends);
            }
            if (legacy and hit) {
                // Ordinary resolvers ask one question at a time; the answer repeats that one.
                reply.legacy = .{ .name = q.name, .type = q.type };
                break;
            }
        }
        if (reply.count == 0) return;
        if (e.mayUnicast(now)) for (&e.replies) |*slot| if (slot.at == never) {
            slot.* = reply;
            e.unicast_at = @max(e.unicast_at, now) + 50;
            return;
        };
        e.stats.unsent += 1;
        // Somebody who takes multicast can still be told.
        if (!legacy) for (reply.refs[0..reply.count]) |ref| e.schedule(e.mineOf(ref), reply.at, null, e.claimOf(ref.owner).contested == e.serial);
    }

    /// At most twenty unicast answers a second, after a burst of as many, so that forged
    /// questions cannot turn this machine on somebody.
    fn mayUnicast(e: *const Engine, now: i64) bool {
        return e.unicast_at -| now < 1000;
    }

    /// Whether a record answers a question for `wanted`; an NSEC record does when there is none
    /// of that type.
    fn answersType(ref: Ref, have: Type, wanted: Type) bool {
        if (have == wanted) return true;
        if (have != .NSEC) return wanted == .ANY;
        if (wanted == .ANY) return false;
        return if (ref.owner == .host) wanted != .A and wanted != .AAAA else wanted != .SRV and wanted != .TXT;
    }

    /// Mark our records that the message's sender has already, and names it is probing for.
    fn readKnown(e: *Engine, now: i64, m: *const Message) void {
        var s: Scratch = .{};
        var r: Rendered = undefined;
        // What is known beyond this is only sent once more.
        var looks: usize = max_looks;
        var it = m.records();
        while (it.next(&s)) |item| {
            if (item.record.class != message.class_in or message.isPseudo(item.record.type)) continue;
            const h = e.cache.hash(item.record.name);
            if (item.section == .authority) {
                if (e.host.claim.hash == h) e.host.claim.contested = e.serial;
                for (e.offered) |*o| if (o.used and o.claim.hash == h) {
                    o.claim.contested = e.serial;
                };
                continue;
            }
            if (item.section != .answer) continue;
            for (e.asked) |*q| if (q.wants(h, item.record) and !e.knows(now, h, item.record)) {
                q.differs = e.serial;
            };
            var refs: Refs = .{ .e = e };
            while (looks != 0) : (looks -= 1) {
                const ref = e.matching(&refs, h) orelse break;
                e.render(ref, &r);
                // At least half of the true lifetime (section 7.1).
                if (r.type == item.record.type and item.record.ttl >= r.ttl / 2 and name.eql(r.name.wireFormat(), item.record.name) and
                    message.sameData(r.type, r.rdata, item.record.rdata)) e.mineOf(ref).known = e.serial;
            }
        }
    }

    fn knows(e: *const Engine, now: i64, h: u32, r: Record) bool {
        for (e.cache.entries.items) |*c| if (c.name_hash == h and c.type == r.type and c.isFresh(now) and
            name.eql(c.name(), r.name) and message.sameData(r.type, c.rdata(), r.rdata)) return true;
        return false;
    }

    /// Addresses are sent all together or not at all (section 10.2), so all have to be known.
    fn isKnown(e: *Engine, ref: Ref, t: Type) bool {
        if (e.mineOf(ref).known != e.serial) return false;
        if (ref.owner != .host or ref.index >= max_addresses) return true;
        for (e.host.assigned(), 0..) |a, i| {
            if ((a.address == .ip4) == (t == .A) and e.host.mine[i].known != e.serial) return false;
        }
        return true;
    }

    /// More known answers from a querier we are holding answers for (section 7.2).
    fn hearKnown(e: *Engine, now: i64, p: Packet, more: bool) void {
        const later = now + e.random.intRangeAtMost(i64, 400, 500);
        var refs: Refs = .{ .e = e };
        while (refs.next()) |ref| {
            const m = e.mineOf(ref);
            if (m.due == never or m.waits_for == null or !m.waits_for.?.eql(p.source)) continue;
            const t: Type = if (ref.owner == .host and ref.index < max_addresses and e.host.addresses[ref.index].address == .ip4) .A else .AAAA;
            if (e.isKnown(ref, t)) {
                m.due = never;
            } else if (more and m.extended < 8) {
                m.extended += 1;
                m.due = @max(m.due, later);
            }
        }
        for (&e.replies) |*r| {
            if (r.at == never or !r.waits or !r.to.eql(p.source) or r.port != p.source_port) continue;
            var kept: usize = 0;
            for (r.refs[0..r.count]) |ref| if (e.mineOf(ref).known != e.serial) {
                r.refs[kept] = ref;
                kept += 1;
            };
            r.count = kept;
            if (kept == 0) {
                r.at = never;
            } else if (more and r.extended < 8) {
                r.extended += 1;
                r.at = @max(r.at, later);
            }
        }
    }

    /// Two hosts probing for one name at the same time: the later data wins (section 8.2).
    fn contend(e: *Engine, now: i64, m: *const Message, h: u32, wire: []const u8) void {
        var i: usize = 0;
        while (i <= e.offered.len) : (i += 1) {
            const owner: Owner = @fromBackingInt(@intCast(i));
            if (owner != .host and !e.offered[owner.slot()].used) continue;
            const c = e.claimOf(owner);
            if (c.state != .probing or c.hash != h or c.contested != e.serial or c.conflicted == e.serial) continue;
            const own = if (owner == .host) e.hostName() else e.offered[owner.slot()].type.instance(e.offered[owner.slot()].label.slice()) catch continue;
            if (!name.eql(own.wireFormat(), wire)) continue;
            // Once for each message, however often it asks.
            if (c.compared == e.serial) continue;
            c.compared = e.serial;
            if (e.compareProposals(owner, m, wire) != .lt) continue;
            // It may have been an old packet, even our own: try the same name again in a second.
            e.conflict(now, c);
            c.state = .waiting;
            c.probes = 0;
            c.at = now + if (c.slow) @as(i64, 5000) else 1000;
        }
    }

    const Proposal = struct {
        type: Type,
        rdata: []const u8,

        /// The class would come first, but all that is claimed here is of class IN.
        fn order(a: Proposal, b: Proposal) std.math.Order {
            if (a.type != b.type) return std.math.order(@backingInt(a.type), @backingInt(b.type));
            return std.mem.order(u8, a.rdata, b.rdata);
        }

        fn lessThan(_: void, a: Proposal, b: Proposal) bool {
            return order(a, b) == .lt;
        }
    };

    /// Our data against the message's, both sorted.
    fn compareProposals(e: *const Engine, owner: Owner, m: *const Message, wire: []const u8) std.math.Order {
        var ours: [max_addresses]Proposal = undefined;
        var count: usize = 0;
        var srv: Rendered = undefined;
        if (owner == .host) {
            for (e.host.assigned()) |*a| {
                ours[count] = .{ .type = if (a.address == .ip4) .A else .AAAA, .rdata = a.address.slice() };
                count += 1;
            }
        } else {
            e.render(.{ .owner = owner, .index = Offered.srv }, &srv);
            ours[0] = .{ .type = .TXT, .rdata = e.offered[owner.slot()].txt };
            ours[1] = .{ .type = .SRV, .rdata = srv.rdata };
            count = 2;
        }
        std.mem.sort(Proposal, ours[0..count], {}, Proposal.lessThan);

        // Theirs in order, without storing them: each time the least one after the last.
        var held: [2]Scratch = undefined;
        var last: ?Proposal = null;
        for (0..count + 1) |i| {
            var least: ?Proposal = null;
            const keep = &held[i % 2].rdata;
            var s: Scratch = .{};
            var it = m.records();
            while (it.next(&s)) |item| {
                if (item.section != .authority or item.record.class != message.class_in or !name.eql(item.record.name, wire)) continue;
                const x: Proposal = .{ .type = item.record.type, .rdata = item.record.rdata };
                if (last) |l| if (x.order(l) != .gt) continue;
                if (least) |l| if (x.order(l) != .lt) continue;
                least = x;
                // Data that was expanded is overwritten by the next record.
                if (@intFromPtr(x.rdata.ptr) == @intFromPtr(&s.rdata)) {
                    @memcpy(keep[0..x.rdata.len], x.rdata);
                    least.?.rdata = keep[0..x.rdata.len];
                }
            }
            if (i == count) return if (least == null) .eq else .lt;
            const theirs = least orelse return .gt;
            const o = ours[i].order(theirs);
            if (o != .eq) return o;
            last = theirs;
        }
        return .eq;
    }

    /// Another host asks what we were about to ask, and knows no more than we do (section 7.3).
    /// Never twice in a row: others cannot keep us from asking.
    fn standIn(e: *Engine, now: i64, h: u32, q: *const message.Question) void {
        for (e.asked) |*a| {
            if (a.users == 0 or a.hash != h or a.type != q.type or a.differs == e.serial or a.skipped or a.refresh) continue;
            if (a.next > now + 500 or a.last + 500 > now or !name.eql(a.name.wireFormat(), q.name.wireFormat())) continue;
            a.skipped = true;
            a.next = now + a.interval;
            a.interval = @min(a.interval * 2, 3600_000);
        }
    }

    fn response(e: *Engine, now: i64, p: Packet, m: *const Message) void {
        if (p.source_port != port or (!p.multicast and !e.isSolicited(now, p, m))) {
            e.stats.strangers += 1;
            return;
        }
        var s: Scratch = .{};
        var looks: usize = max_looks;
        var it = m.records();
        while (it.next(&s)) |item| {
            const r = item.record;
            if (r.class != message.class_in or message.isPseudo(r.type)) continue;
            const h = e.cache.hash(r.name);
            e.hearOwn(now, h, r, p.multicast, &looks);
        }
        const source = e.cache.hash(p.source.slice());
        // First what is asked for, then what those records point to, in any order in the message.
        for ([_]?Type{ null, .PTR, .SRV }) |from| {
            it = m.records();
            while (it.next(&s)) |item| {
                const r = item.record;
                if (r.class != message.class_in or message.isPseudo(r.type)) continue;
                const h = e.cache.hash(r.name);
                const wanted = e.isWanted(h, r);
                if (from) |t| {
                    if (wanted) continue;
                    const useful = switch (r.type) {
                        .SRV, .TXT => t == .PTR,
                        .A, .AAAA => t == .SRV,
                        .NSEC => true,
                        else => false,
                    };
                    if (!useful or !e.cache.pointedTo(t, h, r.name)) continue;
                } else if (!wanted and !e.cache.holds(h, r)) continue;
                e.cache.store(now, r, h, source, wanted, e.random);
            }
        }
    }

    /// A unicast response has to come from this link and answer something that was just asked
    /// for unicast answers (sections 6 and 11). No router passes on a packet with 255 hops left.
    fn isSolicited(e: *const Engine, now: i64, p: Packet, m: *const Message) bool {
        if (!e.onLink(p.source) or (p.hops orelse 255) != 255 or !e.options.unicast) return false;
        var s: Scratch = .{};
        var it = m.records();
        while (it.next(&s)) |item| {
            const h = e.cache.hash(item.record.name);
            for (e.asked) |*q| if (now -| q.last_unicast <= 2000 and q.wants(h, item.record)) return true;
            if (e.host.claim.state == .probing and e.host.claim.hash == h) return true;
            for (e.offered) |*o| if (o.used and o.claim.state == .probing and o.claim.hash == h) return true;
        }
        return false;
    }

    fn isWanted(e: *const Engine, h: u32, r: Record) bool {
        for (e.asked) |*q| if (q.wants(h, r)) return true;
        return false;
    }

    /// A record in somebody's response that may concern one of our names.
    fn hearOwn(e: *Engine, now: i64, h: u32, r: Record, multicast: bool, looks: *usize) void {
        var i: usize = 0;
        while (i <= e.offered.len) : (i += 1) {
            const owner: Owner = @fromBackingInt(@intCast(i));
            if (owner != .host and !e.offered[owner.slot()].used) continue;
            const c = e.claimOf(owner);
            if (c.hash != h or r.ttl == 0 or c.conflicted == e.serial or (c.state != .probing and c.state != .live)) continue;
            const own = if (owner == .host) e.hostName() else e.offered[owner.slot()].type.instance(e.offered[owner.slot()].label.slice()) catch continue;
            if (!name.eql(own.wireFormat(), r.name) or !e.disagrees(owner, r, c.state)) continue;
            if (c.state == .probing) {
                e.lost(now, owner);
            } else {
                // Section 9: probe again; whoever answers first keeps the name.
                e.conflict(now, c);
                e.begin(now, owner, 0);
            }
        }
        if (!multicast) return;
        var refs: Refs = .{ .e = e };
        var x: Rendered = undefined;
        while (looks.* != 0) : (looks.* -= 1) {
            const ref = e.matching(&refs, h) orelse break;
            e.render(ref, &x);
            if (x.type != r.type or !name.eql(x.name.wireFormat(), r.name) or !message.sameData(x.type, x.rdata, r.rdata)) continue;
            const mine = e.mineOf(ref);
            if (r.ttl < x.ttl / 2) {
                // Others would forget it too soon, or at once (section 6.6).
                e.schedule(mine, now + e.random.intRangeAtMost(i64, 20, 120), null, false);
            } else if (r.ttl >= x.ttl and mine.due != never and !x.unique and e.claimOf(ref.owner).announcements == 0) {
                // Somebody has just sent our answer (section 7.4).
                mine.due = never;
            }
        }
    }

    /// Whether a record contradicts our unique records of that name. While we only propose the
    /// name, any other record there does.
    fn disagrees(e: *const Engine, owner: Owner, r: Record, state: State) bool {
        var refs: Refs = .{ .e = e, .owner = @backingInt(owner) };
        var x: Rendered = undefined;
        var same_type = false;
        while (refs.next()) |ref| {
            if (ref.owner != owner) break;
            // The records under this very name.
            if (owner == .host) {
                if (ref.index >= max_addresses and ref.index != Host.nsec) continue;
            } else if (ref.index > Offered.nsec) continue;
            e.render(ref, &x);
            if (x.type != r.type) continue;
            same_type = true;
            if (message.sameData(r.type, x.rdata, r.rdata)) return false;
        }
        if (owner == .host and (r.type == .A or r.type == .AAAA)) {
            for (e.host.elsewhere[0..e.host.elsewhere_count]) |*a| if (std.mem.eql(u8, a.slice(), r.rdata)) return false;
        }
        if (state == .probing) return true;
        return same_type and r.type != .NSEC;
    }

    // ---- sending ----

    /// The next message to send now, or null. `buf` holds at least `Options.payload` bytes.
    pub fn poll(e: *Engine, now: i64, buf: []u8) ?Outgoing {
        const out = buf[0..e.options.payload];
        if (e.farewells.items.len != 0) {
            const f = e.farewells.orderedRemove(0);
            defer e.gpa.free(f);
            @memcpy(out[0..f.len], f);
            return .{ .to = null, .bytes = out[0..f.len] };
        }
        e.tick(now);
        e.advance(now);
        if (e.sendProbes(now, out)) |b| return .{ .to = null, .bytes = b };
        for (&e.replies) |*r| if (r.at <= now) {
            defer r.* = .{};
            if (e.sendReply(now, r, out)) |b| return .{ .to = .{ .address = r.to, .port = r.port }, .bytes = b };
        };
        if (e.sendAnswers(now, out)) |b| return .{ .to = null, .bytes = b };
        if (e.sendQuery(now, out)) |b| return .{ .to = null, .bytes = b };
        return null;
    }

    /// When to call `poll` again if nothing arrives; null for never.
    pub fn nextWake(e: *const Engine) ?i64 {
        if (e.farewells.items.len != 0) return std.math.minInt(i64);
        var t: i64 = never;
        if (e.host.claim.state != .idle) t = @min(t, e.host.claim.at);
        if (e.host.claim.state == .live) for (e.offered) |*o| if (o.used) {
            t = @min(t, o.claim.at);
        };
        for (&e.replies) |*r| t = @min(t, r.at);
        for (&e.host.mine) |*m| t = @min(t, m.due);
        for (e.offered) |*o| if (o.used) for (&o.mine) |*m| {
            t = @min(t, m.due);
        };
        for (e.asked) |*q| t = @min(t, q.due());
        for (e.cache.entries.items) |*c| {
            if (c.dead) continue;
            if (c.listed) return std.math.minInt(i64);
            t = @min(t, c.expires);
            if (c.wanted) t = @min(t, c.refresh_at);
        }
        return if (t == never) null else t;
    }

    /// Expiry and refreshing of the cache.
    fn tick(e: *Engine, now: i64) void {
        if (e.cache.evicted) {
            // One of them may have been the answer that let a question rest.
            e.cache.evicted = false;
            for (e.asked) |*q| if (q.users != 0 and q.next == never) {
                q.next = now;
                q.interval = 1000;
            };
        }
        var i: usize = 0;
        while (i < e.cache.entries.items.len) {
            const c = &e.cache.entries.items[i];
            if (c.dead) {
                i += 1;
                continue;
            }
            if (c.expires <= now) {
                if (c.wanted) for (e.asked) |*q| if (q.next == never and q.wants(c.name_hash, c.record(now))) {
                    // The answer that let us stop asking is gone.
                    q.next = now + e.random.intRangeAtMost(i64, 20, 120);
                    q.interval = 1000;
                };
                c.listed = false;
                if (c.reported) {
                    c.dead = true;
                    i += 1;
                } else e.cache.remove(i);
                continue;
            }
            if (c.wanted and c.refresh_at <= now) {
                for (e.asked) |*q| if (q.wants(c.name_hash, c.record(now))) {
                    q.refresh = true;
                };
                // After a long pause several of the times have passed; one query does for all.
                while (c.refresh_at <= now) {
                    c.refreshes += 1;
                    if (c.refreshes > doubted) {
                        c.refresh_at = if (c.refreshes == doubted + 1) now + 3000 else never;
                    } else Cache.schedule(c, e.random);
                }
            }
            i += 1;
        }
    }

    fn sendProbes(e: *Engine, now: i64, out: []u8) ?[]const u8 {
        var w: Writer = .init(out);
        var sent: [32]Owner = undefined;
        var count: usize = 0;
        var room = out.len - 12;
        var i: usize = 0;
        while (i <= e.offered.len and count < sent.len) : (i += 1) {
            const owner: Owner = @fromBackingInt(@intCast(i));
            if (owner != .host and (!e.offered[owner.slot()].used or e.host.claim.state != .live)) continue;
            const c = e.claimOf(owner);
            if ((c.state != .waiting and c.state != .probing) or c.at > now) continue;
            // Questions come first in a message, so what follows is counted beforehand, uncompressed.
            const n = if (owner == .host) e.hostName() else e.offered[owner.slot()].type.instance(e.offered[owner.slot()].label.slice()) catch continue;
            const need = if (owner == .host)
                n.len + 4 + e.host.count * (12 + 16)
            else
                n.len + 4 + (12 + 6 + e.hostName().len) + (12 + e.offered[owner.slot()].txt.len);
            const extra: usize = if (count == 0) 0 else n.len;
            if (need + extra > room) continue;
            w.question(n.wireFormat(), .ANY, e.options.unicast) catch continue;
            room -= need + extra;
            sent[count] = owner;
            count += 1;
        }
        if (count == 0) return null;
        var r: Rendered = undefined;
        for (sent[0..count]) |owner| {
            var refs: Refs = .{ .e = e, .owner = @backingInt(owner) };
            while (refs.next()) |ref| {
                if (ref.owner != owner or ref.index >= @as(usize, if (owner == .host) max_addresses else Offered.nsec)) break;
                e.render(ref, &r);
                var x = r.record(r.ttl);
                x.flush = false;
                w.record(.authority, x) catch {};
            }
            const c = e.claimOf(owner);
            c.state = .probing;
            c.probes += 1;
            c.at = now + 250;
        }
        return w.finish(.{});
    }

    /// Everything that is due, and what those who ask will want next (RFC 6763 section 12).
    fn sendAnswers(e: *Engine, now: i64, out: []u8) ?[]const u8 {
        var w: Writer = .init(out);
        var sent: [64]Ref = undefined;
        var count: usize = 0;
        var r: Rendered = undefined;
        const stamp = e.newStamp();
        var refs: Refs = .{ .e = e };
        while (refs.next()) |ref| {
            const m = e.mineOf(ref);
            if (m.due > now) continue;
            if (!e.isLive(ref.owner) or (ref.owner != .host and ref.index == Offered.listing and !e.isFirstOfType(ref.owner))) {
                m.due = never;
                continue;
            }
            e.render(ref, &r);
            w.record(.answer, r.record(r.ttl)) catch {
                // One that does not fit even alone cannot be sent.
                if (!w.isEmpty()) break;
                m.due = never;
                continue;
            };
            m.due = never;
            m.last = now;
            m.packed_in = stamp;
            if (count < sent.len) {
                sent[count] = ref;
                count += 1;
            }
        }
        if (w.isEmpty()) return null;
        for (sent[0..count]) |ref| e.addRelated(&w, now, ref, stamp, null);
        return w.finish(.{ .response = true });
    }

    fn newStamp(e: *Engine) u32 {
        e.serial +%= 1;
        if (e.serial == 0) e.serial = 1;
        return e.serial;
    }

    /// Additional records, as far as there is room. `legacy` is the longest lifetime to give.
    fn addRelated(e: *Engine, w: *Writer, now: i64, ref: Ref, stamp: u32, reply: ?*const Reply) void {
        if (ref.owner == .host) {
            if (ref.index < max_addresses) e.addHost(w, now, stamp, reply);
            return;
        }
        switch (ref.index) {
            Offered.srv => {},
            Offered.pointer, Offered.first_subtype...Offered.first_subtype + max_subtypes - 1 => {
                e.addOne(w, now, .{ .owner = ref.owner, .index = Offered.srv }, stamp, reply);
                e.addOne(w, now, .{ .owner = ref.owner, .index = Offered.text }, stamp, reply);
            },
            else => return,
        }
        e.addHost(w, now, stamp, reply);
    }

    fn addHost(e: *Engine, w: *Writer, now: i64, stamp: u32, reply: ?*const Reply) void {
        // All addresses or none: a part of the set would replace the whole of it.
        if (w.buf.len - w.len < e.hostName().len + e.host.count * (12 + 16)) return;
        var four = false;
        var six = false;
        for (e.host.assigned(), 0..) |a, i| {
            if (a.address == .ip4) four = true else six = true;
            e.addOne(w, now, .{ .owner = .host, .index = @intCast(i) }, stamp, reply);
        }
        if (four != six) e.addOne(w, now, .{ .owner = .host, .index = Host.nsec }, stamp, reply);
    }

    fn addOne(e: *Engine, w: *Writer, now: i64, ref: Ref, stamp: u32, reply: ?*const Reply) void {
        const m = e.mineOf(ref);
        if (m.packed_in == stamp or (reply == null and now -| m.last < 1000)) return;
        var r: Rendered = undefined;
        e.render(ref, &r);
        w.record(.additional, forReply(&r, reply)) catch return;
        m.packed_in = stamp;
        if (reply == null) {
            m.last = now;
            m.due = never;
        }
    }

    /// Legacy resolvers get short lifetimes and no cache-flush bit (section 6.7).
    fn forReply(r: *const Rendered, reply: ?*const Reply) Record {
        var x = r.record(r.ttl);
        if (reply) |p| if (p.legacy != null) {
            x.ttl = @min(x.ttl, 10);
            x.flush = false;
        };
        return x;
    }

    fn sendReply(e: *Engine, now: i64, reply: *const Reply, out: []u8) ?[]const u8 {
        // A legacy resolver may have room for no more than 512 bytes.
        var w: Writer = .init(if (reply.legacy != null) out[0..512] else out);
        const stamp = e.newStamp();
        var truncated = false;
        if (reply.legacy) |q| {
            w.compress_srv = false;
            w.question(q.name.wireFormat(), q.type, false) catch return null;
        }
        var r: Rendered = undefined;
        for (reply.refs[0..reply.count]) |ref| {
            if (!e.isLive(ref.owner)) continue;
            e.render(ref, &r);
            w.record(.answer, forReply(&r, reply)) catch {
                if (reply.legacy != null) truncated = true else e.schedule(e.mineOf(ref), now, null, false);
                continue;
            };
            e.mineOf(ref).packed_in = stamp;
        }
        if (w.counts[1] == 0 and !truncated) return null;
        if (!truncated) for (reply.refs[0..reply.count]) |ref| {
            if (e.mineOf(ref).packed_in == stamp) e.addRelated(&w, now, ref, stamp, reply);
        };
        return w.finish(.{ .id = if (reply.legacy != null) reply.id else 0, .response = true, .truncated = truncated });
    }

    fn dropReplies(e: *Engine) void {
        for (&e.replies) |*r| r.* = .{};
    }

    fn sendQuery(e: *Engine, now: i64, out: []u8) ?[]const u8 {
        var w: Writer = .init(out);
        // The rest of a list of known answers comes before anything new.
        const continues = for (e.cache.entries.items) |*c| {
            if (c.listed) break true;
        } else false;
        if (!continues) {
            for (e.asked) |*q| {
                q.being_sent = false;
                if (q.due() > now) continue;
                if (!q.refresh and e.isSettled(now, q)) {
                    q.next = never;
                    continue;
                }
                const unicast = q.unicast and !q.refresh;
                w.question(q.name.wireFormat(), q.type, unicast) catch break;
                q.being_sent = true;
                q.last = now;
                q.skipped = false;
                if (unicast) q.last_unicast = now;
                q.unicast = false;
                if (!q.refresh or q.next <= now) {
                    q.next = now + q.interval;
                    q.interval = @min(q.interval * 2, 3600_000);
                }
                q.refresh = false;
            }
            if (w.isEmpty()) return null;
            for (e.cache.entries.items) |*c| {
                if (!c.wanted or c.flush or !c.isFresh(now)) continue;
                for (e.asked) |*q| if (q.being_sent and q.wants(c.name_hash, c.record(now))) {
                    c.listed = true;
                };
            }
        }
        var more = false;
        for (e.cache.entries.items) |*c| {
            if (!c.listed) continue;
            var r = c.record(now);
            r.flush = false;
            w.record(.answer, r) catch {
                // Larger than any packet of ours: let it be sent to us again.
                if (w.isEmpty()) c.listed = false else more = true;
                continue;
            };
            c.listed = false;
        }
        if (w.isEmpty()) return null;
        return w.finish(.{ .truncated = more });
    }

    /// A unique answer, or word that there is none, is the whole answer: ask again only when it
    /// gets old (section 5.2).
    fn isSettled(e: *const Engine, now: i64, q: *const Asked) bool {
        if (q.type == .ANY) return false;
        for (e.cache.entries.items) |*c| {
            if (c.dead or !c.flush or c.name_hash != q.hash or (c.expires -| now) * 5 <= c.ttl) continue;
            if (c.type != q.type and (c.type != .NSEC or message.nsecHas(c.rdata(), q.type) != false)) continue;
            if (name.eql(c.name(), q.name.wireFormat())) return true;
        }
        return false;
    }

    // ---- goodbye ----

    fn leaveHost(e: *Engine) void {
        e.leaveAddresses(&.{});
        e.host.changed = true;
    }

    /// Goodbye to the addresses that are not in `staying`.
    fn leaveAddresses(e: *Engine, staying: []const Assigned) void {
        var w: Farewell = .{ .e = e };
        for (e.host.assigned(), 0..) |a, i| {
            for (staying) |s| {
                if (s.address.eql(a.address)) break;
            } else {
                w.add(.{ .owner = .host, .index = @intCast(i) });
                w.add(.{ .owner = .host, .index = @intCast(i + max_addresses) });
            }
        }
        w.flush();
    }

    /// Records with lifetime zero (section 10.1), written at once because they are about to change.
    const Farewell = struct {
        e: *Engine,
        w: ?Writer = null,

        /// The list of service types is left alone: other hosts may have the same entry.
        fn addService(f: *Farewell, owner: Owner, own_name: bool) void {
            f.add(.{ .owner = owner, .index = Offered.pointer });
            for (0..f.e.offered[owner.slot()].subtype_count) |i| f.add(.{ .owner = owner, .index = @intCast(Offered.first_subtype + i) });
            if (!own_name) return;
            f.add(.{ .owner = owner, .index = Offered.srv });
            f.add(.{ .owner = owner, .index = Offered.text });
        }

        fn add(f: *Farewell, ref: Ref) void {
            var r: Rendered = undefined;
            f.e.render(ref, &r);
            for (0..2) |_| {
                if (f.w == null) f.w = .init(f.e.gpa.alloc(u8, f.e.options.payload) catch return);
                f.w.?.record(.answer, r.record(0)) catch {
                    f.flush();
                    continue;
                };
                return;
            }
        }

        /// Without memory nothing is sent, and the records expire by themselves.
        fn flush(f: *Farewell) void {
            var w = f.w orelse return;
            f.w = null;
            defer f.e.gpa.free(w.buf);
            if (w.isEmpty()) return;
            const bytes = f.e.gpa.dupe(u8, w.finish(.{ .response = true })) catch return;
            f.e.farewells.appendBounded(bytes) catch f.e.gpa.free(bytes);
        }
    };
};
