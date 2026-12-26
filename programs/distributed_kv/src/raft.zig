//! Raft without input or output: messages and the time go in, messages and committed entries come out.
//!
//! The caller hands every message to `step` and the time to `tick`, then calls `flush`: that makes the storage
//! durable first and sends what depends on it afterwards. `committed` gives the entries to carry out, in order.
//!
//! After Ongaro and Ousterhout, "In Search of an Understandable Consensus Algorithm", with a vote before the vote
//! (section 9.6 of Ongaro's thesis), a leader that steps down when no majority answers, and reads confirmed by a
//! round of messages (6.4). The members are fixed. Peers are believed: Raft doesn't protect from a member that lies,
//! but none can make this code leave its own memory, or give up what is committed here.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const NodeId = u64;
pub const Term = u64;
/// The first entry is 1; 0 is before all.
pub const Index = u64;

/// Far from where adding one could overflow.
pub const max_term: Term = 1 << 62;
pub const max_nodes = 15;

pub const Kind = enum(u8) {
    /// What a leader begins its term with.
    noop = 0,
    command = 1,
};

pub const Entry = struct {
    term: Term,
    kind: Kind,
    data: []const u8,

    /// About what one costs in memory, on the disk and on the wire.
    pub const overhead = 32;

    pub fn cost(e: Entry) usize {
        return overhead + e.data.len;
    }
};

pub const Message = struct {
    from: NodeId,
    to: NodeId,
    term: Term,
    body: Body,

    pub const Body = union(enum) {
        vote: Vote,
        vote_answer: VoteAnswer,
        append: Append,
        append_answer: AppendAnswer,
        /// A long message is coming in: the sender is alive, and so is the receiver.
        receiving,
    };
    pub const Vote = struct {
        last_index: Index,
        last_term: Term,
        /// Only asks whether a vote would be given; the term is the one it would be.
        pre: bool,
    };
    pub const VoteAnswer = struct { granted: bool, pre: bool };
    pub const Append = struct {
        prev_index: Index,
        prev_term: Term,
        commit: Index,
        round: u64,
        /// What the receiver has said in this term that it has.
        confirmed: Index = 0,
        entries: []const Entry,
    };
    pub const AppendAnswer = struct {
        ok: bool,
        /// Up to where the logs are the same; if not ok, up to where they may be.
        match: Index,
        round: u64,
        /// The sender's clock, in milliseconds since 1970.
        wall_ms: u64 = 0,
    };
};

/// What has to survive a crash. Nothing has to be durable before `sync` returns.
pub const Storage = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        state: *const fn (ctx: *anyopaque, term: Term, vote: ?NodeId) anyerror!void,
        /// Entries from `first` on; what was there and behind it is gone.
        append: *const fn (ctx: *anyopaque, first: Index, entries: []const Entry) anyerror!void,
        sync: *const fn (ctx: *anyopaque) anyerror!void,
    };
};

pub const Sender = struct {
    ctx: *anyopaque,
    /// The message is valid during the call only. It may be lost.
    send: *const fn (ctx: *anyopaque, message: Message) void,
};

pub const Config = struct {
    id: NodeId,
    /// All members, this one included.
    nodes: []const NodeId,
    heartbeat_ms: u32 = 100,
    /// An election begins after this long without a leader, or up to twice as long.
    election_ms: u32 = 1000,
    /// Entries in one message, unless a single one is larger.
    max_append_bytes: usize = 1 << 20,
    /// `propose` refuses more. The log is never shortened.
    max_log_bytes: usize = 256 << 20,
    seed: u64,
};

pub const Role = enum { follower, candidate, leader };

const Peer = struct {
    id: NodeId,
    next: Index = 1,
    match: Index = 0,
    round: u64 = 0,
    granted: bool = false,
    /// Something is to be sent at the next flush.
    due: bool = false,
    /// Entries are on their way: no more until the answer, or until none came for an election's time.
    waiting: bool = false,
    /// When they left, or were last known to come in.
    moving: u64 = 0,
    sent: Index = 0,
    /// When it last answered this leader.
    heard: u64 = 0,
    /// Its clock less this node's `now`; it may be behind.
    ahead: ?u64 = null,
};

/// A read may be answered when this says so.
pub const Read = struct { term: Term, round: u64, index: Index };

pub const Raft = struct {
    gpa: Allocator,
    config: Config,
    storage: Storage,
    random: std.Random.DefaultPrng,

    // As in the storage.
    term: Term,
    vote: ?NodeId,
    log: std.ArrayListUnmanaged(Entry),
    log_bytes: usize,

    dirty: bool = false,
    /// The storage failed. What it holds is unknown, so this node may say nothing more.
    failed: bool = false,
    reason: ?anyerror = null,

    role: Role = .follower,
    leader: ?NodeId = null,
    /// As a candidate: only asking whether there would be votes.
    pre: bool = false,
    commit: Index = 0,
    applied: Index = 0,

    peers: [max_nodes]Peer = undefined,
    peer_count: usize = 0,
    outbox: std.ArrayListUnmanaged(Message) = .empty,

    now: u64,
    /// This node's clock that others go by, too: set by the caller, and may jump.
    wall_ms: u64 = 0,
    deadline: u64,
    next_heartbeat: u64 = 0,
    /// When a leader was last heard.
    heard_leader: ?u64 = null,

    round: u64 = 0,
    round_sent: bool = true,
    /// When this node last said that a long message is coming in.
    said_receiving: u64 = 0,
    /// The entry this leader began its term with.
    term_start: Index = 0,

    /// A node that refused what it had confirmed; for the user to look at.
    lost_by: ?NodeId = null,
    /// The end of the log was damaged, and nothing came since: it may be shorter than this node has said.
    lost_end: bool,

    /// Messages that no member who follows the rules sends.
    violations: u64 = 0,

    /// What the storage held. Takes the entries, which `gpa` owns, unless it fails.
    pub const Restored = struct { term: Term = 0, vote: ?NodeId = null, log: std.ArrayListUnmanaged(Entry) = .empty, lost_end: bool = false };

    pub fn init(gpa: Allocator, config: Config, storage: Storage, restored: Restored, now: u64) error{InvalidConfig}!Raft {
        if (config.nodes.len == 0 or config.nodes.len > max_nodes or config.heartbeat_ms == 0 or config.election_ms / 2 < config.heartbeat_ms) return error.InvalidConfig;
        var self: Raft = .{
            .gpa = gpa,
            .config = config,
            .storage = storage,
            .random = .init(config.seed),
            .term = restored.term,
            .vote = restored.vote,
            .log = restored.log,
            .log_bytes = 0,
            .lost_end = restored.lost_end,
            .now = now,
            .deadline = 0,
        };
        var found = false;
        for (config.nodes, 0..) |id, i| {
            for (config.nodes[0..i]) |other| if (other == id) return error.InvalidConfig;
            if (id == config.id) {
                found = true;
                continue;
            }
            self.peers[self.peer_count] = .{ .id = id };
            self.peer_count += 1;
        }
        if (!found) return error.InvalidConfig;
        for (self.log.items) |e| self.log_bytes += e.cost();
        self.resetDeadline();
        // Nobody has to be waited for.
        if (self.peer_count == 0) self.deadline = now;
        return self;
    }

    pub fn deinit(self: *Raft) void {
        for (self.log.items) |e| self.gpa.free(e.data);
        self.log.deinit(self.gpa);
        self.outbox.deinit(self.gpa);
    }

    pub fn lastIndex(self: *const Raft) Index {
        return self.log.items.len;
    }

    fn termAt(self: *const Raft, index: Index) Term {
        return if (index == 0) 0 else self.log.items[@intCast(index - 1)].term;
    }

    fn lastTerm(self: *const Raft) Term {
        return self.termAt(self.lastIndex());
    }

    fn majority(self: *const Raft) usize {
        return (self.peer_count + 1) / 2 + 1;
    }

    fn peerOf(self: *Raft, id: NodeId) ?*Peer {
        for (self.peers[0..self.peer_count]) |*p| if (p.id == id) return p;
        return null;
    }

    fn resetDeadline(self: *Raft) void {
        self.deadline = self.now + self.config.election_ms + self.random.random().uintLessThan(u32, self.config.election_ms);
    }

    // ---- storage ----

    fn stored(self: *Raft, result: anyerror!void) error{StorageFailed}!void {
        result catch |err| {
            self.failed = true;
            self.reason = err;
            return error.StorageFailed;
        };
    }

    fn setState(self: *Raft, term: Term, vote: ?NodeId) error{StorageFailed}!void {
        self.dirty = true;
        try self.stored(self.storage.vtable.state(self.storage.ctx, term, vote));
        self.term = term;
        self.vote = vote;
    }

    /// Entries from `first` on, copied. Either all are taken or nothing has changed.
    fn append(self: *Raft, first: Index, entries: []const Entry) error{ OutOfMemory, StorageFailed }!void {
        std.debug.assert(first > self.commit and first <= self.lastIndex() + 1);
        const keep: usize = @intCast(first - 1);
        try self.log.ensureTotalCapacity(self.gpa, keep + entries.len);
        const copies = try self.gpa.alloc(Entry, entries.len);
        defer self.gpa.free(copies);
        var made: usize = 0;
        errdefer for (copies[0..made]) |e| self.gpa.free(e.data);
        for (entries, copies) |e, *to| {
            to.* = .{ .term = e.term, .kind = e.kind, .data = try self.gpa.dupe(u8, e.data) };
            made += 1;
        }
        self.dirty = true;
        try self.stored(self.storage.vtable.append(self.storage.ctx, first, copies));
        for (self.log.items[keep..]) |e| {
            self.log_bytes -= e.cost();
            self.gpa.free(e.data);
        }
        self.log.items.len = keep;
        for (copies) |e| {
            self.log.appendAssumeCapacity(e); // zig-lens-ignore: ASSUME-CAPACITY made above
            self.log_bytes += e.cost();
        }
    }

    // ---- roles ----

    fn follow(self: *Raft, leader: ?NodeId) void {
        self.role = .follower;
        self.pre = false;
        self.leader = leader;
    }

    fn campaign(self: *Raft, pre: bool) !void {
        self.resetDeadline();
        if (self.term + 1 >= max_term) return self.follow(null);
        // One message for each peer, or this election doesn't take place.
        try self.outbox.ensureUnusedCapacity(self.gpa, self.peer_count);
        if (!pre) try self.setState(self.term + 1, self.config.id);
        self.role = .candidate;
        self.pre = pre;
        self.leader = null;
        for (self.peers[0..self.peer_count]) |*p| {
            p.granted = false;
            try self.outbox.append(self.gpa, .{
                .from = self.config.id,
                .to = p.id,
                .term = if (pre) self.term + 1 else self.term,
                .body = .{ .vote = .{ .last_index = self.lastIndex(), .last_term = self.lastTerm(), .pre = pre } },
            });
        }
        try self.countVotes();
    }

    fn countVotes(self: *Raft) error{ OutOfMemory, StorageFailed }!void {
        var votes: usize = 1;
        for (self.peers[0..self.peer_count]) |p| votes += @intFromBool(p.granted);
        if (votes < self.majority()) return;
        if (self.pre) return self.campaign(false);
        // Without its first entry a leader could commit nothing: then rather no leader.
        self.append(self.lastIndex() + 1, &.{.{ .term = self.term, .kind = .noop, .data = "" }}) catch |err| {
            self.follow(null);
            return err;
        };
        self.role = .leader;
        self.leader = self.config.id;
        self.term_start = self.lastIndex();
        for (self.peers[0..self.peer_count]) |*p| p.* = .{ .id = p.id, .next = self.term_start, .due = true, .heard = self.now };
        self.round += 1;
        self.next_heartbeat = self.now + self.config.heartbeat_ms;
        // A leader waits for its peers from here on.
        self.deadline = self.now + self.config.election_ms;
    }

    /// `now` is in milliseconds of a clock that doesn't go back.
    pub fn tick(self: *Raft, now: u64) !void {
        if (self.failed) return error.StorageFailed;
        self.now = @max(self.now, now);
        if (self.role != .leader) {
            if (self.now >= self.deadline) try self.campaign(true);
            return;
        }
        if (self.now >= self.deadline) {
            var there: usize = 1;
            for (self.peers[0..self.peer_count]) |p| there += @intFromBool(p.heard + self.config.election_ms >= self.now);
            if (there < self.majority()) {
                self.follow(null);
                return self.resetDeadline();
            }
            self.deadline = self.now + self.config.election_ms / 2;
        }
        if (self.now >= self.next_heartbeat) {
            self.next_heartbeat = self.now + self.config.heartbeat_ms;
            for (self.peers[0..self.peer_count]) |*p| {
                p.due = true;
                // Sent again before it can have arrived, it would only fill a slow way.
                if (self.now >= p.moving + self.config.election_ms) p.waiting = false;
            }
        }
    }

    // ---- messages ----

    fn violation(self: *Raft) void {
        self.violations += 1;
    }

    fn answer(self: *Raft, to: NodeId, term: Term, body: Message.Body) !void {
        try self.outbox.append(self.gpa, .{ .from = self.config.id, .to = to, .term = term, .body = body });
    }

    /// An error other than `StorageFailed` means that the message counts as lost.
    pub fn step(self: *Raft, m: Message) !void {
        if (self.failed) return error.StorageFailed;
        const peer = self.peerOf(m.from) orelse return self.violation();
        if (m.to != self.config.id or m.term == 0 or m.term > max_term) return self.violation();
        switch (m.body) {
            .vote => |v| if (v.pre) return self.preVote(m, v),
            // The answer to a question in the next term leaves this one as it is.
            .vote_answer => |v| if (v.pre and v.granted) {
                if (self.role != .candidate or !self.pre or m.term != self.term + 1) return;
                peer.granted = true;
                return self.countVotes();
            },
            else => {},
        }
        if (m.term > self.term) {
            const was_leader = self.role == .leader;
            try self.setState(m.term, null);
            self.follow(null);
            if (was_leader) self.resetDeadline();
        }
        switch (m.body) {
            .vote => |v| {
                const free = self.vote == null or self.vote.? == m.from;
                const granted = m.term == self.term and free and self.upToDate(v);
                if (granted) {
                    if (self.vote == null) try self.setState(self.term, m.from);
                    self.resetDeadline();
                }
                try self.answer(m.from, self.term, .{ .vote_answer = .{ .granted = granted, .pre = false } });
            },
            .vote_answer => |v| {
                if (v.pre or !v.granted or m.term != self.term or self.role != .candidate or self.pre) return;
                peer.granted = true;
                try self.countVotes();
            },
            .append => |a| try self.appended(m, a),
            .receiving => {
                if (m.term != self.term or self.role != .leader) return;
                peer.heard = self.now;
                peer.moving = self.now;
            },
            .append_answer => |a| {
                if (m.term != self.term) return;
                if (self.role != .leader) return;
                if (a.round > self.round or (a.ok and a.match > self.lastIndex())) return self.violation();
                peer.heard = self.now;
                peer.ahead = a.wall_ms -% self.now;
                peer.round = @max(peer.round, a.round);
                // The answer to an empty message says nothing about entries on their way.
                if (!a.ok or a.match >= peer.sent) peer.waiting = false;
                if (a.ok) {
                    peer.match = @max(peer.match, a.match);
                    peer.next = @max(peer.next, peer.match + 1);
                } else {
                    if (a.match < peer.match) {
                        // Late, or it has lost the end of its log. How much of it is as here is known no more.
                        peer.match = 0;
                        self.lost_by = peer.id;
                    }
                    peer.next = @max(peer.match + 1, @min(peer.next, a.match +| 1));
                }
                if (peer.next <= self.lastIndex() and !peer.waiting) peer.due = true;
            },
        }
    }

    fn upToDate(self: *const Raft, v: Message.Vote) bool {
        return v.last_term > self.lastTerm() or (v.last_term == self.lastTerm() and v.last_index >= self.lastIndex());
    }

    fn preVote(self: *Raft, m: Message, v: Message.Vote) !void {
        const led = self.role == .leader or (self.heard_leader != null and self.now - self.heard_leader.? < self.config.election_ms);
        const granted = m.term > self.term and !led and self.upToDate(v);
        try self.answer(m.from, if (granted) m.term else self.term, .{ .vote_answer = .{ .granted = granted, .pre = true } });
    }

    fn appended(self: *Raft, m: Message, a: Message.Append) !void {
        if (m.term < self.term) return self.answer(m.from, self.term, .{ .append_answer = .{ .ok = false, .match = 0, .round = 0, .wall_ms = self.wall_ms } });
        if (self.role == .leader or (self.leader != null and self.leader.? != m.from)) return self.violation();
        if (!valid(m.term, a)) return self.violation();
        // Nothing is taken from a log within a term. So this one is an older copy, and what else it has forgotten
        // nobody can tell: a vote, or an entry that counted.
        if (a.confirmed > self.lastIndex() and !self.lost_end) return self.stored(error.OlderLog);
        self.follow(m.from);
        self.heard_leader = self.now;
        self.resetDeadline();

        if (a.prev_index > self.lastIndex() or self.termAt(a.prev_index) != a.prev_term) {
            // A committed entry is the same everywhere.
            if (a.prev_index <= self.commit) return self.violation();
            var may = @min(a.prev_index - 1, self.lastIndex());
            // All of a term that differs is passed over at once.
            while (may > self.commit and self.termAt(may) > a.prev_term) may -= 1;
            return self.answer(m.from, self.term, .{ .append_answer = .{ .ok = false, .match = may, .round = a.round, .wall_ms = self.wall_ms } });
        }
        const end = a.prev_index + a.entries.len;
        var at = a.prev_index;
        while (at < end and at < self.lastIndex() and self.termAt(at + 1) == a.entries[@intCast(at - a.prev_index)].term) at += 1;
        if (at < end) {
            if (at < self.commit) return self.violation();
            try self.append(at + 1, a.entries[@intCast(at - a.prev_index)..]);
        }
        // Behind `end` there may be entries that the leader doesn't have.
        self.commit = @max(self.commit, @min(a.commit, end));
        try self.answer(m.from, self.term, .{ .append_answer = .{ .ok = true, .match = end, .round = a.round, .wall_ms = self.wall_ms } });
    }

    fn valid(term: Term, a: Message.Append) bool {
        if (a.prev_index > 1 << 48 or a.prev_term > term or (a.prev_index == 0) != (a.prev_term == 0)) return false;
        var last = @max(a.prev_term, 1);
        for (a.entries) |e| {
            if (e.term < last or e.term > term) return false;
            last = e.term;
        }
        return true;
    }

    /// Only when all of the own log is durable, since it counts.
    fn advance(self: *Raft) void {
        var have: [max_nodes]Index = undefined;
        have[0] = self.lastIndex();
        for (self.peers[0..self.peer_count], have[1..][0..self.peer_count]) |p, *h| h.* = p.match;
        const all = have[0 .. self.peer_count + 1];
        std.mem.sort(Index, all, {}, std.sort.desc(Index));
        const index = all[self.majority() - 1];
        // Entries of earlier terms are committed only along with one of this term (5.4.2).
        if (index <= self.commit or self.termAt(index) != self.term) return;
        self.commit = index;
        for (self.peers[0..self.peer_count]) |*p| p.due = true;
    }

    /// Makes durable what has to be, then sends. Nothing leaves this node before.
    pub fn flush(self: *Raft, sender: Sender) !void {
        if (self.failed) return error.StorageFailed;
        if (self.dirty) {
            try self.stored(self.storage.vtable.sync(self.storage.ctx));
            self.dirty = false;
        }
        if (self.role == .leader) self.advance();
        for (self.outbox.items) |m| sender.send(sender.ctx, m);
        self.outbox.clearRetainingCapacity();
        if (self.role != .leader) return;
        for (self.peers[0..self.peer_count]) |*p| {
            if (!p.due) continue;
            p.due = false;
            var entries: []const Entry = &.{};
            if (!p.waiting) {
                const from: usize = @intCast(p.next - 1);
                var to = from;
                var bytes: usize = 0;
                while (to < self.log.items.len) : (to += 1) {
                    bytes += self.log.items[to].cost();
                    if (to > from and bytes > self.config.max_append_bytes) break;
                }
                entries = self.log.items[from..to];
                p.waiting = entries.len > 0;
                p.moving = self.now;
                p.sent = to;
            }
            sender.send(sender.ctx, .{
                .from = self.config.id,
                .to = p.id,
                .term = self.term,
                .body = .{ .append = .{
                    .prev_index = p.next - 1,
                    .prev_term = self.termAt(p.next - 1),
                    .commit = self.commit,
                    .round = self.round,
                    .confirmed = p.match,
                    .entries = entries,
                } },
            });
        }
        self.round_sent = true;
    }

    // ---- for the user ----

    /// A part of a message from this node came in. A large one may take longer than the patience of an election.
    pub fn receiving(self: *Raft, from: NodeId) !void {
        if (self.role != .follower or self.leader == null or self.leader.? != from) return;
        self.heard_leader = self.now;
        self.resetDeadline();
        if (self.now < self.said_receiving + self.config.heartbeat_ms) return;
        self.said_receiving = self.now;
        try self.answer(from, self.term, .receiving);
    }

    /// The way to this node is a new one: what was on the old one is lost.
    pub fn reconnected(self: *Raft, id: NodeId) void {
        const p = self.peerOf(id) orelse return;
        p.waiting = false;
        p.due = self.role == .leader;
    }

    const max_skew_ms = 5000;

    /// The time for the log: this node's, but no further from the others' than clocks may differ, so that one clock
    /// that jumps moves nothing. Null while not enough of them are known.
    pub fn clusterTime(self: *const Raft) ?u64 {
        if (self.role != .leader) return null;
        var all: [max_nodes]u64 = undefined;
        all[0] = self.wall_ms;
        var n: usize = 1;
        for (self.peers[0..self.peer_count]) |p| if (p.ahead) |a| {
            all[n] = a +% self.now;
            n += 1;
        };
        if (n < self.majority()) return null;
        std.mem.sort(u64, all[0..n], {}, std.sort.asc(u64));
        // Of all but the smaller half of the nodes one isn't ahead. A time in the log that is too late can't be
        // taken back; one that is too early can wait.
        const other = all[n - 1 - (self.peer_count + 1) / 2];
        return std.math.clamp(self.wall_ms, other -| max_skew_ms, other +| max_skew_ms);
    }

    /// The command is carried out when the entry with this index and term is committed. If another takes the index,
    /// it never will be.
    pub fn propose(self: *Raft, data: []const u8) error{ NotLeader, LogFull, OutOfMemory, StorageFailed }!struct { index: Index, term: Term } {
        if (self.failed) return error.StorageFailed;
        if (self.role != .leader) return error.NotLeader;
        const e: Entry = .{ .term = self.term, .kind = .command, .data = data };
        if (self.log_bytes + e.cost() > self.config.max_log_bytes) return error.LogFull;
        try self.append(self.lastIndex() + 1, &.{e});
        for (self.peers[0..self.peer_count]) |*p| p.due = p.due or !p.waiting;
        return .{ .index = self.lastIndex(), .term = self.term };
    }

    /// The next entry to carry out.
    pub fn committed(self: *Raft) ?struct { index: Index, entry: Entry } {
        if (self.applied >= self.commit) return null;
        self.applied += 1;
        return .{ .index = self.applied, .entry = self.log.items[@intCast(self.applied - 1)] };
    }

    pub fn read(self: *Raft) error{NotLeader}!Read {
        if (self.role != .leader) return error.NotLeader;
        if (self.round_sent) {
            self.round += 1;
            self.round_sent = false;
            for (self.peers[0..self.peer_count]) |*p| p.due = true;
        }
        // Until something of this term is committed, a leader may not know all that is.
        return .{ .term = self.term, .round = self.round, .index = @max(self.commit, self.term_start) };
    }

    /// Ready: what is carried out here includes all that was confirmed before `read`.
    pub fn readable(self: *const Raft, r: Read) enum { waiting, ready, lost } {
        if (self.role != .leader or self.term != r.term) return .lost;
        var there: usize = 1;
        for (self.peers[0..self.peer_count]) |p| there += @intFromBool(p.round >= r.round);
        return if (there >= self.majority() and self.applied >= r.index) .ready else .waiting;
    }
};
