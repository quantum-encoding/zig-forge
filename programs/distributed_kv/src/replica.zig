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

const Write = struct { term: raft.Term, to: Token };
const Read = struct { ticket: raft.Read, to: Token, request: []u8, wall_ms: u64 };

pub const Replica = struct {
    gpa: Allocator,
    raft: raft.Raft,
    store: kv.Store,
    /// By the index they will have.
    writes: std.AutoArrayHashMapUnmanaged(raft.Index, Write) = .empty,
    reads: std.ArrayListUnmanaged(Read) = .empty,
    /// The last entry made only to let time pass.
    clock: struct { index: raft.Index = 0, term: raft.Term = 0, ms: u64 = 0 } = .{},
    /// The latest of the times that requests came with.
    wall_ms: u64 = 0,

    pub fn init(gpa: Allocator, config: raft.Config, storage: raft.Storage, restored: raft.Raft.Restored, now: u64) !Replica {
        return .{ .gpa = gpa, .raft = try .init(gpa, config, storage, restored, now), .store = .init(gpa, config.seed) };
    }

    pub fn deinit(self: *Replica) void {
        for (self.reads.items) |r| self.gpa.free(r.request);
        self.reads.deinit(self.gpa);
        self.writes.deinit(self.gpa);
        self.store.deinit();
        self.raft.deinit();
    }

    /// `wall_ms`: milliseconds since 1970. The reply comes during this call or during a later `flush`.
    pub fn request(self: *Replica, to: Token, bytes: []const u8, wall_ms: u64, replier: Replier) !void {
        const status: kv.Status = status: {
            const r = kv.Request.decode(bytes) catch break :status .invalid;
            if (r.op == .clock) break :status .invalid;
            if (self.raft.role != .leader) break :status .not_leader;
            if (self.writes.count() + self.reads.items.len >= max_waiting) break :status .busy;
            self.wall_ms = @max(self.wall_ms, wall_ms);
            if (r.isRead()) {
                self.reads.ensureUnusedCapacity(self.gpa, 1) catch break :status .busy;
                const copy = self.gpa.dupe(u8, bytes) catch break :status .busy;
                errdefer self.gpa.free(copy);
                return self.reads.append(self.gpa, .{ .ticket = try self.raft.read(), .to = to, .request = copy, .wall_ms = wall_ms });
            }
            self.writes.ensureUnusedCapacity(self.gpa, 1) catch break :status .busy;
            const index = self.propose(r, wall_ms) catch |err| switch (err) {
                error.LogFull => break :status .full,
                error.OutOfMemory => break :status .busy,
                else => |e| return e,
            };
            // What waited for this index before can't come any more.
            if (try self.writes.fetchPut(self.gpa, index, .{ .term = self.raft.term, .to = to })) |old|
                replier.reply(replier.ctx, old.value.to, .{ .status = .unknown });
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
            replier.reply(replier.ctx, w.value.to, if (w.value.term == c.entry.term)
                .{ .status = result.status, .version = result.version, .index = c.index }
            else
                .{ .status = .unknown, .leader = self.raft.leader });
        }
        if (self.raft.role != .leader and self.writes.count() > 0) {
            for (self.writes.values()) |w| replier.reply(replier.ctx, w.to, .{ .status = .unknown, .leader = self.raft.leader });
            self.writes.clearRetainingCapacity();
        }
        const clock_before = self.clock.index;
        var kept: usize = 0;
        var failed: ?anyerror = null;
        for (self.reads.items) |r| {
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
                    self.answerRead(r, replier);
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
        if (!self.store.isLate(r.wall_ms)) return null;
        if (self.clock.term != self.raft.term or self.clock.ms < r.wall_ms) {
            const index = try self.propose(.{ .op = .clock }, self.wall_ms);
            self.clock = .{ .index = index, .term = self.raft.term, .ms = self.wall_ms };
        }
        return self.clock.index;
    }

    fn answerRead(self: *Replica, r: Read, replier: Replier) void {
        const index = self.store.applied;
        const q = kv.Request.decode(r.request) catch return replier.reply(replier.ctx, r.to, .{ .status = .invalid });
        switch (q.op) {
            .get => |o| if (self.store.find(o.key)) |item|
                replier.reply(replier.ctx, r.to, .{ .status = .ok, .version = item.version, .index = index, .body = .{ .value = item.value } })
            else
                replier.reply(replier.ctx, r.to, .{ .status = .not_found, .index = index }),
            .list => |o| {
                var out: std.ArrayListUnmanaged(u8) = .empty;
                defer out.deinit(self.gpa);
                var after = o.after;
                for (0..o.limit) |_| {
                    const item = self.store.next(o.prefix, after) orelse break;
                    after = item.by_key.key;
                    if (out.items.len + after.len + 2 > max_list_bytes) break;
                    var len: [2]u8 = undefined;
                    std.mem.writeInt(u16, &len, @intCast(after.len), .little);
                    out.appendSlice(self.gpa, &len) catch return replier.reply(replier.ctx, r.to, .{ .status = .busy });
                    out.appendSlice(self.gpa, after) catch return replier.reply(replier.ctx, r.to, .{ .status = .busy });
                }
                replier.reply(replier.ctx, r.to, .{ .status = .ok, .index = index, .body = .{ .keys = out.items } });
            },
            else => replier.reply(replier.ctx, r.to, .{ .status = .invalid }),
        }
    }
};
