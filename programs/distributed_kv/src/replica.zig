//! A node without sockets: Raft, its log, the keys, and the requests that wait for them.

const std = @import("std");
const raft = @import("raft.zig");
const wal = @import("wal.zig");
const kv = @import("kv.zig");
const Allocator = std.mem.Allocator;

pub const Reply = struct {
    status: kv.Status,
    /// Of the key, or of what was done; 0 if there is none.
    version: u64 = 0,
    /// The state this was read from, or made: the entry carried out last.
    index: u64 = 0,
    leader: ?raft.NodeId = null,
    body: union(enum) {
        none,
        value: []const u8,
        /// Keys, each with its length (2 bytes) before it.
        keys: []const u8,
    } = .none,
};

/// Who asked; given back with the reply.
pub const Token = u64;

pub const Replier = struct {
    ctx: *anyopaque,
    /// The reply is valid during the call only.
    reply: *const fn (ctx: *anyopaque, to: Token, r: Reply) void,
};

pub const max_waiting = 100_000;
const max_list_bytes = 1 << 20;

const Id = struct { session: u64, number: u64 };
const Write = struct { term: raft.Term, to: Token, id: Id };
/// `at`: the time when it could first be answered.
const Read = struct { ticket: raft.Read, to: Token, request: []u8, at: ?u64 = null };

pub const Replica = struct {
    gpa: Allocator,
    raft: raft.Raft,
    store: kv.Store,
    /// By the index they will have.
    writes: std.AutoArrayHashMapUnmanaged(raft.Index, Write) = .empty,
    /// Where in the log a request is that waits.
    waiting: std.AutoHashMapUnmanaged(Id, raft.Index) = .empty,
    reads: std.ArrayListUnmanaged(Read) = .empty,
    /// The last entry made only to let time pass.
    clock: struct { index: raft.Index = 0, term: raft.Term = 0, ms: u64 = 0 } = .{},
    /// There is more to answer, at the next `flush`.
    more: bool = false,
    /// Messages with entries that this version doesn't know.
    unreadable: u64 = 0,

    pub fn init(gpa: Allocator, config: raft.Config, storage: raft.Storage, restored: raft.Raft.Restored, now: u64) !Replica {
        return .{ .gpa = gpa, .raft = try .init(gpa, config, storage, restored, now), .store = .init(gpa, config.seed) };
    }

    pub fn deinit(self: *Replica) void {
        for (self.reads.items) |r| self.gpa.free(r.request);
        self.reads.deinit(self.gpa);
        self.writes.deinit(self.gpa);
        self.waiting.deinit(self.gpa);
        self.store.deinit();
        self.raft.deinit();
    }

    /// As `Raft.step`. An entry that could not be carried out is not taken: committed, it would end this node.
    pub fn step(self: *Replica, m: raft.Message) !void {
        if (m.body == .append) for (m.body.append.entries) |e| {
            if (e.kind != .command) continue;
            const known = e.data.len >= 8 and if (kv.Request.decode(e.data[8..])) |r| !r.isRead() else |_| false;
            if (known) continue;
            self.unreadable += 1;
            return;
        };
        return self.raft.step(m);
    }

    /// `wall_ms`: milliseconds since 1970. The reply comes during this call or during a later `flush`.
    pub fn request(self: *Replica, to: Token, bytes: []const u8, wall_ms: u64, replier: Replier) !void {
        const status: kv.Status = status: {
            const r = kv.Request.decode(bytes) catch break :status .invalid;
            if (r.op == .clock) break :status .invalid;
            if (self.raft.role != .leader) break :status .not_leader;
            if (self.writes.count() + self.reads.items.len >= max_waiting) break :status .busy;
            self.raft.wall_ms = wall_ms;
            if (r.isRead()) {
                self.reads.ensureUnusedCapacity(self.gpa, 1) catch break :status .busy;
                const copy = self.gpa.dupe(u8, bytes) catch break :status .busy;
                errdefer self.gpa.free(copy);
                return self.reads.append(self.gpa, .{ .ticket = try self.raft.read(), .to = to, .request = copy });
            }
            // What is carried out is committed, whoever leads now.
            if (self.store.done(r)) |d|
                return replier.reply(replier.ctx, to, .{ .status = d.status, .version = d.version, .index = self.store.applied });
            const id: Id = .{ .session = r.session, .number = r.number };
            if (r.op != .open) if (self.waiting.get(id)) |index| {
                // Sent again: one entry is enough.
                const w = self.writes.getPtr(index).?;
                replier.reply(replier.ctx, w.to, .{ .status = .unknown });
                w.to = to;
                return;
            };
            self.writes.ensureUnusedCapacity(self.gpa, 1) catch break :status .busy;
            self.waiting.ensureUnusedCapacity(self.gpa, 1) catch break :status .busy;
            const time = self.raft.clusterTime() orelse break :status .busy;
            const index = self.propose(r, time) catch |err| switch (err) {
                // It may be in the log already, from another attempt.
                error.LogFull => break :status if (self.store.applied < self.raft.lastIndex()) .busy else .full,
                error.OutOfMemory => break :status .busy,
                else => |e| return e,
            };
            // What waited for this index before can't come any more.
            if (try self.writes.fetchPut(self.gpa, index, .{ .term = self.raft.term, .to = to, .id = id })) |old| {
                _ = self.waiting.remove(old.value.id);
                replier.reply(replier.ctx, old.value.to, .{ .status = .unknown });
            }
            if (r.op != .open) try self.waiting.put(self.gpa, id, index);
            return;
        };
        replier.reply(replier.ctx, to, .{ .status = status, .leader = self.raft.leader });
    }

    fn propose(self: *Replica, r: kv.Request, wall_ms: u64) !raft.Index {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        w.writer.writeInt(u64, wall_ms, .little) catch return error.OutOfMemory;
        r.encode(&w.writer) catch return error.OutOfMemory;
        return (try self.raft.propose(w.written())).index;
    }

    /// Durable first, then messages, then what is committed, then replies. An error ends the node.
    pub fn flush(self: *Replica, sender: raft.Sender, replier: Replier) !void {
        while (try self.flushOnce(sender, replier)) {}
    }

    /// True if there is more to do at once.
    fn flushOnce(self: *Replica, sender: raft.Sender, replier: Replier) !bool {
        try self.raft.flush(sender);
        while (self.raft.committed()) |c| {
            const result: kv.Result = switch (c.entry.kind) {
                .noop => noop: {
                    self.store.applied = c.index;
                    break :noop .{ .status = .ok };
                },
                .command => try self.store.apply(c.index, c.entry.data),
            };
            const w = self.writes.fetchSwapRemove(c.index) orelse continue;
            _ = self.waiting.remove(w.value.id);
            replier.reply(replier.ctx, w.value.to, if (w.value.term == c.entry.term)
                .{ .status = result.status, .version = result.version, .index = c.index }
            else
                .{ .status = .unknown, .leader = self.raft.leader });
        }
        if (self.raft.role != .leader and self.writes.count() > 0) {
            for (self.writes.values()) |w| replier.reply(replier.ctx, w.to, .{ .status = .unknown, .leader = self.raft.leader });
            self.writes.clearRetainingCapacity();
            self.waiting.clearRetainingCapacity();
        }
        const clock_before = self.clock.index;
        var kept: usize = 0;
        var failed: ?anyerror = null;
        var listed: usize = 0;
        self.more = false;
        for (self.reads.items) |*read| {
            if (read.at == null and self.raft.readable(read.ticket) == .ready) read.at = self.raft.clusterTime();
            const r = read.*;
            switch (self.raft.readable(r.ticket)) {
                .waiting => {
                    self.reads.items[kept] = r;
                    kept += 1;
                    continue;
                },
                .lost => replier.reply(replier.ctx, r.to, .{ .status = .not_leader, .leader = self.raft.leader }),
                .ready => if (self.passTime(r)) |may| {
                    if (may) |index| {
                        self.reads.items[kept] = r;
                        self.reads.items[kept].ticket.index = index;
                        kept += 1;
                        continue;
                    }
                    // Long lists take their time, and nobody else is served meanwhile; who asks for a key goes first.
                    if (listed >= max_list_bytes and r.request[0] == @intFromEnum(kv.Request.Tag.list)) {
                        self.more = true;
                        self.reads.items[kept] = r;
                        kept += 1;
                        continue;
                    }
                    listed += self.answerRead(r, replier);
                } else |err| switch (err) {
                    error.LogFull => replier.reply(replier.ctx, r.to, .{ .status = .full }),
                    error.OutOfMemory => replier.reply(replier.ctx, r.to, .{ .status = .busy }),
                    else => failed = err,
                },
            }
            self.gpa.free(r.request);
        }
        self.reads.items.len = kept;
        if (failed) |err| return err;
        return self.clock.index != clock_before;
    }

    /// If a key has ended by the time of this read, that has to be said in the log first: otherwise a leader whose
    /// clock is behind would show it again. Returns the entry to wait for.
    fn passTime(self: *Replica, r: Read) !?raft.Index {
        const at = r.at orelse return error.OutOfMemory;
        if (!self.store.isLate(at)) return null;
        if (self.clock.term != self.raft.term or self.clock.ms < at) {
            const index = try self.propose(.{ .op = .clock }, at);
            self.clock = .{ .index = index, .term = self.raft.term, .ms = at };
        }
        return self.clock.index;
    }

    /// Returns how much a list was.
    fn answerRead(self: *Replica, r: Read, replier: Replier) usize {
        const index = self.store.applied;
        const no: Reply = .{ .status = .busy };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.gpa);
        const answer: Reply = answer: {
            const q = kv.Request.decode(r.request) catch break :answer .{ .status = .invalid };
            switch (q.op) {
                .get => |o| break :answer if (self.store.find(o.key)) |item|
                    .{ .status = .ok, .version = item.version, .index = index, .body = .{ .value = item.value } }
                else
                    .{ .status = .not_found, .index = index },
                .list => |o| {
                    var after = o.after;
                    for (0..o.limit) |_| {
                        const item = self.store.next(o.prefix, after) orelse break;
                        after = item.by_key.key;
                        if (out.items.len + after.len + 2 > max_list_bytes) break;
                        var len: [2]u8 = undefined;
                        std.mem.writeInt(u16, &len, @intCast(after.len), .little);
                        out.appendSlice(self.gpa, &len) catch break :answer no;
                        out.appendSlice(self.gpa, after) catch break :answer no;
                    }
                    break :answer .{ .status = .ok, .index = index, .body = .{ .keys = out.items } };
                },
                else => break :answer .{ .status = .invalid },
            }
        };
        replier.reply(replier.ctx, r.to, answer);
        return out.items.len;
    }
};
