//! A client: one request after the other, to whichever node leads.
//!
//! When no answer comes the same request is asked again, also of other nodes, and is still carried out only once.
//! `error.Timeout` and `error.SessionLost` leave open whether it was; every other answer is certain.

const std = @import("std");
const kv = @import("kv.zig");
const wire = @import("wire.zig");
const net = @import("net.zig");
const secure = @import("secure.zig");
const replica = @import("replica.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    key: ?secure.Key = null,
    /// For one operation, all attempts together.
    timeout_ms: u64 = 10_000,
    /// For one node to answer.
    attempt_ms: u64 = 2_000,
};

pub const Value = struct {
    value: []u8,
    version: u64,

    pub fn deinit(v: Value, gpa: Allocator) void {
        gpa.free(v.value);
    }
};

const max_reply = 2 << 20;

pub const Error = error{ Timeout, SessionLost, LogFull, Invalid, OutOfMemory };

pub const Client = struct {
    gpa: Allocator,
    nodes: []Node,
    options: Options,
    at: usize = 0,
    conn: ?Conn = null,
    session: u64 = 0,
    number: u64 = 0,
    question: u64 = 0,
    message: std.ArrayListUnmanaged(u8) = .empty,

    const Node = struct { address: net.Address, id: ?u64 = null };
    const Conn = struct {
        fd: std.c.fd_t,
        channel: secure.Channel,
        in: std.ArrayListUnmanaged(u8) = .empty,
        used: usize = 0,
    };

    pub fn init(gpa: Allocator, addresses: []const net.Address, options: Options) error{ OutOfMemory, KeyNeeded, NoNodes }!Client {
        if (addresses.len == 0) return error.NoNodes;
        for (addresses) |a| if (options.key == null and !a.isLoopback()) return error.KeyNeeded;
        const nodes = try gpa.alloc(Node, addresses.len);
        for (nodes, addresses) |*n, a| n.* = .{ .address = a };
        return .{ .gpa = gpa, .nodes = nodes, .options = options };
    }

    pub fn deinit(self: *Client) void {
        self.hangUp();
        self.message.deinit(self.gpa);
        self.gpa.free(self.nodes);
    }

    // ---- operations ----

    /// Null: there is no such key.
    pub fn get(self: *Client, key: []const u8) Error!?Value {
        const r = try self.ask(.{ .get = .{ .key = key } });
        return switch (r.status) {
            .ok => switch (r.body) {
                .value => |v| .{ .value = try self.gpa.dupe(u8, v), .version = r.version },
                else => error.Invalid,
            },
            .not_found => null,
            else => error.Invalid,
        };
    }

    /// Returns the version. `ttl_ms` 0: it stays.
    pub fn set(self: *Client, key: []const u8, value: []const u8, ttl_ms: u64) Error!u64 {
        const r = try self.ask(.{ .set = .{ .ttl_ms = ttl_ms, .key = key, .value = value } });
        return if (r.status == .ok) r.version else error.Invalid;
    }

    /// False: there was no such key.
    pub fn delete(self: *Client, key: []const u8) Error!bool {
        const r = try self.ask(.{ .delete = .{ .key = key } });
        return switch (r.status) {
            .ok => true,
            .not_found => false,
            else => error.Invalid,
        };
    }

    pub const Cas = union(enum) { done: u64, other_version: u64 };

    /// Only if the key has this version; 0: only if there is no such key.
    pub fn cas(self: *Client, key: []const u8, version: u64, value: []const u8, ttl_ms: u64) Error!Cas {
        const r = try self.ask(.{ .cas = .{ .version = version, .ttl_ms = ttl_ms, .key = key, .value = value } });
        return switch (r.status) {
            .ok => .{ .done = r.version },
            .version => .{ .other_version = r.version },
            else => error.Invalid,
        };
    }

    /// Keys that begin with `prefix` and come after `after`, in order. There may be more than are returned, also
    /// when these are fewer than `limit`: ask again after the last, until none comes.
    pub fn list(self: *Client, prefix: []const u8, after: []const u8, limit: u32) Error![][]u8 {
        const r = try self.ask(.{ .list = .{ .limit = limit, .after = after, .prefix = prefix } });
        if (r.status != .ok or r.body != .keys) return error.Invalid;
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |k| self.gpa.free(k);
            out.deinit(self.gpa);
        }
        var it: wire.Keys = .init(r.body.keys);
        while (try it.next()) |k| {
            try out.ensureUnusedCapacity(self.gpa, 1);
            try out.append(self.gpa, try self.gpa.dupe(u8, k));
        }
        return out.toOwnedSlice(self.gpa);
    }

    pub fn freeList(self: *Client, keys: [][]u8) void {
        for (keys) |k| self.gpa.free(k);
        self.gpa.free(keys);
    }

    // ---- how ----

    /// The reply is valid until the next request.
    fn ask(self: *Client, op: kv.Request.Op) Error!replica.Reply {
        const until = net.monotonicMs() + self.options.timeout_ms;
        var request: kv.Request = .{ .op = op };
        if (!request.isRead()) {
            if (self.session == 0) {
                const r = try self.attempts(.{ .op = .open }, until);
                if (r.status != .ok or r.version == 0) return error.Invalid;
                self.session = r.version;
                self.number = 0;
            }
            self.number += 1;
            request.session = self.session;
            request.number = self.number;
        }
        const r = try self.attempts(request, until);
        switch (r.status) {
            .session => {
                self.session = 0;
                return error.SessionLost;
            },
            .full => return error.LogFull,
            .invalid, .old => return error.Invalid,
            else => return r,
        }
    }

    fn attempts(self: *Client, request: kv.Request, until: u64) Error!replica.Reply {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        request.encode(&out.writer) catch return error.Invalid;
        // Here, where it can still be said what is wrong with it.
        _ = kv.Request.decode(out.written()) catch return error.Invalid;
        var tried: usize = 0;
        // An attempt may have been carried out without saying so.
        var uncertain = false;
        // Longer after each round: a large value may need more than the first time on a slow way, however often it
        // is sent.
        var attempt = self.options.attempt_ms;
        while (true) {
            const now = net.monotonicMs();
            if (now >= until) return error.Timeout;
            const r = self.once(out.written(), @min(until, now +| attempt)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoAnswer => {
                    uncertain = true;
                    self.hangUp();
                    self.at = (self.at + 1) % self.nodes.len;
                    tried += 1;
                    if (tried % self.nodes.len == 0) {
                        attempt *|= 2;
                        net.pause(@min(until -| net.monotonicMs(), 100));
                    }
                    continue;
                },
            };
            switch (r.status) {
                .not_leader, .unknown, .busy, .full => {
                    // Of a full log a write that is in it already would still be told.
                    if (r.status == .full and !uncertain) return r;
                    if (r.status == .unknown) uncertain = true;
                    if (r.status == .not_leader or r.status == .unknown) self.follow(r.leader);
                    tried += 1;
                    if (tried % self.nodes.len == 0) net.pause(@min(until -| net.monotonicMs(), 50));
                },
                else => return r,
            }
        }
    }

    fn follow(self: *Client, leader: ?u64) void {
        var next = (self.at + 1) % self.nodes.len;
        if (leader) |id| for (self.nodes, 0..) |n, i| {
            if (n.id == id) next = i;
        };
        if (next == self.at) return;
        self.hangUp();
        self.at = next;
    }

    fn hangUp(self: *Client) void {
        if (self.conn) |*x| {
            _ = std.c.close(x.fd);
            x.in.deinit(self.gpa);
            std.crypto.secureZero(u8, std.mem.asBytes(&x.channel));
            self.conn = null;
        }
    }

    fn once(self: *Client, request: []const u8, until: u64) error{ NoAnswer, OutOfMemory }!replica.Reply {
        if (self.conn == null) try self.callNode(until);
        const x = &self.conn.?;
        self.question += 1;
        var id: [8]u8 = undefined;
        std.mem.writeInt(u64, &id, self.question, .little);
        self.message.clearRetainingCapacity();
        x.channel.seal(self.gpa, &self.message, &.{ &id, request }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.NoAnswer,
        };
        try writeAll(x.fd, self.message.items, until);
        while (true) {
            const f = (x.channel.open(x.in.items[x.used..], max_reply) catch return error.NoAnswer) orelse {
                std.mem.copyForwards(u8, x.in.items, x.in.items[x.used..]);
                x.in.items.len -= x.used;
                x.used = 0;
                try x.in.ensureUnusedCapacity(self.gpa, 64 * 1024);
                x.in.items.len += try readSome(x.fd, x.in.unusedCapacitySlice(), until);
                continue;
            };
            x.used += f.used;
            if (f.message.len < 8) return error.NoAnswer;
            // An answer to a question that was given up.
            if (!std.mem.eql(u8, f.message[0..8], &id)) continue;
            return wire.decodeReply(f.message[8..]) catch error.NoAnswer;
        }
    }

    fn callNode(self: *Client, until: u64) error{NoAnswer}!void {
        const n = &self.nodes[self.at];
        const fd = net.connect(n.address) orelse return error.NoAnswer;
        errdefer _ = std.c.close(fd);
        if (!net.wait(fd, true, until -| net.monotonicMs()) or !net.connected(fd)) return error.NoAnswer;
        const secret = secure.Secret.from(net.random(32)) catch return error.NoAnswer;
        const mine = (secure.Hello{ .role = .client, .id = 0, .public = secret.public }).bytes();
        try writeAll(fd, &mine, until);
        var theirs: [secure.hello_size]u8 = undefined;
        var have: usize = 0;
        while (have < theirs.len) have += try readSome(fd, theirs[have..], until);
        const h = secure.Hello.parse(&theirs) catch return error.NoAnswer;
        n.id = h.id;
        self.conn = .{ .fd = fd, .channel = secure.Channel.init(self.options.key orelse secure.no_key, secret, &mine, &theirs, true) catch return error.NoAnswer };
    }

    fn writeAll(fd: std.c.fd_t, bytes: []const u8, until: u64) error{NoAnswer}!void {
        var done: usize = 0;
        while (done < bytes.len) {
            done += (net.write(fd, bytes[done..]) catch return error.NoAnswer) orelse {
                if (!net.wait(fd, true, until -| net.monotonicMs())) return error.NoAnswer;
                continue;
            };
        }
    }

    fn readSome(fd: std.c.fd_t, into: []u8, until: u64) error{NoAnswer}!usize {
        while (true) {
            if (net.read(fd, into) catch return error.NoAnswer) |n| return n;
            if (!net.wait(fd, false, until -| net.monotonicMs())) return error.NoAnswer;
        }
    }
};
