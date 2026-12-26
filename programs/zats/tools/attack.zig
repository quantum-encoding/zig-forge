//! attack core|bytes|store|streams SECONDS [SEED]
//!
//! core:    clients that subscribe, publish and leave, their bytes cut anywhere and mixed; who
//!          gets what is compared with a model that looks at every subscription.
//! bytes:   commands of the protocol and of the JetStream API, damaged, with memory that runs
//!          out; nothing may stop the server, leak, or take more than its limits.
//! store:   the file store against a map, with its log cut, damaged and opened again.
//! streams: a stream and its consumers against a model of what is kept, given and answered.
//!
//! Says its seed first; the same seed does the same again.

const std = @import("std");
const zats = @import("zats");
const Random = std.Random;

pub const std_options: std.Options = .{ .log_level = .err };

const gpa_config: std.heap.DebugAllocatorConfig = .{ .enable_memory_limit = true, .stack_trace_frames = 0 };
const Gpa = std.heap.DebugAllocator(gpa_config);

fn monotonic() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("attack core|bytes|store|streams SECONDS [SEED]\n", .{});
        std.process.exit(2);
    }
    const seconds = try std.fmt.parseInt(u64, args[2], 10);
    const first = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else monotonic();
    const one: *const fn (std.mem.Allocator, Random) anyerror!u64 =
        if (std.mem.eql(u8, args[1], "core")) core else if (std.mem.eql(u8, args[1], "bytes")) bytes else if (std.mem.eql(u8, args[1], "store")) store else if (std.mem.eql(u8, args[1], "streams")) streams else return error.NoSuchAttack;

    const end = monotonic() + seconds * 1000;
    var rounds: u64 = 0;
    var things: u64 = 0;
    var next_word = monotonic();
    while (monotonic() < end) : (rounds += 1) {
        const seed = first +% rounds;
        var prng: Random.DefaultPrng = .init(seed);
        var gpa: Gpa = .init;
        gpa.requested_memory_limit = 512 << 20;
        things += one(gpa.allocator(), prng.random()) catch |err| {
            std.debug.print("{s}: seed {d}: {t}\n", .{ args[1], seed, err });
            return err;
        };
        if (gpa.deinit() != .ok) {
            std.debug.print("{s}: seed {d}: memory is left\n", .{ args[1], seed });
            return error.Leak;
        }
        if (monotonic() >= next_word) {
            std.debug.print("{s}: from seed {d}, {d} rounds, {d} things checked\n", .{ args[1], first, rounds + 1, things });
            next_word += 30_000;
        }
    }
    std.debug.print("{s}: from seed {d}, {d} rounds, {d} things checked, nothing found\n", .{ args[1], first, rounds, things });
}

const tokens = [_][]const u8{ "a", "b", "c", "dd", "*x", "x>" };

fn someSubject(r: Random, buf: []u8, pattern: bool) []const u8 {
    return makeSubject(r, buf, pattern) catch @panic("the buffer is too small");
}

fn makeSubject(r: Random, buf: []u8, pattern: bool) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const n = r.intRangeAtMost(usize, 1, 4);
    for (0..n) |i| {
        if (i > 0) try w.writeByte('.');
        const kind = r.uintLessThan(u8, 10);
        if (pattern and kind == 0 and i == n - 1) {
            try w.writeByte('>');
        } else if (pattern and kind < 4) {
            try w.writeByte('*');
        } else try w.writeAll(tokens[r.uintLessThan(usize, if (kind == 9) tokens.len else 3)]);
    }
    return w.buffered();
}

/// Of the model's own: not the server's.
fn fits(pattern: []const u8, subject: []const u8) bool {
    const p_end = std.mem.indexOfScalar(u8, pattern, '.') orelse pattern.len;
    const s_end = std.mem.indexOfScalar(u8, subject, '.') orelse subject.len;
    if (std.mem.eql(u8, pattern, ">")) return true;
    if (!std.mem.eql(u8, pattern[0..p_end], "*") and !std.mem.eql(u8, pattern[0..p_end], subject[0..s_end])) return false;
    if (p_end == pattern.len or s_end == subject.len) return p_end == pattern.len and s_end == subject.len;
    return fits(pattern[p_end + 1 ..], subject[s_end + 1 ..]);
}

// ---- core ----

const ModelSub = struct { sid: u32, pattern: []const u8, group: ?u8, given: u64 = 0, max: u64 = 0 };
const Want = struct { client: usize, sid: u32, payload: u64 };
const ModelClient = struct {
    conn: *zats.ClientConnection,
    subs: std.ArrayListUnmanaged(ModelSub) = .empty,
    /// Said, and not yet given to the server.
    out: std.ArrayListUnmanaged(u8) = .empty,
    echo: bool,
};

fn core(gpa: std.mem.Allocator, r: Random) !u64 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server = try zats.NatsServer.init(gpa, .{ .max_payload = 1000 });
    defer server.deinit();

    var clients: [6]ModelClient = undefined;
    for (&clients) |*c| c.* = try newClient(&server, r);
    // What each connection has to get, by payload; groups are looked at apart.
    var single: std.AutoArrayHashMapUnmanaged(Want, u32) = .empty;
    const GroupWant = struct { payload: u64, group: u8 };
    var grouped: std.AutoArrayHashMapUnmanaged(GroupWant, []Want) = .empty;
    var n_payload: u64 = 0;
    var checked: u64 = 0;

    for (0..r.intRangeAtMost(usize, 20, 400)) |_| {
        const ci = r.uintLessThan(usize, clients.len);
        const c = &clients[ci];
        var line: [200]u8 = undefined;
        var buf: [60]u8 = undefined;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        switch (r.uintLessThan(u8, 20)) {
            0...6 => {
                const pattern = try arena.dupe(u8, someSubject(r, &buf, true));
                const sid = r.uintLessThan(u32, 12);
                const group: ?u8 = if (r.uintLessThan(u8, 3) == 0) 'g' + r.uintLessThan(u8, 2) else null;
                try out.appendSlice(arena, if (group) |g|
                    try std.fmt.bufPrint(&line, "SUB {s} {c} {d}\r\n", .{ pattern, g, sid })
                else
                    try std.fmt.bufPrint(&line, "sub\t{s}  {d}\r\n", .{ pattern, sid }));
                for (c.subs.items) |s| {
                    if (s.sid == sid) break;
                } else try c.subs.append(arena, .{ .sid = sid, .pattern = pattern, .group = group });
            },
            7...8 => {
                const sid = r.uintLessThan(u32, 12);
                const max = r.uintLessThan(u64, 4);
                try out.appendSlice(arena, if (max > 0)
                    try std.fmt.bufPrint(&line, "UNSUB {d} {d}\r\n", .{ sid, max })
                else
                    try std.fmt.bufPrint(&line, "UNSUB {d}\r\n", .{sid}));
                for (c.subs.items, 0..) |*s, i| if (s.sid == sid) {
                    s.max = max;
                    if (max <= s.given) _ = c.subs.swapRemove(i);
                    break;
                };
            },
            9 => {
                c.conn.fail("", 0);
                c.conn.sent(c.conn.pending());
                server.sweep(0);
                c.* = try newClient(&server, r);
                // What it had not read went with it.
                var i = single.count();
                while (i > 0) {
                    i -= 1;
                    if (single.keys()[i].client == ci) single.swapRemoveAt(i);
                }
            },
            else => {
                const subject = someSubject(r, &buf, false);
                n_payload += 1;
                try out.appendSlice(arena, try std.fmt.bufPrint(&line, "PUB {s} {d}\r\n{d:0>20}", .{ subject, 20 + n_payload % 3, n_payload }));
                try out.appendSlice(arena, "\r\n\r\n"[0 .. n_payload % 3 + 2]);
                // A payload may hold what looks like the end of a line.
                if (n_payload % 3 > 0) @memcpy(out.items[out.items.len - 2 ..], "\r\n");
                var groups: [2]std.ArrayListUnmanaged(Want) = .{ .empty, .empty };
                for (&clients, 0..) |*to, ti| {
                    if (ti == ci and !c.echo) continue;
                    var i = to.subs.items.len;
                    while (i > 0) {
                        i -= 1;
                        const s = &to.subs.items[i];
                        if (!fits(s.pattern, subject)) continue;
                        const want: Want = .{ .client = ti, .sid = s.sid, .payload = n_payload };
                        if (s.group) |g| {
                            try groups[g - 'g'].append(arena, want);
                            continue;
                        }
                        try single.put(arena, want, 1);
                        s.given += 1;
                        if (s.max > 0 and s.given >= s.max) _ = to.subs.swapRemove(i);
                    }
                }
                for (&groups, 0..) |*g, gi| {
                    if (g.items.len > 0) try grouped.put(arena, .{ .payload = n_payload, .group = 'g' + @as(u8, @intCast(gi)) }, g.items);
                }
            },
        }
        // In pieces of any size, each alone in memory that is as long as it is.
        var rest: []const u8 = out.items;
        while (rest.len > 0) {
            const n = if (r.boolean()) rest.len else r.intRangeAtMost(usize, 1, rest.len);
            const piece = try gpa.dupe(u8, rest[0..n]);
            defer gpa.free(piece);
            server.receive(c.conn, piece, 0);
            rest = rest[n..];
        }
        if (c.conn.state != .ready) return error.ThrownOut;
        if (r.uintLessThan(u8, 3) > 0 and grouped.count() == 0) continue;
        for (&clients, 0..) |*to, ti| {
            var got: []const u8 = to.conn.out.items[to.conn.out_start..];
            while (got.len > 0) {
                const one = zats.parse(got) catch return error.BadAnswer;
                got = got[one.bytes_consumed..];
                const m = switch (one.command) {
                    .msg => |m| m,
                    else => return error.OtherAnswer,
                };
                const want: Want = .{ .client = ti, .sid = try std.fmt.parseInt(u32, m.sid, 10), .payload = try std.fmt.parseInt(u64, m.payload[0..20], 10) };
                if (m.payload.len != 20 + want.payload % 3) return error.OtherLength;
                checked += 1;
                if (single.swapRemove(want)) continue;
                for ([_]u8{ 'g', 'h' }) |g| {
                    const list = grouped.get(.{ .payload = want.payload, .group = g }) orelse continue;
                    const hit = for (list) |x| {
                        if (std.meta.eql(x, want)) break true;
                    } else false;
                    if (!hit) continue;
                    _ = grouped.swapRemove(.{ .payload = want.payload, .group = g });
                    // The model learns who was chosen.
                    for (to.subs.items, 0..) |*s, i| if (s.sid == want.sid) {
                        s.given += 1;
                        if (s.max > 0 and s.given >= s.max) _ = to.subs.swapRemove(i);
                        break;
                    };
                    break;
                } else return error.NotWanted;
            }
            to.conn.sent(to.conn.pending());
        }
        if (single.count() + grouped.count() > 0) {
            return error.NotGiven;
        }
    }
    return checked;
}

fn newClient(server: *zats.NatsServer, r: Random) !ModelClient {
    const conn = try server.addConnection(-1, 0);
    conn.sent(conn.pending());
    const echo = r.boolean();
    server.receive(conn, if (echo) "CONNECT {\"verbose\":false}\r\n" else "CONNECT {\"echo\":false}\r\n", 0);
    return .{ .conn = conn, .echo = echo };
}

// ---- bytes ----

/// Says no now and then.
const Failing = struct {
    child: std.mem.Allocator,
    r: Random,
    one_in: u32 = 0,

    fn allocator(self: *Failing) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn no(self: *Failing) bool {
        return self.one_in > 0 and self.r.uintLessThan(u32, self.one_in) == 0;
    }
    fn alloc(p: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Failing = @ptrCast(@alignCast(p));
        return if (self.no()) null else self.child.rawAlloc(len, a, ra);
    }
    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Failing = @ptrCast(@alignCast(p));
        return (len < m.len or !self.no()) and self.child.rawResize(m, a, len, ra);
    }
    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Failing = @ptrCast(@alignCast(p));
        return if (self.no()) null else self.child.rawRemap(m, a, len, ra);
    }
    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Failing = @ptrCast(@alignCast(p));
        self.child.rawFree(m, a, ra);
    }
};

const numbers = [_][]const u8{ "0", "1", "-1", "2", "5", "100", "1000000000", "2147483647", "2147483648", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "18446744073709551615", "18446744073709551616", "1e3", "1.5", "null", "\"x\"", "[]", "" };
const words = [_][]const u8{
    "subjects",         "name",    "max_msgs",        "max_bytes",      "max_age",       "max_msg_size", "storage",  "retention",   "discard",
    "duplicate_window", "no_ack",  "deliver_subject", "deliver_policy", "opt_start_seq", "ack_policy",   "ack_wait", "max_deliver", "max_ack_pending",
    "filter_subject",   "config",  "batch",           "seq",            "last_by_subj",  "filter",       "offset",   "headers",     "no_responders",
    "echo",             "verbose", "headers_only",    "durable_name",
};
const values = [_][]const u8{ "\"memory\"", "\"file\"", "\"limits\"", "\"none\"", "\"all\"", "\"explicit\"", "\"new\"", "\"old\"", "\"last\"", "\"by_start_sequence\"", "true", "false", "\"a\"", "\"a.>\"", "\"s.*\"", "\"d\"", "\"S1\"", "[\"s.*\"]", "[\"a.>\",\"b\"]", "[\">\"]", "{}" };

fn pick(r: Random, list: []const []const u8) []const u8 {
    return list[r.uintLessThan(usize, list.len)];
}

fn json(w: *std.Io.Writer, r: Random, depth: u8) !void {
    try w.writeByte('{');
    for (0..r.uintLessThan(usize, 5)) |i| {
        if (i > 0) try w.writeByte(',');
        const word = pick(r, &words);
        try w.print("\"{s}\":", .{word}); // zig-lens-ignore: JSON-IN-FMT damaged JSON is wanted here
        if (depth == 0 and r.uintLessThan(u8, 4) == 0) try json(w, r, 1) else try w.writeAll(pick(r, if (r.boolean()) &numbers else &values));
    }
    try w.writeByte('}');
}

fn command(w: *std.Io.Writer, r: Random) !void {
    var buf: [100]u8 = undefined;
    var body_buf: [2000]u8 = undefined;
    var body: std.Io.Writer = .fixed(&body_buf);
    const streams_ = [_][]const u8{ "S0", "S1", "S2" };
    const consumers = [_][]const u8{ "c0", "c1", "c2" };
    switch (r.uintLessThan(u8, 24)) {
        0...2 => return w.print("SUB {s} {d}\r\n", .{ someSubject(r, &buf, true), r.uintLessThan(u8, 9) }),
        3 => return w.print("SUB {s} g {s}\r\n", .{ pick(r, &.{ "d", ">", "$JS.>", "s.*", "_R" }), pick(r, &numbers) }),
        4 => return w.print("UNSUB {d} {s}\r\n", .{ r.uintLessThan(u8, 9), pick(r, &numbers) }),
        5 => return w.writeAll(pick(r, &.{ "PING\r\n", "PONG\r\n", "+OK\r\n", "-ERR 'x'\r\n", "INFO {}\r\n", "\r\n", "MSG a 1 0\r\n\r\n" })),
        6 => {
            try w.writeAll("CONNECT ");
            try json(w, r, 0);
            return w.writeAll("\r\n");
        },
        7...10 => {
            try body.splatByteAll('p', r.uintLessThan(usize, 300));
            try w.print("PUB {s} {s}{d}\r\n{s}\r\n", .{ pick(r, &.{ "s.a", "s.b", "a.b.c", "b", "d" }), pick(r, &.{ "", "_R " }), body.end, body.buffered() });
            return;
        },
        11 => {
            const h = pick(r, &.{ "NATS/1.0\r\nNats-Msg-Id: 1\r\n\r\n", "NATS/1.0\r\nNats-Msg-Id:2\r\n\r\n", "NATS/1.0\r\n\r\n", "", "\r\n", "Nats-Msg-Id: 1" });
            return w.print("HPUB s.a _R {d} {d}\r\n{s}xy\r\n", .{ h.len, h.len + 2, h });
        },
        12, 13 => {
            const acks = [_][]const u8{ "", "+ACK", "-NAK", "-NAK {\"delay\":5}", "+WPI", "+NXT", "+TERM", "?" };
            const a = pick(r, &acks);
            return w.print("PUB $JS.ACK.{s}.{s}.{d}.{d}.{d}.{s}.0 {d}\r\n{s}\r\n", .{ pick(r, &streams_), pick(r, &consumers), r.uintLessThan(u8, 3), r.uintLessThan(u8, 30), r.uintLessThan(u8, 30), pick(r, &numbers), a.len, a });
        },
        else => {},
    }
    const s = pick(r, &streams_);
    const c = pick(r, &consumers);
    const subject = switch (r.uintLessThan(u8, 14)) {
        0, 1 => try std.fmt.bufPrint(&buf, "STREAM.CREATE.{s}", .{s}),
        2, 3 => try std.fmt.bufPrint(&buf, "CONSUMER.CREATE.{s}.{s}", .{ s, c }),
        4, 5, 6 => try std.fmt.bufPrint(&buf, "CONSUMER.MSG.NEXT.{s}.{s}", .{ s, c }),
        7 => try std.fmt.bufPrint(&buf, "STREAM.MSG.{s}.{s}", .{ pick(r, &.{ "GET", "DELETE" }), s }),
        8 => try std.fmt.bufPrint(&buf, "STREAM.PURGE.{s}", .{s}),
        9 => if (r.uintLessThan(u8, 4) == 0) try std.fmt.bufPrint(&buf, "STREAM.DELETE.{s}", .{s}) else "STREAM.LIST",
        10 => if (r.uintLessThan(u8, 3) == 0) try std.fmt.bufPrint(&buf, "CONSUMER.DELETE.{s}.{s}", .{ s, c }) else "STREAM.NAMES",
        11 => try std.fmt.bufPrint(&buf, "CONSUMER.{s}.{s}", .{ pick(r, &.{ "LIST", "NAMES" }), s }),
        12 => try std.fmt.bufPrint(&buf, "CONSUMER.INFO.{s}.{s}", .{ s, c }),
        else => pick(r, &.{ "INFO", "STREAM.CREATE.", "STREAM.CREATE.a.b", "CONSUMER.CREATE.S1", "CONSUMER.CREATE..", "CONSUMER.MSG.NEXT.S1", "X" }),
    };
    switch (r.uintLessThan(u8, 6)) {
        0 => {},
        1 => try body.writeAll(pick(r, &numbers)),
        2 => if (std.mem.startsWith(u8, subject, "STREAM.C")) {
            // zig-lens-ignore: JSON-IN-FMT only names of this file go in
            try body.print("{{\"subjects\":[\"{s}\"],\"max_msgs\":{d},\"storage\":\"{s}\"}}", .{ pick(r, &.{ "s.*", "a.>", "b" }), r.uintLessThan(u8, 20), pick(r, &.{ "file", "memory" }) });
        } else try body.writeAll("{\"deliver_subject\":\"d\"}"),
        else => try json(&body, r, 0),
    }
    try w.print("PUB $JS.API.{s} {s}{d}\r\n{s}\r\n", .{ subject, pick(r, &.{ "", "_R ", "_R ", "d ", "s.a ", "$JS.API.STREAM.LIST " }), body.end, body.buffered() });
}

fn bytes(gpa: std.mem.Allocator, r: Random) !u64 {
    const dir = try Dir.init(gpa);
    defer dir.deinit(gpa);
    var failing: Failing = .{ .child = gpa, .r = r };
    const config: zats.ServerConfig = .{ .max_payload = 4000, .max_control_line = 512, .max_pending_bytes = 20_000, .max_total_pending_bytes = 60_000, .max_connections = 8 };
    var server = try zats.NatsServer.init(failing.allocator(), config);
    defer server.deinit();
    const js_config: zats.JetStreamConfig = .{ .store_dir = dir.path, .max_memory = 200_000, .max_storage = 200_000, .max_streams = 3, .max_consumers = 5 };
    try server.enableJetStream(js_config);
    if (r.boolean()) failing.one_in = r.intRangeAtMost(u32, 20, 2000);

    var clock: i64 = 0;
    for (0..r.intRangeAtMost(usize, 50, 1500)) |_| {
        if (server.connections.count() < 3 or r.uintLessThan(u8, 60) == 0) {
            const c = server.addConnection(-1, clock) catch continue;
            if (r.uintLessThan(u8, 4) > 0) server.receive(c, "CONNECT {\"headers\":true,\"no_responders\":true}\r\nSUB _R 1\r\nSUB d 2\r\n", clock);
        }
        const all = server.connections.values();
        const c = all[r.uintLessThan(usize, all.len)];
        var buf: [5000]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| command(&w, r) catch break;
        const text = w.buffered();
        if (r.uintLessThan(u8, 12) == 0 and text.len > 0) for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            text[r.uintLessThan(usize, text.len)] = if (r.boolean()) r.int(u8) else "\r\n .>*0919$"[r.uintLessThan(usize, 11)];
        };
        const cut = if (r.uintLessThan(u8, 5) == 0) r.uintAtMost(usize, text.len) else text.len;
        for ([2][]u8{ text[0..cut], text[cut..] }) |part| {
            const own = try gpa.dupe(u8, part);
            defer gpa.free(own);
            server.receive(c, own, clock);
        }
        switch (r.uintLessThan(u8, 30)) {
            0 => clock += r.uintLessThan(u16, 60_000),
            1 => server.sweep(clock),
            2 => server.tick(zats.stream.getNowNs() + @as(i64, r.uintLessThan(u32, 1000)) * std.time.ns_per_s),
            3...12 => for (server.connections.values()) |x| x.sent(r.uintAtMost(usize, x.pending())),
            else => {},
        }
        for (server.connections.values()) |x| {
            // The message begun, and the error behind it, may be above the limit.
            if (x.pending() > config.max_pending_bytes + config.max_payload + 2000) return error.TooMuchWaits;
        }
        const js = server.jetstream.?;
        var sum: @TypeOf(js.used) = .{};
        var it = js.streams.valueIterator();
        while (it.next()) |s| {
            sum.memory += s.*.counted.memory;
            sum.storage += s.*.counted.storage;
        }
        if (!std.meta.eql(sum, js.used)) return error.MiscountedStreams;
        if (js.used.memory > js_config.max_memory + 100_000) return error.TooMuchMemory;
        if (js.used.storage > js_config.max_storage + 100_000) return error.TooMuchStorage;
        if (js.consumers.count() > 5 or js.streams.count() > 3) return error.TooMany;
    }
    failing.one_in = 0;
    // Only what was understood and done counts.
    return server.jetstream.?.api_total - server.jetstream.?.api_errors;
}

// ---- store ----

/// Outside of the repository; its files are gone when a round ends.
const Dir = struct {
    path: [:0]u8,

    fn init(gpa: std.mem.Allocator) !Dir {
        const Count = struct {
            var n: u32 = 0;
        };
        Count.n += 1;
        const base = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/zats-attack-{d}-{d}", .{ base, std.c.getpid(), Count.n }, 0);
        if (std.c.mkdir(path.ptr, 0o700) != 0) return error.MakeDirFailed;
        return .{ .path = path };
    }
    fn deinit(d: Dir, gpa: std.mem.Allocator) void {
        clear(gpa, d.path);
        gpa.free(d.path);
    }
    fn clear(gpa: std.mem.Allocator, path: [:0]const u8) void {
        if (std.c.unlink(path.ptr) == 0) return;
        if (std.c.opendir(path.ptr)) |dir| {
            defer _ = std.c.closedir(dir);
            while (std.c.readdir(dir)) |e| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ path, name }, 0) catch return;
                defer gpa.free(child);
                clear(gpa, child);
            }
        }
        _ = std.c.rmdir(path.ptr);
    }
};

const Kept = struct { subject: []const u8, headers: ?[]const u8, data: []const u8, time: i64 };

fn sameMessage(gpa: std.mem.Allocator, s: zats.store.MessageStore, seq: u64, want: Kept) !void {
    const m = s.load(seq) orelse return error.Missing;
    defer m.release(gpa);
    if (m.sequence != seq or m.timestamp_ns != want.time or !std.mem.eql(u8, m.subject, want.subject) or
        !std.mem.eql(u8, m.headers orelse "", want.headers orelse "") or !std.mem.eql(u8, m.data, want.data)) return error.OtherMessage;
}

fn store(gpa: std.mem.Allocator, r: Random) !u64 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try Dir.init(gpa);
    defer dir.deinit(gpa);
    const log = try std.fmt.allocPrintSentinel(arena, "{s}/stream.wal", .{dir.path}, 0);

    var ever: std.AutoArrayHashMapUnmanaged(u64, Kept) = .empty;
    var live: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    var fs = try zats.FileStore.init(gpa, dir.path);
    defer fs.deinit();
    var seq: u64 = 0;
    const big = r.uintLessThan(u8, 8) == 0;
    for (0..r.intRangeAtMost(usize, 10, 250)) |_| {
        const s = fs.messageStore();
        switch (r.uintLessThan(u8, 40)) {
            0...21 => {
                var buf: [60]u8 = undefined;
                const data = try arena.alloc(u8, r.uintLessThan(usize, if (big) 60_000 else 60));
                r.bytes(data);
                const m: Kept = .{
                    .subject = try arena.dupe(u8, someSubject(r, &buf, false)),
                    .headers = if (r.boolean()) "NATS/1.0\r\n\r\n" else null,
                    .data = data,
                    .time = r.int(i64),
                };
                seq += r.intRangeAtMost(u64, 1, 2);
                try s.store(seq, m.subject, m.headers, m.data, m.time);
                try ever.put(arena, seq, m);
                try live.put(arena, seq, {});
            },
            22...31 => {
                const which = r.uintAtMost(u64, seq + 1);
                if (s.delete(which) != live.swapRemove(which)) return error.OtherDelete;
            },
            32, 33 => {
                var buf: [60]u8 = undefined;
                const filter: ?[]const u8 = if (r.uintLessThan(u8, 5) == 0) null else someSubject(r, &buf, true);
                var n: u64 = 0;
                var i = live.count();
                while (i > 0) {
                    i -= 1;
                    const x = live.keys()[i];
                    if (filter) |f| if (!fits(f, ever.get(x).?.subject)) continue;
                    _ = live.swapRemove(x);
                    n += 1;
                }
                if (s.purge(filter) != n) return error.OtherPurge;
            },
            34...37 => {
                const damaged = fs.damaged;
                fs.deinit();
                fs = try zats.FileStore.init(gpa, dir.path);
                if (fs.damaged > damaged or fs.set_aside > 0) return error.DamagedByItself;
            },
            else => {
                // Where each record is, before.
                const Span = struct { seq: u64, from: u64, to: u64 };
                var spans: std.ArrayListUnmanaged(Span) = .empty;
                for (live.keys()) |x| {
                    const place = fs.index.entries.get(x).?.place;
                    try spans.append(arena, .{ .seq = x, .from = place.offset, .to = place.offset + place.size });
                }
                const size = fs.size;
                fs.deinit();
                const fd = std.c.open(log.ptr, .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
                // Often where a record begins, with its length.
                const at_record = spans.items.len > 0 and r.boolean();
                const from = if (at_record) spans.items[r.uintLessThan(usize, spans.items.len)].from else r.intRangeAtMost(u64, 6, size);
                var to = from;
                const cut = r.boolean() or from == size;
                if (cut) {
                    _ = std.c.ftruncate(fd, @intCast(from));
                } else {
                    var noise: [40]u8 = undefined;
                    r.bytes(&noise);
                    to = @min(size, from + r.intRangeAtMost(u64, 1, if (at_record) 4 else noise.len));
                    _ = std.c.pwrite(fd, &noise, @intCast(to - from), @intCast(from));
                }
                _ = std.c.close(fd);
                fs = try zats.FileStore.init(gpa, dir.path);
                const after = fs.messageStore();
                for (spans.items) |x| {
                    const spared = x.to <= from or (!cut and x.from >= to and fs.set_aside == 0);
                    if (spared and after.time(x.seq) == null) return error.LostMore;
                }
                // What it has now is the truth from here on; it was written, all of it.
                live.clearRetainingCapacity();
                var it = fs.index.entries.keyIterator();
                while (it.next()) |x| {
                    if (!ever.contains(x.*)) return error.Invented;
                    try live.put(arena, x.*, {});
                }
                seq = after.lastSeq();
                // Later sequences are given anew.
                var i = ever.count();
                while (i > 0) {
                    i -= 1;
                    if (ever.keys()[i] > seq) ever.swapRemoveAt(i);
                }
            },
        }
        const now = fs.messageStore();
        if (now.count() != live.count() or now.lastSeq() != seq) return error.OtherCount;
        if (r.uintLessThan(u8, 10) == 0) {
            var sum: u64 = 0;
            for (live.keys()) |x| {
                const m = ever.get(x).?;
                sum += m.data.len + if (m.headers) |h| h.len else 0;
                try sameMessage(gpa, now, x, m);
            }
            if (sum != now.bytes()) return error.OtherBytes;
            var buf: [60]u8 = undefined;
            const subject = someSubject(r, &buf, false);
            var last: ?u64 = null;
            for (live.keys()) |x| if (std.mem.eql(u8, ever.get(x).?.subject, subject)) {
                last = @max(last orelse 0, x);
            };
            const got = now.loadBySubject(subject);
            defer if (got) |m| m.release(gpa);
            if ((if (got) |m| m.sequence else null) != last) return error.OtherLast;
            if (fs.size > 6 + fs.live * 2 + (2 << 20) + 16) return error.SpaceNotGiven;
        }
    }
    return ever.count();
}

// ---- streams ----

fn streams(gpa: std.mem.Allocator, r: Random) !u64 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_msgs = r.uintLessThan(u32, 15);
    const max_bytes = if (r.boolean()) r.intRangeAtMost(u32, 30, 300) else 0;
    const discard: zats.stream.DiscardPolicy = if (r.uintLessThan(u8, 3) == 0) .new else .old;
    const s = try zats.Stream.init(gpa, .{ .name = "S", .max_msgs = max_msgs, .max_bytes = max_bytes, .discard = discard });
    defer s.deinit();
    const Msg = struct { subject: []const u8, len: usize };
    var kept: std.AutoArrayHashMapUnmanaged(u64, Msg) = .empty;
    var ids: std.StringHashMapUnmanaged(u64) = .empty;
    var next: u64 = 1;

    const Model = struct {
        c: *zats.Consumer,
        filter: ?[]const u8,
        max_deliver: u32,
        max_pending: u32,
        all: bool,
        newest: u64 = 0,
        /// Given and not answered: how often.
        open: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty,
        done: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    };
    var consumers: [3]Model = undefined;
    var made: usize = 0;
    defer for (consumers[0..made]) |m| m.c.deinit();
    var checked: u64 = 0;

    for (0..r.intRangeAtMost(usize, 20, 400)) |_| {
        if (made < consumers.len and r.uintLessThan(u8, 10) == 0) {
            var buf: [60]u8 = undefined;
            const filter: ?[]const u8 = if (r.boolean()) try arena.dupe(u8, someSubject(r, &buf, true)) else null;
            const max_deliver = r.uintLessThan(u32, 4);
            const max_pending = r.uintLessThan(u32, 6);
            const all = r.uintLessThan(u8, 4) == 0;
            const policy = r.enumValue(zats.DeliverPolicy);
            const start = r.uintAtMost(u64, next + 2);
            const c = zats.Consumer.init(gpa, .{
                .name = "c",
                .filter_subject = filter,
                .max_deliver = max_deliver,
                .max_ack_pending = max_pending,
                .ack_policy = if (all) .all else .explicit,
                .deliver_policy = policy,
                .opt_start_seq = start,
            }, s, "S") catch |err| if (err == error.UnsupportedDeliverPolicy) continue else return err;
            consumers[made] = .{ .c = c, .filter = filter, .max_deliver = max_deliver, .max_pending = if (max_pending == 0) 1 << 20 else max_pending, .all = all };
            consumers[made].newest = switch (policy) {
                .new => next - 1,
                .last => next -| 2,
                .by_start_sequence => @min(start, next) -| 1,
                else => 0,
            };
            made += 1;
        }
        switch (r.uintLessThan(u8, 20)) {
            0...9 => {
                var buf: [60]u8 = undefined;
                const m: Msg = .{ .subject = try arena.dupe(u8, someSubject(r, &buf, false)), .len = r.uintLessThan(usize, 40) };
                const data = try arena.alloc(u8, m.len);
                @memset(data, @truncate(next));
                const id: ?[]const u8 = if (r.uintLessThan(u8, 3) == 0) try std.fmt.allocPrint(arena, "{d}", .{r.uintLessThan(u8, 20)}) else null;
                var sum: u64 = 0;
                for (kept.values()) |x| sum += x.len;
                const known = if (id) |x| ids.get(x) else null;
                const refuse = known == null and ((max_bytes > 0 and (if (discard == .new) sum else 0) + m.len > max_bytes) or
                    (discard == .new and max_msgs > 0 and kept.count() >= max_msgs));
                const ack = s.storeMessage(m.subject, null, data, id) catch {
                    if (!refuse) return error.RefusedForNothing;
                    continue;
                };
                if (refuse) return error.NotRefused;
                if (ack.duplicate != (known != null) or ack.seq != known orelse next) return error.OtherAck;
                if (known != null) continue;
                if (id) |x| try ids.put(arena, x, next);
                try kept.put(arena, next, m);
                next += 1;
                sum += m.len;
                while ((max_msgs > 0 and kept.count() > max_msgs) or (max_bytes > 0 and sum > max_bytes)) {
                    sum -= kept.values()[0].len;
                    kept.orderedRemoveAt(0);
                }
            },
            10 => {
                const seq = r.uintAtMost(u64, next);
                if (s.deleteMessage(seq) != kept.orderedRemove(seq)) return error.OtherDelete;
            },
            11 => if (r.uintLessThan(u8, 5) == 0) {
                var buf: [60]u8 = undefined;
                const filter = someSubject(r, &buf, true);
                var n: u64 = 0;
                var i = kept.count();
                while (i > 0) {
                    i -= 1;
                    if (!fits(filter, kept.values()[i].subject)) continue;
                    kept.orderedRemoveAt(i);
                    n += 1;
                }
                if (s.purge(filter) != n) return error.OtherPurge;
            },
            else => if (made > 0) {
                const m = &consumers[r.uintLessThan(usize, made)];
                if (r.boolean()) {
                    const batch = r.uintLessThan(u32, 6);
                    var got = try m.c.fetch(batch);
                    defer zats.consumer.freeDeliveredMessages(&got, gpa);
                    if (got.items.len > batch) return error.MoreThanAsked;
                    for (got.items) |x| {
                        checked += 1;
                        const want = kept.get(x.sequence) orelse return error.GivenWhatIsGone;
                        if (!std.mem.eql(u8, want.subject, x.subject) or want.len != x.data.len) return error.OtherMessage;
                        for (x.data) |b| if (b != @as(u8, @truncate(x.sequence))) return error.OtherMessage;
                        if (m.filter) |f| if (!fits(f, x.subject)) return error.NotFiltered;
                        if (m.done.contains(x.sequence)) return error.GivenAfterAnswer;
                        const e = try m.open.getOrPutValue(arena, x.sequence, 0);
                        if (e.value_ptr.* == 0) {
                            if (x.sequence <= m.newest) return error.OutOfOrder;
                            for (kept.keys(), kept.values()) |k, v| {
                                if (k > m.newest and k < x.sequence and (m.filter == null or fits(m.filter.?, v.subject))) return error.LeftOut;
                            }
                            m.newest = x.sequence;
                        }
                        e.value_ptr.* += 1;
                        if (m.max_deliver > 0 and e.value_ptr.* > m.max_deliver) return error.TooOften;
                        const meta = zats.consumer.parseAckSubject(x.ack_reply) orelse return error.BadReply;
                        if (meta.stream_seq != x.sequence) return error.BadReply;
                    }
                    if (m.c.pending.count() > m.max_pending) return error.TooManyOpen;
                    // Less than asked for means that there is no more, or no more allowed.
                    if (got.items.len < batch and m.c.pending.count() < m.max_pending) for (kept.keys(), kept.values()) |k, v| {
                        if (k > m.newest and (m.filter == null or fits(m.filter.?, v.subject))) return error.NotGiven;
                    };
                } else if (r.uintLessThan(u8, 8) == 0) {
                    m.c.checkAckTimeouts(std.math.maxInt(i64));
                } else {
                    const seq = r.uintAtMost(u64, next);
                    const kind = r.enumValue(zats.AckType);
                    m.c.processAck(seq, kind);
                    if (kind == .ack or kind == .next or kind == .term) {
                        var i = m.open.count();
                        while (i > 0) {
                            i -= 1;
                            const k = m.open.keys()[i];
                            if (k == seq or (m.all and k < seq)) {
                                try m.done.put(arena, k, {});
                                m.open.swapRemoveAt(i);
                            }
                        }
                    }
                }
                const ci = m.c.info();
                var it = m.c.pending.keyIterator();
                while (it.next()) |k| if (kept.contains(k.*) and ci.state.ack_floor.stream_seq >= k.*) return error.FloorTooHigh;
                if (ci.state.ack_floor.stream_seq > @max(m.newest, next - 1)) return error.FloorTooHigh;
            },
        }
        const st = s.info().state;
        if (st.messages != kept.count() or st.last_seq != next - 1) return error.OtherCount;
        if (st.first_seq != if (kept.count() > 0) kept.keys()[0] else 0) return error.OtherFirst;
    }
    return checked;
}
