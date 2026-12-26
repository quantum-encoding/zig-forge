//! dns-fuzz <zone file> <seconds> [seed] [threads]
//!
//! Queries, whole and damaged, and zone files, damaged. Every answer is read by a reader that
//! shares nothing with the library, and has to be what the query allows.
const std = @import("std");
const dns = @import("dns");

const srv = dns.server.srv;
var failed: std.atomic.Value(bool) = .init(false);
var queries: std.atomic.Value(u64) = .init(0);
var answered: std.atomic.Value(u64) = .init(0);
var files: std.atomic.Value(u64) = .init(0);
var taken: std.atomic.Value(u64) = .init(0);

fn now() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .limited(1 << 24));
    const seconds = try std.fmt.parseInt(i64, args[2], 10);
    const seed = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1;
    const n = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 1;
    const until = now() + seconds;
    const threads = try init.arena.allocator().alloc(std.Thread, n);
    for (threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, work, .{ text, seed + i, until });
    for (threads) |t| t.join();
    std.debug.print("{d} messages, {d} answered; {d} zone files, {d} taken\n", .{ queries.load(.monotonic), answered.load(.monotonic), files.load(.monotonic), taken.load(.monotonic) });
    if (failed.load(.monotonic)) std.process.exit(1);
}

fn work(text: []const u8, seed: u64, until: i64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var zones: dns.ZoneStore = .init(std.heap.c_allocator);
    defer zones.deinit();
    var parser: dns.ZoneParser = .init(std.heap.c_allocator, .{});
    zones.addZone(parser.parse(text) catch |e| std.debug.panic("line {d}: {t}", .{ parser.line, e })) catch @panic("memory");
    while (now() < until and !failed.load(.monotonic)) {
        for (0..2000) |_| ask(r, &zones, seed);
        _ = queries.fetchAdd(2000, .monotonic);
        for (0..20) |_| zoneFile(r, text, seed);
    }
}

const words = [_][]const u8{ "www", "a", "b", "*", "sub", "ns", "ent", "deep", "c", "x", "w", "big", "WWW", "loop", "out" };

fn makeName(r: std.Random, zone: *const dns.Zone, out: []u8) usize {
    var len: usize = 0;
    if (r.uintLessThan(u8, 4) != 0) {
        const name = zone.records.items[r.uintLessThan(usize, zone.records.items.len)].name;
        var extra: usize = 0;
        while (r.uintLessThan(u8, 3) == 0 and extra < 3) : (extra += 1) len += label(r, out[len..]);
        @memcpy(out[len..][0..name.len], name.wireFormat());
        return len + name.len;
    }
    for (0..r.uintLessThan(usize, 6)) |_| len += label(r, out[len..]);
    out[len] = 0;
    return len + 1;
}

fn label(r: std.Random, out: []u8) usize {
    if (r.uintLessThan(u8, 8) == 0) {
        const n = r.intRangeAtMost(u8, 1, 63);
        out[0] = n;
        r.bytes(out[1..][0..n]);
        return 1 + @as(usize, n);
    }
    const word = words[r.uintLessThan(usize, words.len)];
    out[0] = @intCast(word.len);
    @memcpy(out[1..][0..word.len], word);
    return 1 + word.len;
}

fn ask(r: std.Random, zones: *const dns.ZoneStore, seed: u64) void {
    var buf: [2048]u8 = @splat(0);
    r.bytes(buf[0..2]);
    buf[2] = @as(u8, r.int(u1));
    buf[3] = if (r.boolean()) 0x10 else 0;
    buf[5] = 1;
    var len: usize = 12 + makeName(r, &zones.zones.items[0], buf[12..]);
    const kinds = [_]u16{ 1, 2, 5, 6, 12, 15, 16, 28, 33, 43, 255, 257, 41, 252, 0 };
    std.mem.writeInt(u16, buf[len..][0..2], if (r.uintLessThan(u8, 10) == 0) r.int(u16) else kinds[r.uintLessThan(usize, kinds.len)], .big);
    buf[len + 3] = 1;
    len += 4;
    for (0..r.uintLessThan(usize, 3)) |_| {
        buf[11] += 1;
        const opt = r.uintLessThan(u8, 5) != 0;
        buf[len..][0..11].* = .{ 0, 0, if (opt) 41 else 6, r.int(u8), r.int(u8), 0, @intFromBool(r.uintLessThan(u8, 9) == 0), if (r.boolean()) 0x80 else 0, 0, 0, 0 };
        const data = r.uintLessThan(u8, 30);
        buf[len + 10] = data;
        len += 11 + @as(usize, data);
    }
    if (r.boolean()) for (0..r.intRangeAtMost(usize, 1, 4)) |_| switch (r.uintLessThan(u8, 4)) {
        0 => buf[r.uintLessThan(usize, len)] = r.int(u8),
        1 => buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3),
        2 => len = r.intRangeAtMost(usize, 1, len),
        else => {
            const at = r.uintLessThan(usize, len);
            buf[at] = 0xc0;
            buf[at + 1] = r.int(u8);
        },
    };
    const query = buf[0..len];
    var out: [65535]u8 = undefined;
    const handler: srv.QueryHandler = .init(zones);
    const udp = r.boolean();
    const reply = if (udp) handler.answer(query, out[0..srv.max_udp], .udp) else handler.answer(query, &out, .stream);
    check(query, reply, udp) catch |e| {
        if (!failed.swap(true, .monotonic)) std.debug.print("seed {d}: {t}\nquery {x}\nreply {x}\n", .{ seed, e, query, reply });
    };
    if (reply.len != 0) _ = answered.fetchAdd(1, .monotonic);
}

const Walk = struct {
    m: []const u8,
    at: usize = 12,

    fn u16At(w: Walk, at: usize) usize {
        return @as(usize, w.m[at]) * 256 + w.m[at + 1];
    }

    /// Over one name, whose pointers have to go back and end.
    fn name(w: *Walk) !void {
        var at = w.at;
        var after: ?usize = null;
        var size: usize = 0;
        var began = at;
        while (true) {
            if (at >= w.m.len) return error.NameOutside;
            const b = w.m[at];
            if (b >= 0xc0) {
                if (at + 1 >= w.m.len) return error.NameOutside;
                const to = w.u16At(at) & 0x3fff;
                if (after == null) after = at + 2;
                if (to >= began) return error.PointerNotBack;
                began = to;
                at = to;
                continue;
            }
            if (b > 63) return error.LabelType;
            size += 1 + @as(usize, b);
            at += 1 + @as(usize, b);
            if (b == 0) break;
        }
        if (size > 255) return error.NameTooLong;
        w.at = after orelse at;
    }

    /// Over one record; its type.
    fn record(w: *Walk) !usize {
        try w.name();
        if (w.at + 10 > w.m.len) return error.RecordOutside;
        const kind = w.u16At(w.at);
        w.at += 10 + w.u16At(w.at + 8);
        if (w.at > w.m.len) return error.RecordOutside;
        return kind;
    }
};

fn check(q: []const u8, a: []const u8, udp: bool) !void {
    // What the query was, read apart from the library.
    if (q.len < 12 or q[2] & 0x80 != 0) return if (a.len == 0) {} else error.AnsweredAnAnswer;
    if (a.len < 12) return error.NoAnswer;
    if (!std.mem.eql(u8, a[0..2], q[0..2])) return error.Id;
    if (a[2] & 0x80 == 0 or (a[2] ^ q[2]) & 0x79 != 0 or a[3] & 0xe0 != 0 or (a[3] ^ q[3]) & 0x10 != 0) return error.Flags;
    var wq: Walk = .{ .m = q };
    var good = true;
    var opt: ?usize = null;
    if (q[2] & 0x78 != 0 or wq.u16At(4) != 1 or wq.u16At(6) != 0 or wq.u16At(8) != 0) good = false;
    if (good) {
        if (wq.name()) {
            wq.at += 4;
            if (wq.at > q.len) good = false;
        } else |_| good = false;
    }
    const question = wq.at;
    if (good) for (0..wq.u16At(10)) |_| {
        const start = wq.at;
        // The names here are not looked into by the library, only passed over.
        while (true) {
            if (wq.at >= q.len) break;
            const b = q[wq.at];
            wq.at += if (b >= 0xc0) 2 else if (b > 63) q.len else 1 + @as(usize, b);
            if (b == 0 or b >= 0xc0) break;
        }
        if (wq.at + 10 > q.len) {
            good = false;
            break;
        }
        const kind = wq.u16At(wq.at);
        const fields = wq.at;
        wq.at += 10 + wq.u16At(wq.at + 8);
        if (wq.at > q.len) good = false;
        if (kind == 41) {
            if (opt != null or fields != start + 1) good = false;
            opt = fields;
        }
        if (!good) break;
    };
    if (good and wq.at != q.len) good = false;

    var w: Walk = .{ .m = a };
    const rcode = a[3] & 15;
    if (!good) {
        if (rcode != 1 and rcode != 4) return error.TookABadQuery;
        if (rcode == 4 and q[2] & 0x78 == 0) return error.Rcode;
    } else if (rcode == 4 or w.u16At(4) != 1) return error.Rcode;
    for (0..w.u16At(4)) |_| {
        try w.name();
        w.at += 4;
    }
    for (0..w.u16At(6)) |_| if (try w.record() == 41) return error.OptPlace;
    for (0..w.u16At(8)) |_| if (try w.record() == 41) return error.OptPlace;
    var opts: usize = 0;
    for (0..w.u16At(10)) |_| opts += @intFromBool(try w.record() == 41);
    if (w.at != a.len) return error.TrailingBytes;
    if (good and opts != @intFromBool(opt != null)) return error.Opt;
    const limit: usize = if (!udp) 65535 else if (good and opt != null) std.math.clamp(wq.u16At(opt.? + 2), 512, 1232) else if (good) 512 else 1232;
    if (a.len > limit) return error.TooLong;
    if (good and rcode == 0 and a[2] & 6 == 0 and w.u16At(8) == 0 and w.u16At(6) == 0 and !(opt != null and q[opt.? + 5] != 0)) return error.Nothing;

    if (udp) {
        var copy: [1232]u8 = undefined;
        @memcpy(copy[0..a.len], a);
        const short = srv.onlyTruncated(copy[0..a.len], q);
        if (short.len > q.len) return error.Amplifies;
        if (good and q[12] != 0 and question <= q.len and short.len != 0 and short[2] & 2 == 0) return error.NotTruncated;
    }
}

fn zoneFile(r: std.Random, text: []const u8, seed: u64) void {
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer if (debug.deinit() == .leak) {
        std.debug.print("seed {d}: leak\n", .{seed});
        failed.store(true, .monotonic);
    };
    const gpa = debug.allocator();
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(gpa);
    list.appendSlice(gpa, text) catch return;
    const pieces = [_][]const u8{ "(", ")", "\"", "\\", ";", "\n", " ", "\t", "@", ".", "\\#", "$TTL", "$ORIGIN", "IN", "CNAME", "TYPE65280", "NS", "SOA", "4294967296", "99999w", "::", "\\255", "*", "\x00", "\xff" };
    for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
        const at = r.uintLessThan(usize, list.items.len);
        const n = @min(r.uintLessThan(usize, 12), list.items.len - at - 1);
        switch (r.uintLessThan(u8, 3)) {
            0 => list.insertSlice(gpa, at, pieces[r.uintLessThan(usize, pieces.len)]) catch return,
            1 => list.replaceRange(gpa, at, n, &.{}) catch return,
            else => {
                var copy: [12]u8 = undefined;
                @memcpy(copy[0..n], list.items[at..][0..n]);
                list.insertSlice(gpa, r.uintLessThan(usize, list.items.len), copy[0..n]) catch return;
            },
        }
        if (list.items.len < 40) break;
    }
    _ = files.fetchAdd(1, .monotonic);
    var parser: dns.ZoneParser = .init(gpa, .{});
    var zone = parser.parse(list.items) catch return;
    var zones: dns.ZoneStore = .init(gpa);
    defer zones.deinit();
    zones.addZone(zone) catch return zone.deinit();
    _ = taken.fetchAdd(1, .monotonic);
    for (0..10) |_| ask(r, &zones, seed);
}
